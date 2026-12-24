# Preview a grip: LBS of the left hand with finger joint rotations, plus a
# 30 mm handle at MannequinSkeleton.gripOffset. usage:
# blender stage1.blend --background --python preview_grip.py -- body.npz grips.json out_prefix
import bpy, sys, json, math
import numpy as np
from mathutils import Vector
npz, gj, out = sys.argv[-3:]
d = np.load(npz); G = json.load(open(gj))
Y, top, w4, JN = d["Y"], d["top"], d["w4"], [str(j) for j in d["joints"]]
fname = [str(n) for n in d["fname"]]; fpar = [str(p) for p in d["fparent"]]
FP = dict(zip(fname, d["fpos"])); FX = dict(zip(fname, d["fx"])); FZ = dict(zip(fname, d["fz"]))
HAND = np.array([0.185, 0.82, 0.0])
def rot(axis, a):
    axis = axis / np.linalg.norm(axis); x, y, z = axis; c, s = math.cos(a), math.sin(a); C = 1 - c
    return np.array([[c+x*x*C, x*y*C-z*s, x*z*C+y*s], [y*x*C+z*s, c+y*y*C, y*z*C-x*s], [z*x*C-y*s, z*y*C+x*s, c+z*z*C]])
def world_rest(n): return FP[n] if n in FP else HAND
def render(grip, tag):
    M = {j: np.eye(4) for j in JN}
    glob = {"leftHand": np.eye(4)}
    for n, p in zip(fname, fpar):
        if not n.startswith("left"): continue
        f = n[4:-1].lower(); k = int(n[-1]) - 1
        R = rot(FX[n], grip[f][k])
        if f == "thumb" and k == 0: R = rot(FZ[n], grip.get("thumbSpread", 0)) @ R
        L = np.eye(4); L[:3, :3] = R; L[:3, 3] = FP[n] - world_rest(p)
        Gp = glob[p] if p in glob else np.eye(4)
        if p == "leftHand": Gp = np.eye(4); Gp[:3, 3] = HAND
        glob[n] = Gp @ L
        B = np.eye(4); B[:3, 3] = FP[n]
        M[n] = glob[n] @ np.linalg.inv(B)
    hom = np.c_[Y, np.ones(len(Y))]
    P = np.zeros_like(Y)
    for k in range(4):
        Mk = np.stack([M[JN[j]] for j in top[:, k]])
        P += w4[:, k, None] * np.einsum("nij,nj->ni", Mk, hom)[:, :3]
    me = bpy.data.objects["Body"].data
    for v, c in zip(me.vertices, P): v.co = (c[0], -c[2], c[1])
    me.update()
    sc = bpy.context.scene
    sc.render.engine = 'BLENDER_WORKBENCH'; sc.display.shading.light = 'STUDIO'
    sc.render.resolution_x = 320; sc.render.resolution_y = 320
    if "cam" not in bpy.data.objects:
        bpy.data.objects["Body"].modifiers.clear()
        cd = bpy.data.cameras.new("cam"); cd.type = 'ORTHO'; cd.ortho_scale = 0.24
        cam = bpy.data.objects.new("cam", cd); sc.collection.objects.link(cam); sc.camera = cam
        bpy.ops.mesh.primitive_cylinder_add(radius=0.015, depth=0.13, rotation=(math.radians(90), 0, 0))
        bpy.context.active_object.name = "Handle"
    gp = HAND + np.array(grip.get("center", [-0.018, -0.085, 0]))
    h = bpy.data.objects["Handle"]; h.location = (gp[0], -gp[2], gp[1])
    ax = np.array(grip.get("axis", [0, 0, 1.0])); axb = Vector((ax[0], -ax[2], ax[1]))
    h.rotation_mode = 'QUATERNION'; h.rotation_quaternion = Vector((0, 0, 1)).rotation_difference(axb)
    h.scale = (grip.get("radius", 0.015) / 0.015,) * 2 + (1,)
    bpy.data.objects["Handle"].hide_render = grip.get("radius", 1) == 0
    cam = bpy.data.objects["cam"]
    c = (0.175, 0, 0.75)
    for name, ang in [v for v in (("front", 0), ("out", 90), ("back", 180)) if v[0] in grip.get("views", ["front", "out", "back"])]:
        a = math.radians(ang)
        cam.location = (c[0] + math.sin(a) * 2, -math.cos(a) * 2, c[2]); cam.rotation_euler = (math.radians(90), 0, a)
        sc.render.filepath = f"{out}_{tag}_{name}.png"; bpy.ops.render.render(write_still=True)
    if "axis" in grip.get("views", []) or grip.get("axisView"):
        for sgn, nm in ((1, "axisA"), (-1, "axisB")):
            loc = Vector((gp[0], -gp[2], gp[1])) - axb * 2 * sgn
            cam.location = loc
            cam.rotation_mode = 'QUATERNION'; cam.rotation_quaternion = (axb * sgn).to_track_quat('-Z', 'Y')
            sc.render.filepath = f"{out}_{tag}_{nm}.png"; bpy.ops.render.render(write_still=True)
        cam.rotation_mode = 'XYZ'

for tag, grip in G.items(): render(grip, tag)
