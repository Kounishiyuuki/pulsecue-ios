# Fits the finger joint angles of each grip so the fingers wrap a handle of
# the grip's radius, and the handle's centre/axis relative to the hand joint.
# Writes FormGuideHandPoses.swift and grips.json (for preview_grip.py previews).
# usage: python3 -I fit_grips.py <body.npz> <out_dir>
import sys, os, json, math
import numpy as np
d = np.load(sys.argv[1]); out = sys.argv[2]
names = [str(n) for n in d["fname"]]
FP = dict(zip(names, d["fpos"])); FX = dict(zip(names, d["fx"])); FZ = dict(zip(names, d["fz"]))
Y, top, JN = d["Y"], d["top"], [str(j) for j in d["joints"]]
HAND = np.array([0.185, 0.82, 0.0])  # left hand joint (MannequinSkeleton rest)
FING = ["index", "middle", "ring", "pinky"]

def rotm(axis, a):
    axis = axis / np.linalg.norm(axis); x, y, z = axis
    c, s = np.cos(a), np.sin(a); C = 1 - c
    return np.stack([np.stack([c+x*x*C, x*y*C-z*s, x*z*C+y*s], -1), np.stack([y*x*C+z*s, c+y*y*C, y*z*C-x*s], -1),
                     np.stack([z*x*C-y*s, z*y*C+x*s, c+z*z*C], -1)], -2)
def tip_len(j):  # distal phalanx ≈ 0.85 × middle (vertex extents are unreliable here)
    k = int(j[-1]); prev = j[:-1] + str(k - 1)
    return 0.85 * np.linalg.norm(FP[j] - FP[prev])

def chain(f, a1, a2, a3, spread=None):
    """Joint 2, joint 3 and tip positions (… , 3) for angle arrays."""
    j1, j2, j3 = ["left%s%d" % (f.capitalize(), k) for k in (1, 2, 3)]
    s1, s2 = FP[j2] - FP[j1], FP[j3] - FP[j2]
    s3 = s2 / np.linalg.norm(s2) * tip_len(j3)
    R = rotm(FX[j1], a1)
    if spread is not None: R = rotm(FZ[j1], spread) @ R
    p2 = FP[j1] + R @ s1
    R = R @ rotm(FX[j2], a2); p3 = p2 + R @ s2
    R = R @ rotm(FX[j3], a3); tip = p3 + R @ s3
    mid = [FP[j1] * 0 + (FP[j1] + p2) / 2, (p2 + p3) / 2, (p3 + tip) / 2]
    return np.stack([mid[0], p2, mid[1], p3, mid[2], tip], -2)

A = np.mean([FX["left%s1" % f.capitalize()] for f in FING], 0); A /= np.linalg.norm(A)
def dist(p, c):  # distance from points to the handle axis through c
    v = p - c
    return np.linalg.norm(v - (v @ A)[..., None] * A, axis=-1)

g = np.linspace(0, 1.75, 36)
G1, G2 = np.meshgrid(g, g, indexing="ij")
def finger_pts(f):
    P = np.zeros((len(g), len(g), 6, 3))
    for i, a1 in enumerate(g):
        for k, a2 in enumerate(g):
            P[i, k] = chain(f, a1, a2, 0.7 * a2)
    return P
FINGER_PTS = {f: finger_pts(f) for f in FING}
MCP = np.array([FP["left%s1" % f.capitalize()] for f in FING])
THICK = 0.0085  # finger half thickness at the joints

def fit(R):
    best = None
    for cx in np.arange(-0.07, 0.011, 0.005):
        for cy in np.arange(-0.13, -0.04, 0.005):
            for cz in np.arange(-0.02, 0.05, 0.005):
                c = HAND + np.array([cx, cy, cz])
                # the palm (knuckle row) rests on the handle
                e = ((dist(MCP, c) - (R + 0.013)) ** 2).sum() * 4
                if e > 4e-4: continue
                choice = {}
                for f in FING:
                    dd = dist(FINGER_PTS[f], c) - (R + THICK)
                    err = (dd ** 2).sum(-1) + 50 * (np.minimum(dd, -0.002 + 0 * dd) ** 2).sum(-1) * (dd < -0.002).any(-1)
                    i, k = np.unravel_index(np.argmin(err), err.shape)
                    choice[f] = (g[i], g[k], 0.7 * g[k]); e += err[i, k]
                if best is None or e < best[0]: best = (e, c - HAND, choice)
    return best

