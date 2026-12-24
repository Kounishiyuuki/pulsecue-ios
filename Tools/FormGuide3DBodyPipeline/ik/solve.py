# Two-bone arm IK for the form-guide profiles (left arm; right is mirrored).
# Output: JointRotation values (x, y, z), q = qx*qy*qz, local to the chest.
import numpy as np, math, sys
sys.path.insert(0, sys.argv[1] if len(sys.argv) > 1 else ".")
from fk import euler
UA, FA, HAND = 0.28, 0.25, 0.078   # grip centre ~7.8 cm past the wrist (FormGuideHandRig)
def nrm(v): return v / np.linalg.norm(v)
def decompose(Rm):
    b = math.asin(max(-1, min(1, Rm[0, 2])))
    a = math.atan2(-Rm[1, 2], Rm[2, 2]); c = math.atan2(-Rm[0, 1], Rm[0, 0])
    assert np.allclose(euler(a, b, c), Rm, atol=1e-6), "euler"
    return a, b, c
def shoulder(torso_x):
    return np.array([0, 1.07, 0]) + euler(torso_x) @ np.array([.185, .28, 0])
# Fist (handle) axis in the left hand frame: FormGuideHandRig.gripAxis.
GRIP_AXIS = np.array([0.4319, 0.0608, -0.8999])
def solve(grip, pole, palm, torso_x=0.0, bar=None):
    Rc = euler(torso_x); S = shoulder(torso_x)
    wrist = grip - np.array([0, 0, 0.0])
    fdir = nrm(grip - S)
    for _ in range(8):
        wrist = grip - HAND * fdir
        d = min(np.linalg.norm(wrist - S), UA + FA - 0.004); u = nrm(wrist - S)
        a = (UA**2 - FA**2 + d**2) / (2 * d); h = math.sqrt(max(UA**2 - a**2, 0))
        v = nrm(pole - (pole @ u) * u)
        E = S + a * u + h * v; H = S + u * d
        fdir = nrm(H - E)
    e1 = nrm(E - S)
    f = H - E; f = f - (f @ e1) * e1
    if np.linalg.norm(f) < 0.03:      # nearly straight: humeral twist sets the palm
        p = palm - (palm @ e1) * e1
        colx = -nrm(p)                 # left palm normal is local -X
        colz = np.cross(colx, -e1)
    else:
        colz = nrm(f); colx = np.cross(-e1, colz)
    Rw = np.stack([colx, -e1, colz], 1)
    ux, uy, uz = decompose(Rc.T @ Rw)
    flex = math.acos(max(-1, min(1, e1 @ fdir)))
    Rf = Rw @ euler(-flex)
    # Forearm twist (hand joint Y) so the palm faces `palm`.
    best = None
    for k in range(-180, 181):
        psi = math.radians(k)
        if bar is not None:  # a bar runs through the fist: align the fist axis with it
            s = abs((Rf @ euler(0, psi) @ GRIP_AXIS) @ nrm(bar)) + 0.05 * ((Rf @ euler(0, psi) @ np.array([-1, 0, 0])) @ nrm(palm))
        else:
            n = Rf @ euler(0, psi) @ np.array([-1, 0, 0])
            s = n @ nrm(palm)
        if best is None or s > best[0] + 1e-9: best = (s, psi)
    twist = best[1]
    gripw = H + HAND * fdir
    return dict(upper=(ux, uy, uz), fore=-flex, hand=twist, E=E, H=H, grip=gripw, S=S)
X = np.array([1.0, 0, 0]); Y = np.array([0, 1.0, 0]); Z = np.array([0, 0, 1.0])
CASES = {
  "chestPress.start": dict(grip=np.array([.33, 1.23, .27]), pole=np.array([1, -.5, -.9]), palm=nrm(Z - .3 * Y)),
  "chestPress.peak":  dict(grip=np.array([.22, 1.27, .58]), pole=np.array([1, -.5, -.6]), palm=nrm(Z - .3 * Y)),
  "latPulldown.start": dict(grip=np.array([.37, 1.87, .14]), pole=np.array([1, -.3, 0]), palm=Z, torso_x=-0.12),
  "latPulldown.peak":  dict(grip=np.array([.31, 1.38, .25]), pole=np.array([1, -1, -.2]), palm=Z, torso_x=-0.12),
  "seatedRow.start": dict(grip=np.array([.17, 1.12, .56]), pole=np.array([.3, -1, -.3]), palm=-X),
  "seatedRow.peak":  dict(grip=np.array([.17, 1.07, .23]), pole=np.array([.3, -.5, -1]), palm=-X),
  "shoulderPress.start": dict(grip=np.array([.40, 1.58, .07]), pole=np.array([1, -.6, -.1]), palm=Z),
  "shoulderPress.peak":  dict(grip=np.array([.27, 1.93, .05]), pole=np.array([1, -.4, 0]), palm=Z),
  "tricepsPushdown.start": dict(grip=np.array([.17, 1.15, .32]), pole=np.array([.2, -.4, -1]), palm=-Y),
  "tricepsPushdown.peak":  dict(grip=np.array([.17, .80, .17]), pole=np.array([.2, 0, -1]), palm=-Z),
}
if __name__ == "__main__":
    for k, c in CASES.items():
        r = solve(**c)
        print(f"{k:22s} upper=({r['upper'][0]:+.3f},{r['upper'][1]:+.3f},{r['upper'][2]:+.3f}) fore={r['fore']:+.3f} "
              f"hand={r['hand']:+.3f}  E={np.round(r['E'],3)} grip={np.round(r['grip'],3)}")
