# Builds the PulseCue form-guide body from MakeHuman (MPFB 2.0.18, CC0 core assets)
# retargeted onto the app's 22-joint MannequinSkeleton rest pose, plus 15 finger joints per hand.
# usage: BLENDER_USER_RESOURCES=<dir with MPFB installed> blender --background --python generate_body.py -- <out_dir>
import bpy, bmesh, sys, json, math, os
import numpy as np
from mathutils import Vector, Matrix
from bl_ext.user_default.mpfb.services.humanservice import HumanService
from bl_ext.user_default.mpfb.services.targetservice import TargetService

OUT = sys.argv[-1]
os.makedirs(OUT, exist_ok=True)

# ---- PulseCue rest skeleton (must match MannequinSkeleton.swift) ----------
BONES = [("root", None, (0, 0, 0)), ("pelvis", "root", (0, .95, 0)), ("torso", "pelvis", (0, .12, 0)),
         ("chest", "torso", (0, .18, 0)), ("neck", "chest", (0, .16, 0)), ("head", "neck", (0, .12, 0)),
         ("rightShoulder", "chest", (-.135, .10, 0)), ("rightUpperArm", "rightShoulder", (-.05, 0, 0)),
         ("rightForearm", "rightUpperArm", (0, -.28, 0)), ("rightHand", "rightForearm", (0, -.25, 0)),
         ("leftShoulder", "chest", (.135, .10, 0)), ("leftUpperArm", "leftShoulder", (.05, 0, 0)),
         ("leftForearm", "leftUpperArm", (0, -.28, 0)), ("leftHand", "leftForearm", (0, -.25, 0)),
         ("rightHip", "pelvis", (-.10, 0, 0)), ("rightThigh", "rightHip", (0, -.02, 0)),
         ("rightShin", "rightThigh", (0, -.45, 0)), ("rightFoot", "rightShin", (0, -.42, 0)),
         ("leftHip", "pelvis", (.10, 0, 0)), ("leftThigh", "leftHip", (0, -.02, 0)),
         ("leftShin", "leftThigh", (0, -.45, 0)), ("leftFoot", "leftShin", (0, -.42, 0))]
P = {}
for n, par, off in BONES:
    P[n] = np.array(off, float) + (P[par] if par else 0)

# ---- MakeHuman body ------------------------------------------------------
for o in list(bpy.data.objects): bpy.data.objects.remove(o, do_unlink=True)
macro = TargetService.get_default_macro_info_dict()
macro.update({"gender": 0.9, "age": 0.5, "muscle": 0.72, "weight": 0.5, "proportions": 0.9, "height": 0.5})
body = HumanService.create_human(mask_helpers=True, detailed_helpers=True, extra_vertex_groups=True,
                                 feet_on_ground=False, scale=0.1, macro_detail_dict=macro)
rig = HumanService.add_builtin_rig(body, "game_engine", import_weights=True)
bpy.context.view_layer.update()
if body.data.shape_keys:
    mix = body.shape_key_add(name="mix", from_mix=True)
    coords = [p.co.copy() for p in mix.data]
    body.shape_key_clear()
    for v, c in zip(body.data.vertices, coords): v.co = c
# The mesh keeps MakeHuman's open hand; the app poses the finger joints.
for m in body.modifiers:
    if m.type == 'MASK': m.show_viewport = False; m.show_render = False
bpy.context.view_layer.update()
dg = bpy.context.evaluated_depsgraph_get()
ev = body.evaluated_get(dg)
posed = [v.co.copy() for v in ev.data.vertices]
assert len(posed) == len(body.data.vertices), (len(posed), len(body.data.vertices))
for v, c in zip(body.data.vertices, posed): v.co = c
for pb in rig.pose.bones: pb.rotation_euler = (0, 0, 0)
bpy.context.view_layer.update()
for m in list(body.modifiers): body.modifiers.remove(m)
body.parent = None

gi = body.vertex_groups["body"].index
bm = bmesh.new(); bm.from_mesh(body.data)
dl = bm.verts.layers.deform.active
bmesh.ops.delete(bm, geom=[v for v in bm.verts if gi not in v[dl] or v[dl][gi] < 0.5], context='VERTS')
bmesh.ops.holes_fill(bm, edges=[e for e in bm.edges if e.is_boundary], sides=64)
bm.to_mesh(body.data); bm.free()

me = body.data
N = len(me.vertices)
co = np.array([v.co[:] for v in me.vertices])
minz = co[:, 2].min()
SC = 0.93 / ((rig.data.bones["thigh_l"].head_local.z) - minz)
def ours(a):  # Blender -> PulseCue coordinates (Y up, +Z front), scaled, ground at 0
    a = np.atleast_2d(a)
    return np.stack([a[:, 0] * SC, (a[:, 2] - minz) * SC, -a[:, 1] * SC], 1)