def fit_thumb(R, c, index):
    """Power grip: the thumb crosses the handle and rests on the index
    finger's middle phalanx, not along the handle."""
    rest_on = chain("index", *index)[3]
    best = None
    for sp in np.linspace(-1.2, 1.2, 25):
        for t1 in np.linspace(0, 1.4, 15):
            for t2 in np.linspace(0, 1.4, 15):
                P = chain("thumb", t1, t2, 0.8 * t2, spread=sp)
                dd = dist(P[3:], HAND + c) - (R + THICK)
                along = abs((P[-1] - P[3]) @ A) / np.linalg.norm(P[-1] - P[3])
                e = (dd ** 2).sum() + 50 * (np.minimum(dd, 0) ** 2).sum() \
                    + (np.linalg.norm(P[-1] - rest_on) - 0.016) ** 2 * 4 + 1e-4 * along ** 2
                if best is None or e < best[0]: best = (e, (t1, t2, 0.8 * t2), sp)
    return best

poses = {}
for grip, R in (("bar", 0.014), ("dumbbell", 0.015), ("handle", 0.017)):
    e, c, ch = fit(R)
    # The fit is free along the handle axis; use the point beside the knuckle row.
    c = c + A * ((MCP.mean(0) - HAND - c) @ A)
    te, th, sp = fit_thumb(R, c, ch["index"])
    poses[grip] = dict(radius=R, center=c.tolist(), err=float(e), thumbErr=float(te), thumbSpread=float(sp),
                       thumb=list(map(float, th)), **{f: list(map(float, ch[f])) for f in FING})
    print(grip, "center", np.round(c, 3), "err %.2e thumb %.2e" % (e, te), {f: np.round(ch[f], 2).tolist() for f in FING}, "thumb", np.round(th, 2), round(sp, 2))
# Relaxed open hand (lateral raise pads): the resting cascade, ring/pinky a little more.
poses["open"] = dict(radius=0, center=[0, 0, 0], thumbSpread=0.15, thumb=[0.15, 0.2, 0.15],
                     index=[0.25, 0.35, 0.25], middle=[0.3, 0.4, 0.25], ring=[0.35, 0.45, 0.3], pinky=[0.4, 0.5, 0.3])
poses["open"]["center"] = poses["handle"]["center"]  # keeps contacts defined
CASES = [("bar", "Overhand power grip around a bar."), ("handle", "Power grip around a padded machine handle."),
         ("dumbbell", "Power grip around a dumbbell handle."), ("open", "Relaxed open hand (pads, no handle).")]
sw = ["// Generated by Tools/FormGuide3DBodyPipeline/fit_grips.py. Do not edit.", "",
      "import simd", "", "extension FormGuideHandRig {",
      "    /// Handle axis in the left hand's rest frame (right hand: x mirrored).",
      "    static let gripAxis = SIMD3<Float>(%.4f, %.4f, %.4f)" % tuple(A), "",
      "    struct Pose {", "        /// Handle centre from the left hand joint (right hand: x mirrored).",
      "        let center: SIMD3<Float>", "        /// Flexion (radians) of joints 1-3 per finger, and the thumb's spread.",
      "        let flex: [String: SIMD3<Float>]", "        let thumbSpread: Float", "    }", "",
      "    static func pose(_ grip: HandGrip) -> Pose {", "        switch grip {"]
for k, doc in CASES:
    v = poses[k]
    fl = ", ".join('"%s": SIMD3(%.3f, %.3f, %.3f)' % ((f,) + tuple(v[f])) for f in ["thumb"] + FING)
    sw += ["        case .%s:" % k, "            return Pose(center: SIMD3(%.4f, %.4f, %.4f)," % tuple(v["center"]),
           "                        flex: [%s]," % fl, "                        thumbSpread: %.3f)" % v["thumbSpread"]]
sw += ["        }", "    }", "}", "", "/// Hand shape for an exercise's equipment.", "enum HandGrip: CaseIterable {"]
for k, doc in CASES: sw += ["    /// %s" % doc, "    case %s" % k]
sw += ["}", ""]
open(os.path.join(out, "FormGuideHandPoses.swift"), "w").write("\n".join(sw))
json.dump({"axis": A.tolist(), "poses": poses}, open(os.path.join(out, "grips_fit.json"), "w"), indent=1)
print("AXIS", np.round(A, 3))
