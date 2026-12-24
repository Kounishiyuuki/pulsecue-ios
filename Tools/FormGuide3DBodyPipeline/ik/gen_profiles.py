# Generates the arm keyframes of ExerciseMotionLibrary from grip targets.
import numpy as np, math, sys
sys.path.insert(0, sys.argv[1])
from fk import euler
from solve import solve, nrm, decompose, shoulder, UA, FA, HAND
X = np.array([1.0, 0, 0]); Y = np.array([0, 1.0, 0]); Z = np.array([0, 0, 1.0])
def lerp(a, b, t): return None if a is None else a + (b - a) * t
def solve2(grip, pole, palm, torso_x, bar=None):
    r = solve(grip, pole, palm if palm is not None else Z, torso_x, bar)
    if palm is None: r["hand"] = 0.0
    return r
SPEC = {
 "chestPress": dict(a=dict(grip=[.33, 1.23, .27], pole=[1, -.5, -.9]), b=dict(grip=[.22, 1.27, .58], pole=[1, -.5, -.6]), palm=None),
 "latPulldown": dict(a=dict(grip=[.37, 1.87, .14], pole=[1, -.3, 0]), b=dict(grip=[.31, 1.38, .25], pole=[1, -1, -.2]), palm=Z, torso=-0.12, bar=X),
 "seatedRow": dict(a=dict(grip=[.17, 1.12, .56], pole=[.3, -1, -.3]), b=dict(grip=[.17, 1.07, .23], pole=[.3, -.5, -1]), palm=None),
 "shoulderPress": dict(a=dict(grip=[.40, 1.58, .07], pole=[1, -.6, -.1]), b=dict(grip=[.27, 1.93, .05], pole=[1, -.4, 0]), palm=Z),
}
STEPS = [0.0, 0.25, 0.5, 0.75, 1.0]
def fmt(v): return ("%.3f" % v).rstrip("0").rstrip(".") if abs(v) > 5e-4 else "0"
out = []
for name, s in SPEC.items():
    tx = s.get("torso", 0.0)
    rows = []
    for t in STEPS:
        g = lerp(np.array(s["a"]["grip"], float), np.array(s["b"]["grip"], float), t)
        p = nrm(lerp(np.array(s["a"]["pole"], float), np.array(s["b"]["pole"], float), t))
        r = solve2(g, p, s["palm"], tx, s.get("bar"))
        err = np.linalg.norm(r["grip"] - g)
        rows.append((t, r, err))
    out.append("    // %s: IK-solved from grip targets (Tools/FormGuide3DBodyPipeline/ik/gen_profiles.py)." % name)
    out.append("    private static let %sArms: [ArmKey] = [" % name)
    for t, r, err in rows:
        ux, uy, uz = r["upper"]
        out.append("        ArmKey(upper: R(x: %s, y: %s, z: %s), fore: %s, twist: %s), // grip err %.3f m" % (fmt(ux), fmt(uy), fmt(uz), fmt(r["fore"]), fmt(r["hand"]), err))
    out.append("    ]")
print("\n".join(out))
