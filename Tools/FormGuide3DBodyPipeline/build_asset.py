# Builds the PulseCue form-guide body asset from body.npz (see generate_body.py):
#   FormGuideBody.usdc   skinned mesh, 22 body + 30 finger joints in PulseCue model space
#   FormGuideMuscles{0..3}.png  soft muscle-region masks (one region per channel)
# usage: python3 -I build_asset.py <body.npz> <out_dir> [tex_size]
import sys, os, zlib, struct, subprocess
import numpy as np
src, outdir = sys.argv[1], sys.argv[2]
R = int(sys.argv[3]) if len(sys.argv) > 3 else 1024
os.makedirs(outdir, exist_ok=True)
d = np.load(src)
Y, top, w4, JN = d["Y"], d["top"], d["w4"], list(d["joints"])
counts, index, dom, luv = d["counts"], d["index"], d["dom"], d["luv"]
N = len(Y)
starts = np.concatenate([[0], np.cumsum(counts)[:-1]])
tris, tuv = [], []
for s, c in zip(starts, counts):
    for k in range(1, c - 1):
        tris.append((index[s], index[s + k], index[s + k + 1])); tuv.append((luv[s], luv[s + k], luv[s + k + 1]))
tris = np.array(tris); tuv = np.array(tuv)
fn = np.cross(Y[tris[:, 1]] - Y[tris[:, 0]], Y[tris[:, 2]] - Y[tris[:, 0]])
nrm = np.zeros_like(Y)
for k in range(3): np.add.at(nrm, tris[:, k], fn)
nrm /= np.linalg.norm(nrm, axis=1, keepdims=True) + 1e-12
dj_v = np.array([s.replace("left", "").replace("right", "") for s in dom])

REG = ["pectorals", "frontDelts", "sideDelts", "rearDelts", "lats", "upperBack", "biceps", "triceps",
       "forearms", "abs", "glutes", "quads", "hamstrings", "calves"]

# Limb centerlines (per side, per 1 cm of height) from the rest-pose vertices.
def centerline(mask):
    lut = {}
    for sgn in (1, -1):
        m = mask & (np.sign(Y[:, 0]) == sgn)
        bins = np.round(Y[m, 1] / 0.01).astype(int)
        ks = np.unique(bins)
        cx = np.array([np.abs(Y[m, 0][bins == b]).mean() for b in ks]); cz = np.array([Y[m, 2][bins == b].mean() for b in ks])
        k = 3; ker = np.ones(2 * k + 1) / (2 * k + 1)
        cx = np.convolve(np.pad(cx, k, mode="edge"), ker, "valid"); cz = np.convolve(np.pad(cz, k, mode="edge"), ker, "valid")
        lut[sgn] = (ks * 0.01, cx, cz)
    return lut
ARM = centerline(np.isin(dj_v, ["UpperArm", "Forearm", "Hand"]))
LEG = centerline(np.isin(dj_v, ["Thigh", "Shin"]))
def angle(lut, p):
    a = np.zeros(len(p)); sg = np.where(p[:, 0] >= 0, 1, -1)
    for s in (1, -1):
        m = sg == s
        ys, cx, cz = lut[s]
        a[m] = np.arctan2(p[m, 2] - np.interp(p[m, 1], ys, cz), np.abs(p[m, 0]) - np.interp(p[m, 1], ys, cx))
    return a
PI = np.pi
def ang_in(a, c, h): return np.abs((a - c + PI) % (2 * PI) - PI) <= h

