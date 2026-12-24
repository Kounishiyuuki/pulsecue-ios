import numpy as np, math
def qx(a): return np.array([math.cos(a/2), math.sin(a/2),0,0])
def qy(a): return np.array([math.cos(a/2),0, math.sin(a/2),0])
def qz(a): return np.array([math.cos(a/2),0,0, math.sin(a/2)])
def qm(a,b):
    w1,x1,y1,z1=a; w2,x2,y2,z2=b
    return np.array([w1*w2-x1*x2-y1*y2-z1*z2, w1*x2+x1*w2+y1*z2-z1*y2, w1*y2-x1*z2+y1*w2+z1*x2, w1*z2+x1*y2-y1*x2+z1*w2])
def R(q):
    w,x,y,z=q
    return np.array([[1-2*(y*y+z*z),2*(x*y-z*w),2*(x*z+y*w)],[2*(x*y+z*w),1-2*(x*x+z*z),2*(y*z-x*w)],[2*(x*z-y*w),2*(y*z+x*w),1-2*(x*x+y*y)]])
def euler(x=0,y=0,z=0): return R(qm(qm(qx(x),qy(y)),qz(z)))
SH=np.array([.185,1.35,0]); UA=.28; FA=.25
def arm(ux,uz,fx,uy=0,side=1):
    Ru=euler(ux,uy,uz*side) if side==1 else euler(ux,-uy,-uz)
    E=SH*np.array([side,1,1])+Ru@np.array([0,-UA,0])
    Rf=Ru@euler(fx)
    H=E+Rf@np.array([0,-FA,0])
    front=Ru@np.array([0,0,1])
    flex=np.dot(Rf@np.array([0,-1,0]), front)  # >0 = forearm toward biceps side
    return E,H,flex
P={"chest s":(-1.3,.45,1.25),"chest p":(-1.5,.25,.15),"lat s":(-2.9,.25,0),"lat p":(-1.3,.4,.45),
   "row s":(-1.2,.2,0),"row p":(-.85,.2,.8),"sp s":(-.1,1.35,-1.4),"sp p":(-.05,2.6,0),
   "curl s":(-.6,.15,-.2),"curl p":(-.6,.15,-1.7),"push s":(-.15,.1,-1.5),"push p":(-.15,.1,-.1),"lr p":(-.1,1.5,0)}
if __name__=="__main__":
    for k,(a,b,c) in P.items():
        E,H,f=arm(a,b,c); print(f"{k:8s} E={np.round(E,3)} H={np.round(H,3)} flex={f:+.2f}")
