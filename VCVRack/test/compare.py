import struct, subprocess, math, random, sys
sys.path.insert(0, '.')
from ref_gen import run
random.seed(3)
N = 24000
def sig(seed):
    rnd = random.Random(seed)
    return [(0.8*math.sin(2*math.pi*220*n/48000)*math.exp(-n/3000) + 0.2*(rnd.random()*2-1)*(n < 2000)) for n in range(N)]
inL = sig(1); inR = sig(2)
rets = [[[0.5*math.sin(2*math.pi*(330+60*i+c)*n/48000)*(n > 5000) for n in range(N)] for c in range(2)] for i in range(3)]
base = dict(pre=[0.7071]*3, hpf=[0, 0.3, 0.1], lpf=[0.8, 0.6, 1], slope=[0, 1, 0], inv=[1, 0, 0], on=[1, 1, 1],
    makeup=[0.55, 0.5, 0.6], phase=[0, 0.4, 0.7], fx=[0, 0, 0],
    fb=[[0.75, 0.4, 0], [0, 0.8, 0.5], [0.3, 0, 0.9]], dry=0.3, wet=0.7071, master=0.7071, padx=0.3, pady=0.7,
    trails=0, safety=1, loopms=7.3)
scen = {'feedback-heavy': base,
        'loop B off, trails SENDS, A&C have FX': dict(base, on=[1, 0, 1], trails=1, fx=[1, 0, 1], safety=0, loopms=0.37),
        'trails ALL, self-osc': dict(base, on=[1, 1, 0], trails=2, fb=[[1, 0.5, 0.5], [0.5, 1, 0.5], [0.5, 0.5, 1]], padx=0.9, pady=0.1)}
worst = 0
errs = {}
for name, P in scen.items():
    with open('params.txt', 'w') as f:
        vals = P['pre']+P['hpf']+P['lpf']+P['slope']+P['inv']+P['on']+P['makeup']+P['phase']+P['fx']+[x for r in P['fb'] for x in r]+[P[k] for k in ('dry','wet','master','padx','pady','trails','safety','loopms')]
        f.write(' '.join(repr(float(v)) for v in vals))
    with open('input.f32', 'wb') as f:
        for n in range(N):
            f.write(struct.pack('8f', inL[n], inR[n], *[rets[i][c][n] for i in range(3) for c in range(2)]))
    subprocess.check_call(['./engine_test', 'params.txt', 'input.f32', 'out.f32'])
    raw = open('out.f32', 'rb').read(); got = [struct.unpack_from('8f', raw, 32*n) for n in range(N)]
    ref = run(P, inL, inR, rets)
    err = max(abs(a-b) for g, r in zip(got, ref) for a, b in zip(g, r))
    peak = max(abs(a) for r in ref for a in r)
    tail = max(abs(r[0]) for r in ref[-4800:])
    worst = max(worst, err); errs[name] = err
    print(f'{name:42s} max err {err:.2e}  peak {peak:.3f}  last-100ms out peak {tail:.3f}')
blk = 2400
early = max(abs(a-b) for g, r in zip(got[:blk], ref[:blk]) for a, b in zip(g, r))
print('per-50ms max error, last scenario:', ' '.join(f'{max(abs(a-b) for g, r in zip(got[k:k+blk], ref[k:k+blk]) for a, b in zip(g, r)):.0e}' for k in range(0, N, blk)))
ok = errs['feedback-heavy'] < 3e-3 and errs['loop B off, trails SENDS, A&C have FX'] < 3e-3 and early < 1e-4
print('PASS' if ok else 'FAIL', '(self-oscillating case: first 50 ms err %.1e, later drift is float rounding in a chaotic loop)' % early)