def classify(p, n, dj):
    """Region index per point (-1 = none). Rest pose: arms hang down, +Z front."""
    ax, y, z = np.abs(p[:, 0]), p[:, 1], p[:, 2]
    band = lambda lo, hi: (y >= lo) & (y <= hi)
    L = np.full(len(p), -1)
    def put(m, r): L[m & (L == -1)] = REG.index(r)
    a_arm, a_leg = angle(ARM, p), angle(LEG, p)
    arm = np.isin(dj, ["UpperArm", "Shoulder"]); trunk = np.isin(dj, ["pelvis", "torso", "chest"])
    cap = arm & (ax > 0.15) & band(1.22, 1.47)
    put(cap & ang_in(a_arm, 0.58 * PI, 0.30 * PI), "frontDelts")
    put(cap & ang_in(a_arm, -0.58 * PI, 0.30 * PI), "rearDelts")
    put(cap & ang_in(a_arm, 0.0, 0.28 * PI), "sideDelts")
    def ell(a, ac, ha, yc, hy, e=2.0):
        da = np.abs((a - ac + PI) % (2 * PI) - PI) / ha
        return (da ** e + np.abs((y - yc) / hy) ** e) <= 1
    put(arm & ell(a_arm, 0.5 * PI, 0.32 * PI, 1.16, 0.085, 2.2), "biceps")
    put(arm & ell(a_arm, -0.5 * PI, 0.40 * PI, 1.17, 0.10, 2.2), "triceps")
    put((dj == "Forearm") & ell(a_arm, 0.3 * PI, 0.78 * PI, 0.97, 0.095, 2.6), "forearms")
    thigh = dj == "Thigh"
    # Quads: teardrop, higher on the outside (inguinal line), down to the knee.
    put(thigh & ell(a_leg, 0.32 * PI, 0.58 * PI, 0.685 + 0.035 * np.cos(a_leg), 0.165, 2.4), "quads")
    put(thigh & ell(a_leg, -0.55 * PI, 0.34 * PI, 0.675, 0.135, 2.2), "hamstrings")
    put((dj == "Shin") & ell(a_leg, -0.5 * PI, 0.46 * PI, 0.33, 0.125, 1.8), "calves")
    gx = (ax - 0.085) / 0.088; gy = (y - 0.925) / 0.115
    put(np.isin(dj, ["pelvis", "torso", "Thigh"]) & (n[:, 2] < -0.1) & (z < -0.02) & ((np.abs(gx) ** 2.4 + np.abs(gy) ** 2.4) <= 1), "glutes")
    u = np.clip(ax / 0.165, 0, 1)
    # Medial edge follows the sternum: the manubrium is wider than the body
    # of the sternum, so the gap narrows from ~3 cm at the top to ~1 cm low.
    sternum = 0.016 - 0.010 * np.clip((1.36 - y) / 0.18, 0, 1)
    put((trunk | (dj == "Shoulder")) & (n[:, 2] > 0.25) & (ax > sternum) & (ax < 0.165)
        & (y > 1.165 + 0.09 * u ** 2) & (y < 1.375 - 0.035 * u), "pectorals")
    put(trunk & (n[:, 2] > 0.3) & ((np.abs(ax / 0.072) ** 3 + np.abs((y - 1.06) / 0.095) ** 3) <= 1), "abs")
    # Trapezius + rhomboids: the classic diamond — narrow at the neck, widest
    # at the acromion, tapering to a point at about T12 along the spine.
    wub = np.interp(y, [1.10, 1.20, 1.30, 1.38, 1.42, 1.47, 1.52], [0.0, 0.035, 0.075, 0.13, 0.15, 0.09, 0.05])
    put((trunk | np.isin(dj, ["Shoulder", "neck"])) & band(1.10, 1.52) & (ax < wub) & (z < 0.0)
        & ((n[:, 2] < -0.1) | ((n[:, 1] > 0.4) & (y > 1.38))), "upperBack")
    # Latissimus: from the posterior armpit fold, fanning down and in to the
    # lumbar fascia and iliac crest; the erector strip by the spine stays clear.
    lat_in = np.interp(y, [0.98, 1.08, 1.18, 1.26, 1.33], [0.035, 0.045, 0.075, 0.105, 0.135])
    put((trunk | (dj == "Shoulder")) & band(0.98, 1.34) & (ax > lat_in) & (n[:, 2] < 0.2) & (n[:, 2] > -0.98 + 0 * ax)
        & ~((y > 1.30) & (n[:, 1] > 0.3)), "lats")
    return L

# ---- rasterize in UV space ------------------------------------------------
lab = np.full((R, R), -2, int)  # -2 = not covered
for t in range(len(tris)):
    uv = tuv[t] * R - 0.5
    x0, y0 = np.floor(uv.min(0)).astype(int); x1, y1 = np.ceil(uv.max(0)).astype(int)
    x0, y0 = max(x0, 0), max(y0, 0); x1, y1 = min(x1, R - 1), min(y1, R - 1)
    if x1 < x0 or y1 < y0: continue
    gx, gy = np.meshgrid(np.arange(x0, x1 + 1), np.arange(y0, y1 + 1))
    q = np.stack([gx.ravel(), gy.ravel()], 1).astype(float)
    a, b, c = uv
    den = (b[1] - c[1]) * (a[0] - c[0]) + (c[0] - b[0]) * (a[1] - c[1])
    if abs(den) < 1e-12: continue
    l0 = ((b[1] - c[1]) * (q[:, 0] - c[0]) + (c[0] - b[0]) * (q[:, 1] - c[1])) / den
    l1 = ((c[1] - a[1]) * (q[:, 0] - c[0]) + (a[0] - c[0]) * (q[:, 1] - c[1])) / den
    l2 = 1 - l0 - l1
    ins = (l0 >= -1e-3) & (l1 >= -1e-3) & (l2 >= -1e-3)
    if not ins.any(): continue
    bc = np.stack([l0, l1, l2], 1)[ins]; qq = q[ins].astype(int)
    vi = tris[t]
    p = bc @ Y[vi]; n = bc @ nrm[vi]; n /= np.linalg.norm(n, axis=1, keepdims=True) + 1e-12
    dj = dj_v[vi][np.argmax(bc, 1)]
    lab[qq[:, 1], qq[:, 0]] = classify(p, n, dj)