X = ours(co)
MH = {b.name: (ours(np.array(b.head_local[:]))[0], ours(np.array(b.tail_local[:]))[0]) for b in rig.data.bones}
print("SC", SC, "height", X[:, 1].max())

# ---- per-vertex MakeHuman bone weights ------------------------------------
names = [g.name for g in body.vertex_groups]
deform = [n for n in names if n in MH]
W = np.zeros((N, len(deform)))
col = {n: i for i, n in enumerate(deform)}
for v in me.vertices:
    for g in v.groups:
        n = names[g.group]
        if n in col: W[v.index, col[n]] = g.weight
s = W.sum(1); print("UNWEIGHTED", int((s == 0).sum()))
W[s == 0, col["head"]] = 1; W /= W.sum(1, keepdims=True)

FINGERS = ("thumb", "index", "middle", "ring", "pinky")
def side_base(n):
    if n.endswith("_l"): return n[:-2], "left"
    if n.endswith("_r"): return n[:-2], "right"
    return n, None
def our_joint(n):
    b, sd = side_base(n)
    if b in ("pelvis", "Root"): return "pelvis"
    if b in ("spine_01", "spine_02"): return "torso"
    if b == "spine_03": return "chest"
    if b == "neck_01": return "neck"
    if b == "head": return "head"
    if b == "clavicle": return sd + "Shoulder"
    if b.startswith("upperarm"): return sd + "UpperArm"
    if b.startswith("lowerarm"): return sd + "Forearm"
    if b == "hand": return sd + "Hand"
    if b.split("_")[0] in FINGERS: return sd + b.split("_")[0].capitalize() + str(int(b.split("_")[1]))
    if b.startswith("thigh"): return sd + "Thigh"
    if b.startswith("calf"): return sd + "Shin"
    if b in ("foot", "ball"): return sd + "Foot"
    raise KeyError(n)

# ---- retarget transforms (MakeHuman rest -> PulseCue rest) ---------------
HIP_MH = MH["thigh_l"][0][1]; SH_MH = MH["upperarm_l"][0][1]
HIP, SH = P["leftThigh"][1], P["leftUpperArm"][1]
TRUNK = (SH - HIP) / (SH_MH - HIP_MH)
SHX = P["leftUpperArm"][0] / MH["upperarm_l"][0][0]
print("TRUNK", TRUNK, "SHX", SHX)
def trunk_map(p):
    p = p.copy()
    y = p[:, 1]
    p[:, 1] = np.where(y < SH_MH, HIP + (y - HIP_MH) * TRUNK, y - (SH_MH - SH))
    return p
from mathutils import Quaternion
def seg(h0, t0, h1, t1, k):
    d0 = (t0 - h0) / np.linalg.norm(t0 - h0); d1 = (t1 - h1) / np.linalg.norm(t1 - h1)
    q = Vector(d0).rotation_difference(Vector(d1))
    S = np.eye(3) + (k - 1) * np.outer(d0, d0)
    stretch = lambda p: (p - h0) @ S.T + h0
    R = np.array(q.to_matrix())
    return stretch, (q, h1 - R @ h0)
def lim(c0, h0, h1, c1):
    return seg(h0, c0, h1, c1, np.linalg.norm(c1 - h1) / np.linalg.norm(c0 - h0))
IDQ = (Quaternion(), np.zeros(3))
CAP = float(os.environ.get('CAP', '0.8'))
CLAV_DEG = float(os.environ.get('CLAV_DEG', '15'))
maps = {}
for n in deform:
    b, sd = side_base(n); j = our_joint(n)
    s = sd and sd[0]
    L = (lambda k: MH[k + "_" + s][0]) if sd else None
    if j.endswith("UpperArm"): maps[n] = lim(L("lowerarm"), L("upperarm"), P[sd + "UpperArm"], P[sd + "Forearm"])
    elif j.endswith("Forearm"): maps[n] = lim(L("hand"), L("lowerarm"), P[sd + "Forearm"], P[sd + "Hand"])
    elif j.endswith("Hand") or sd and any(j[len(sd):].lower().startswith(f) for f in FINGERS):
        h0, d = L("hand"), L("hand") - L("lowerarm")
        maps[n] = seg(h0, h0 + d, P[sd + "Hand"], P[sd + "Hand"] + np.array([0, -1.0, 0]), 1.0)
    elif j.endswith("Thigh"): maps[n] = lim(L("calf"), L("thigh"), P[sd + "Thigh"], P[sd + "Shin"])
    elif j.endswith("Shin"): maps[n] = lim(L("foot"), L("calf"), P[sd + "Shin"], P[sd + "Foot"])
    elif j.endswith("Foot"): maps[n] = ((lambda p: p), (Quaternion(), P[sd + "Foot"] - L("foot")))
    elif j.endswith("Shoulder"):
        # Bringing the arm down also depresses the shoulder girdle; rotate the
        # clavicle about the sternoclavicular joint so the trapezius slopes.
        c = trunk_map(L("clavicle")[None])[0]; c[0] *= SHX
        ang = math.radians(CLAV_DEG) * (-1 if sd == "left" else 1)
        q = Quaternion((0, 0, 1), ang); R = np.array(q.to_matrix())
        maps[n] = ((lambda p: (lambda q: np.stack([q[:, 0] * SHX, q[:, 1], q[:, 2]], 1))(trunk_map(p))), (q, c - R @ c))
    else: maps[n] = (trunk_map, IDQ)
