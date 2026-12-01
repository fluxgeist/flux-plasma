# Literal Python transcription of MaxForLive/FluxPlasma.genexpr, used only to check the C++ port.
import math, sys, json, struct

def gainmap(v): return 2*v*v
def fbmap(v): return 1.5*v*v
def makeupmap(v): return 4**(2*v-1)
def softclip(x):
    x2 = x*x; y = x*(27+x2)/(27+9*x2)
    return 1 if x > 3 else (-1 if x < -3 else y)
def chclip(x):
    a = abs(x); y = 0.7 + 0.3*math.tanh((a-0.7)/0.3)
    return x if a <= 0.7 else (-y if x < 0 else y)
def gates(onv, tr):
    gi = gfi = gr = gfo = 1
    if onv < 0.5:
        gi = 0
        if tr < 0.5: gfi = gr = gfo = 0
        elif tr < 1.5: gr = 0
    return gi, gfi, gr, gfo
def padgains(x, y):
    px = 2*x-1; py = 2*y-1; ln = math.sqrt(px*px+py*py); k = 1/ln if ln > 1 else 1
    px *= k; py *= k
    a = max(0, (1+2*(px*0.8660254-py*0.5))/3); b = max(0, (1+2*py)/3); c = max(0, (1+2*(-px*0.8660254-py*0.5))/3)
    s = a+b+c
    f = lambda q: math.sqrt(q/s) if s > 0 else 0.57735
    return f(a), f(b), f(c)
def coefs(f, high, sr):
    w = 2*math.pi*f/sr; c = math.cos(w); s = math.sin(w); al = s/(2*0.70710678); a0 = 1+al
    b0 = (1+c)/2/a0 if high else (1-c)/2/a0
    b1 = -(1+c)/a0 if high else (1-c)/a0
    return b0, b1, b0, -2*c/a0, (1-al)/a0

class Sm:
    def __init__(s): s.s = 0
    def __call__(s, t): s.s = s.s + (t-s.s)*0.0015; return s.s
class Filt:
    def __init__(s): s.st = [0]*6
    def __call__(s, v, h, l, hk, lk, steep, useh, usel):
        s0, s1, s2, s3, s4, s5 = s.st; y = v
        if useh:
            if steep:
                o = h[0]*y+s0; s0 = h[1]*y-h[3]*o+s1; s1 = h[2]*y-h[4]*o; y = o
            else:
                s4 = s4+hk*(y-s4); y = y-s4
        if usel:
            if steep:
                o = l[0]*y+s2; s2 = l[1]*y-l[3]*o+s3; s3 = l[2]*y-l[4]*o; y = o
            else:
                s5 = s5+lk*(y-s5); y = s5
        s.st = [s0, s1, s2, s3, s4, s5]
        return y
class Ret:
    def __init__(s): s.x1 = s.y1 = s.dx = s.dy = 0
    def __call__(s, v, a, useap, sgn, dcc):
        w = v
        if useap:
            yy = a*w+s.x1-a*s.y1; s.x1 = w; s.y1 = yy; w = s.y1
        d = w-s.dx+dcc*s.dy; s.dx = w; s.dy = d
        return chclip(s.dy*sgn)
class Dly:
    def __init__(s, n): s.b = [0.0]*n; s.w = 0; s.n = n
    def write(s, x): s.b[s.w] = x; s.w = (s.w+1) % s.n
    def read(s, d):  # gen~ linear interpolation, d samples back
        i = int(math.floor(d)); f = d-i
        a = s.b[(s.w-i) % s.n]; b = s.b[(s.w-i-1) % s.n]
        return a+(b-a)*f

def run(P, inL, inR, rets, sr=48000.0):
    L = 'abc'
    sms = {}
    def sm(key, t):
        if key not in sms: sms[key] = Sm()
        return sms[key](t)
    filts = {k: Filt() for k in range(6)}; rp = {k: Ret() for k in range(6)}; dl = {k: Dly(10000) for k in range(6)}
    out = []
    tr = math.floor(P['trails']+0.5)
    for n in range(len(inL)):
        g = [gates(P['on'][i], tr) for i in range(3)]
        pa = padgains(P['padx'], P['pady']); wetg = gainmap(P['wet'])
        pre = [sm(('pre', i), gainmap(P['pre'][i])*g[i][0]) for i in range(3)]
        mix = [sm(('mix', i), pa[i]*wetg*g[i][2]) for i in range(3)]
        mk = [sm(('mk', i), makeupmap(P['makeup'][i])) for i in range(3)]
        sg = [sm(('sg', i), -1 if P['inv'][i] > 0.5 else 1) for i in range(3)]
        fb = [[sm(('fb', f, t), fbmap(P['fb'][f][t])*g[f][3]*g[t][1]) for t in range(3)] for f in range(3)]
        dryg = sm('dry', gainmap(P['dry'])); mst = sm('mst', gainmap(P['master']))
        nz = 0
        ds = max(1, P['loopms']*sr/1000)
        dcb = 1-2*math.pi*8/sr
        r = [[0, 0] for _ in range(3)]
        for i in range(3):
            t = math.tan(math.pi*min(20000*0.0025**P['phase'][i], sr*0.45)/sr); ap = (t-1)/(t+1)
            for c in range(2):
                e = rets[i][c][n] if P['fx'][i] > 0.5 else dl[i*2+c].read(ds)
                r[i][c] = rp[i*2+c](e, ap, P['phase'][i] > 0.001, sg[i], dcb)
        sends = [[0, 0] for _ in range(3)]
        vin = [inL[n], inR[n]]
        for t in range(3):
            hf = min(20*200**P['hpf'][t], sr*0.45); lf = min(200*100**P['lpf'][t], sr*0.45)
            hcf = coefs(hf, 1, sr); lcf = coefs(lf, 0, sr)
            hk = 1-math.exp(-2*math.pi*hf/sr); lk = 1-math.exp(-2*math.pi*lf/sr)
            for c in range(2):
                v = vin[c]*pre[t] + nz*(P['on'][t] > 0.5) + r[0][c]*fb[0][t] + r[1][c]*fb[1][t] + r[2][c]*fb[2][t]
                y = filts[t*2+c](v, hcf, lcf, hk, lk, P['slope'][t] > 0.5, P['hpf'][t] > 0.001, P['lpf'][t] < 0.999)
                z = y*mk[t]
                sends[t][c] = softclip(z) if P['safety'] > 0.5 else max(-16, min(16, z))
        for t in range(3):
            for c in range(2): dl[t*2+c].write(sends[t][c])
        o = []
        for c in range(2):
            x = (vin[c]*dryg + r[0][c]*mix[0] + r[1][c]*mix[1] + r[2][c]*mix[2])*mst
            o.append(softclip(x) if P['safety'] > 0.5 else max(-1, min(1, x)))
        out.append(o + [sends[t][c] for t in range(3) for c in range(2)])
    return out