cov = lab != -2
print("COVERED", cov.mean())

# ---- soft masks ------------------------------------------------------------
def blur(m, r=2):
    k = 2 * r + 1
    for axis in (0, 1):
        c = np.cumsum(np.pad(m, [(r + 1, r) if i == axis else (0, 0) for i in range(2)], mode="edge"), axis=axis)
        m = (np.take(c, range(k, c.shape[axis]), axis=axis) - np.take(c, range(0, c.shape[axis] - k), axis=axis)) / k
    return m
def dilate(m, cov, steps=6):
    m = m.copy(); c = cov.copy()
    for _ in range(steps):
        acc = np.zeros_like(m); cnt = np.zeros_like(m)
        for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            acc += np.roll(np.roll(m * c, dy, 0), dx, 1); cnt += np.roll(np.roll(c.astype(float), dy, 0), dx, 1)
        fill = (~c) & (cnt > 0)
        m[fill] = acc[fill] / cnt[fill]; c = c | fill
    return m
masks = []
for i in range(len(REG)):
    m = (lab == i).astype(float)
    # Normalized blur: average over covered texels only, so UV seams do not
    # darken (empty texels would otherwise pull the edge values down).
    r = max(1, R // 512)
    m = blur(m * cov, r) / np.maximum(blur(cov.astype(float), r), 1e-6)
    m[~cov] = 0
    m = dilate(np.where(cov, m, 0), cov)
    masks.append(m)
def write_png(path, rgb):
    h, w, _ = rgb.shape
    raw = b"".join(b"\x00" + rgb[yy].tobytes() for yy in range(h))
    def chunk(t, data): return struct.pack(">I", len(data)) + t + data + struct.pack(">I", zlib.crc32(t + data) & 0xffffffff)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    open(path, "wb").write(png)
for f in os.listdir(outdir):
    if f.startswith("FormGuideMuscles"): os.remove(os.path.join(outdir, f))
# Three regions per RGB file (no alpha: premultiplication would corrupt masks).
for k in range((len(REG) + 2) // 3):
    ch = [masks[3 * k + j] if 3 * k + j < len(REG) else np.zeros((R, R)) for j in range(3)]
    # PNG row 0 is the top of the image; UV v=0 is the bottom.
    img = (np.clip(np.stack(ch, 2), 0, 1) * 255 + 0.5).astype(np.uint8)[::-1]
    write_png(os.path.join(outdir, "FormGuideMuscles%d.png" % k), np.ascontiguousarray(img))

# ---- USD (skinned mesh, face-varying UVs) ------------------------------------
BONES = {"root": None, "pelvis": "root", "torso": "pelvis", "chest": "torso", "neck": "chest", "head": "neck",
         "rightShoulder": "chest", "rightUpperArm": "rightShoulder", "rightForearm": "rightUpperArm", "rightHand": "rightForearm",
         "leftShoulder": "chest", "leftUpperArm": "leftShoulder", "leftForearm": "leftUpperArm", "leftHand": "leftForearm",
         "rightHip": "pelvis", "rightThigh": "rightHip", "rightShin": "rightThigh", "rightFoot": "rightShin",
         "leftHip": "pelvis", "leftThigh": "leftHip", "leftShin": "leftThigh", "leftFoot": "leftShin"}
OFF = {"root": (0, 0, 0), "pelvis": (0, .95, 0), "torso": (0, .12, 0), "chest": (0, .18, 0), "neck": (0, .16, 0), "head": (0, .12, 0),
       "rightShoulder": (-.135, .10, 0), "rightUpperArm": (-.05, 0, 0), "rightForearm": (0, -.28, 0), "rightHand": (0, -.25, 0),
       "leftShoulder": (.135, .10, 0), "leftUpperArm": (.05, 0, 0), "leftForearm": (0, -.28, 0), "leftHand": (0, -.25, 0),
       "rightHip": (-.10, 0, 0), "rightThigh": (0, -.02, 0), "rightShin": (0, -.45, 0), "rightFoot": (0, -.42, 0),
       "leftHip": (.10, 0, 0), "leftThigh": (0, -.02, 0), "leftShin": (0, -.45, 0), "leftFoot": (0, -.42, 0)}
# Finger joints (from generate_body.py): offsets from their parents.
FW = {"%s" % n: np.array(p_) for n, p_ in zip(d["fname"], d["fpos"])}
def body_world(j): return np.array(OFF[j]) + (body_world(BONES[j]) if BONES[j] else 0)
for n, par in zip(d["fname"], d["fparent"]):
    n, par = str(n), str(par)
    BONES[n] = par
    OFF[n] = tuple(FW[n] - (FW[par] if par in FW else body_world(par)))
assert sorted(JN) == sorted(BONES)
def path(j): return j if BONES[j] is None else path(BONES[j]) + "/" + j
def world(j): return np.array(OFF[j]) + (world(BONES[j]) if BONES[j] else 0)
def m4(t): return "( (1, 0, 0, 0), (0, 1, 0, 0), (0, 0, 1, 0), (%.6g, %.6g, %.6g, 1) )" % tuple(t)
def arr(a, fmt): return "[" + ", ".join(fmt % tuple(r) if np.ndim(r) else fmt % r for r in a) + "]"
lines = ['#usda 1.0', '(', '    defaultPrim = "Mannequin"', '    metersPerUnit = 1', '    upAxis = "Y"', ')', '',
         'def SkelRoot "Mannequin"', '{', '    def Skeleton "Skeleton"', '    {',
         '        uniform token[] joints = [' + ", ".join('"%s"' % path(j) for j in JN) + ']',
         '        uniform matrix4d[] bindTransforms = [' + ", ".join(m4(world(j)) for j in JN) + ']',
         '        uniform matrix4d[] restTransforms = [' + ", ".join(m4(OFF[j]) for j in JN) + ']', '    }', '',
         '    def Mesh "Body" (', '        prepend apiSchemas = ["SkelBindingAPI", "MaterialBindingAPI"]', '    )', '    {',
         '        uniform token subdivisionScheme = "none"',
         '        int[] faceVertexCounts = ' + arr(np.full(len(tris), 3), "%d"),
         '        int[] faceVertexIndices = ' + arr(tris.reshape(-1), "%d"),
         '        point3f[] points = ' + arr(Y, "(%.5f, %.5f, %.5f)"),
         '        normal3f[] normals = ' + arr(nrm, "(%.4f, %.4f, %.4f)") + ' (', '            interpolation = "vertex"', '        )',
         '        texCoord2f[] primvars:st = ' + arr(tuv.reshape(-1, 2), "(%.5f, %.5f)") + ' (', '            interpolation = "faceVarying"', '        )',
         '        int[] primvars:skel:jointIndices = ' + arr(top.reshape(-1), "%d") + ' (', '            elementSize = 4', '            interpolation = "vertex"', '        )',
         '        float[] primvars:skel:jointWeights = ' + arr(w4.reshape(-1), "%.4f") + ' (', '            elementSize = 4', '            interpolation = "vertex"', '        )',
         '        matrix4d primvars:skel:geomBindTransform = ( (1, 0, 0, 0), (0, 1, 0, 0), (0, 0, 1, 0), (0, 0, 0, 1) )',
         '        rel skel:skeleton = </Mannequin/Skeleton>',
         '        rel material:binding = </Mannequin/Materials/Skin>', '    }', '',
         '    def Scope "Materials"', '    {', '        def Material "Skin"', '        {',
         '            token outputs:surface.connect = </Mannequin/Materials/Skin/Surface.outputs:surface>',
         '            def Shader "Surface"', '            {', '                uniform token info:id = "UsdPreviewSurface"',
         '                color3f inputs:diffuseColor = (0.8, 0.82, 0.85)', '                float inputs:roughness = 0.6',
         '                token outputs:surface', '            }', '        }', '    }', '}', '']
usda = os.path.join(outdir, "FormGuideBody.usda")
open(usda, "w").write("\n".join(lines))
subprocess.run(["usdcat", usda, "-o", os.path.join(outdir, "FormGuideBody.usdc")], check=True)
# Swift table of finger axes (rest/model space, = joint-local at rest).
sw = ["// Generated by Tools/FormGuide3DBodyPipeline/build_asset.py. Do not edit.", "",
      "import simd", "", "enum FormGuideHandRig {",
      "    /// Finger joint name -> (flexion axis, spread axis); positive flexion",
      "    /// curls the finger toward the palm on both hands.",
      "    static let axes: [String: (flex: SIMD3<Float>, spread: SIMD3<Float>)] = ["]
for n, x, z in zip(d["fname"], d["fx"], d["fz"]):
    sw.append('        "%s": (SIMD3(%.4f, %.4f, %.4f), SIMD3(%.4f, %.4f, %.4f)),' % ((str(n),) + tuple(x) + tuple(z)))
sw += ["    ]", "}", ""]
open(os.path.join(outdir, "FormGuideHandRig.swift"), "w").write("\n".join(sw))
print("TRIS", len(tris), "VERTS", N, "WROTE", outdir)