# Finger joints: rest positions and local axes (x = flexion, z = spread) from
# the MakeHuman rig, carried by the hand's rigid retarget.
FJ = []  # (name, parent, world position, x axis, z axis)
def ours_dir(v): v = np.array([v[0], v[2], -v[1]]); return v / np.linalg.norm(v)
for sd in ("left", "right"):
    s_ = sd[0]
    q, t = maps["hand_" + s_][1]; Rh = np.array(q.to_matrix())
    for f in FINGERS:
        for k in (1, 2, 3):
            b = rig.data.bones["%s_%02d_%s" % (f, k, s_)]
            m = b.matrix_local
            name = sd + f.capitalize() + str(k)
            parent = sd + "Hand" if k == 1 else sd + f.capitalize() + str(k - 1)
            FJ.append((name, parent, Rh @ MH[b.name][0] + t,
                       Rh @ ours_dir([m[0][0], m[1][0], m[2][0]]), Rh @ ours_dir([m[0][2], m[1][2], m[2][2]])))
for name, parent, pos, _, _ in FJ: P[name] = pos
# Bake-only weights: the deltoid cap rides the scapula, not the humerus, so
# hand part of its upper-arm weight to the clavicle before rotating.
WB = W.copy()
for sd in ("l", "r"):
    h = MH["upperarm_" + sd][0]
    above = np.clip((X[:, 1] - (h[1] - 0.02)) / 0.07, 0, 1)
    out = np.clip(1 - np.abs(X[:, 0] - h[0]) / 0.09, 0, 1)
    f = (above * out * CAP)
    for n in deform:
        if n.startswith("upperarm") and n.endswith("_" + sd):
            moved = WB[:, col[n]] * f
            WB[:, col[n]] -= moved; WB[:, col["clavicle_" + sd]] += moved
# 1) stretch/compress with linear blending (small, non-rigid)
Xs = np.zeros_like(X)
for n in deform:
    w = WB[:, col[n]]; i = w > 0
    if i.any(): Xs[i] += w[i, None] * maps[n][0](X[i])
# 2) rigid part with dual-quaternion blending (keeps shoulder/hip volume)
def dq(q, t):
    r = np.array([q.w, q.x, q.y, q.z]); tq = np.array([0, *t])
    def mul(a, b):
        w1, x1, y1, z1 = a; w2, x2, y2, z2 = b
        return np.array([w1*w2-x1*x2-y1*y2-z1*z2, w1*x2+x1*w2+y1*z2-z1*y2, w1*y2-x1*z2+y1*w2+z1*x2, w1*z2+x1*y2-y1*x2+z1*w2])
    return r, 0.5 * mul(tq, r)
D = np.array([np.concatenate(dq(*maps[n][1])) for n in deform])  # (B, 8)
B = W @ D
ref = D[np.argmax(WB, 1)]
sign = np.sign((D[None, :, :4] * ref[:, None, :4]).sum(2)); sign[sign == 0] = 1
B = np.einsum("nb,nbk->nk", WB * sign, np.broadcast_to(D, (N,) + D.shape))
r = B[:, :4]; d = B[:, 4:]; nr = np.linalg.norm(r, axis=1, keepdims=True); r /= nr; d /= nr
w0, v = r[:, :1], r[:, 1:]
t = 2 * (w0 * d[:, 1:] - d[:, :1] * v + np.cross(v, d[:, 1:]))
Y = Xs + 2 * np.cross(v, np.cross(v, Xs) + w0 * Xs) + t
# Faces: soften features into a mannequin head (keeps the skull shape).
hw = W[:, col["head"]]
adj = [[] for _ in range(N)]
for e in me.edges:
    a, b = e.vertices; adj[a].append(b); adj[b].append(a)
# Shoulders: the A-pose -> arms-down bake leaves a squared deltoid; relax it with
# volume-preserving Taubin smoothing limited to the shoulder blend zone.
up = sum(W[:, col[n]] for n in deform if n.startswith("upperarm"))
cl = sum(W[:, col[n]] for n in deform if n.startswith("clavicle"))
mask = np.clip(np.maximum(4 * up * (1 - up), np.minimum(cl * 2, 1) * (up > 0.02)), 0, 1)[:, None]
for _ in range(30):
    for f in (0.5, -0.53):
        avg = np.array([Y[a].mean(0) if a else Y[i] for i, a in enumerate(adj)])
        Y = Y + (avg - Y) * f * mask
for _ in range(14):
    avg = np.array([Y[a].mean(0) if a else Y[i] for i, a in enumerate(adj)])
    k = np.clip((hw - 0.6) / 0.4, 0, 1)[:, None] * 0.5
    Y = Y + (avg - Y) * k
print("NEW height", Y[:, 1].max(), "min", Y[:, 1].min())

# ---- our joint weights (top 4) -------------------------------------------
JN = [b[0] for b in BONES] + [f[0] for f in FJ]
OW = np.zeros((N, len(JN)))
for n in deform: OW[:, JN.index(our_joint(n))] += W[:, col[n]]
# Forearm pronation/supination is driven by the hand joint's Y rotation;
# spread the hand's influence up the forearm so the twist is distributed.
for sd in ("left", "right"):
    fi, hi = JN.index(sd + "Forearm"), JN.index(sd + "Hand")
    u = np.clip((P[sd + "Forearm"][1] - Y[:, 1]) / (P[sd + "Forearm"][1] - P[sd + "Hand"][1]), 0, 1)
    f = np.clip((u - 0.2) / 0.8, 0, 1) ** 1.2 * 0.92
    moved = OW[:, fi] * f
    OW[:, fi] -= moved; OW[:, hi] += moved
top = np.argsort(-OW, 1)[:, :4]
OW4 = np.take_along_axis(OW, top, 1); OW4 /= OW4.sum(1, keepdims=True)

# ---- write mesh back (Blender coords) and build armature ------------------
def blender(a): return np.stack([a[:, 0], -a[:, 2], a[:, 1]], 1)
YB = blender(Y)
for v, c in zip(me.vertices, YB): v.co = Vector(c)
for g in list(body.vertex_groups): body.vertex_groups.remove(g)
vg = {n: body.vertex_groups.new(name=n) for n in JN}
for i in range(N):
    for k in range(4):
        if OW4[i, k] > 0.001: vg[JN[top[i, k]]].add([i], float(OW4[i, k]), 'REPLACE')
bpy.data.objects.remove(rig, do_unlink=True)
arm = bpy.data.armatures.new("Skeleton"); ao = bpy.data.objects.new("Skeleton", arm)
bpy.context.scene.collection.objects.link(ao)
bpy.context.view_layer.objects.active = ao
bpy.ops.object.mode_set(mode='EDIT')
eb = {}
for n, par, off in BONES:
    b = arm.edit_bones.new(n); h = Vector(blender(P[n][None])[0])
    b.head = h; b.tail = h + Vector((0, 0, 0.05)); b.roll = 0
    if par: b.parent = eb[par]
    eb[n] = b
for n, par, pos, _, _ in FJ:
    b = arm.edit_bones.new(n); h = Vector(blender(pos[None])[0])
    b.head = h; b.tail = h + Vector((0, 0, 0.01)); b.parent = eb[par]; eb[n] = b
bpy.ops.object.mode_set(mode='OBJECT')
body.parent = ao
mod = body.modifiers.new("Armature", 'ARMATURE'); mod.object = ao
polys = [list(p.vertices) for p in me.polygons]
uvl = me.uv_layers["UVMap"].data
luv = np.array([uvl[li].uv[:] for p in me.polygons for li in p.loop_indices])
def coarse(j):  # finger joints count as the hand for muscle classification
    for sd in ("left", "right"):
        if j.startswith(sd) and any(j[len(sd):].lower().startswith(f) for f in FINGERS): return sd + "Hand"
    return j
np.savez(os.path.join(OUT, "body.npz"), Y=Y, top=top, w4=OW4, joints=np.array(JN),
         counts=np.array([len(p) for p in polys]), index=np.array([i for p in polys for i in p]),
         dom=np.array([coarse(JN[k]) for k in top[:, 0]]), luv=luv,
         fname=np.array([f[0] for f in FJ]), fparent=np.array([f[1] for f in FJ]),
         fpos=np.array([f[2] for f in FJ]), fx=np.array([f[3] for f in FJ]), fz=np.array([f[4] for f in FJ]))
json.dump({"joints": JN, "height": float(Y[:, 1].max())}, open(os.path.join(OUT, "meta.json"), "w"))
for p in me.polygons: p.use_smooth = True
body.name = "Body"
bpy.ops.wm.save_as_mainfile(filepath=os.path.join(OUT, "stage1.blend"))
print("DONE", N, len(me.polygons))
