"""Machine check of the lemmas below (the integer math the Halmos specs rely on) over non-negative integers (z3 NIA).

This checks the MATH, not the bytecode. It is sound for the production paths because every product in
those formulas is checked arithmetic in 0.8.36 (a wrap reverts) and EVM DIV is floor division, so on a
non-reverting path the EVM values equal these integer values. floor/ceil are encoded by their defining
inequalities, so no division appears in the queries. Each lemma is proved by showing its negation UNSAT.
Run: python -I lemmas_z3.py   (written against z3-solver 4.12.6, where L9 and L10 are `unknown` in one step and
lemmas_z3_fee.py closes them; z3-solver 5.5.0 also proves them in one step)
"""
import time
from z3 import Ints, Int, Solver, And, Or, Not, Implies, unsat, sat, set_param

D = 10**27  # RAY: i_exchangeRateDecimals on LayerBank
B = 10_000
TIMEOUT_MS = 120_000


def floor_def(q, num, den):  # q == floor(num / den), den > 0
    return And(q * den <= num, num < (q + 1) * den)


def ceil_def(c, num, den):  # c == ceil(num / den), den > 0, num >= 0
    return And(c * den >= num, (c - 1) * den < num, c >= 0)


def prove(name, hyps, goal):
    s = Solver()
    s.set("timeout", TIMEOUT_MS)
    s.add(*hyps)
    s.add(Not(goal))
    t = time.time()
    res = s.check()
    dt = time.time() - t
    tag = "PROVED (negation unsat)" if res == unsat else ("REFUTED (model below)" if res == sat else "UNKNOWN/" + str(res))
    print(f"{name:<38} {tag:<26} {dt:7.2f}s")
    if res == sat:
        print("   ", s.model())
    return res


a, s, r, c, v, y, w, z, q = Ints("a s r c v y w z q")
nonneg = [a >= 0, s >= 0]
idx = [r >= D]

# L1/L2 (P1a, P1b): v = floor(ceil(aD/r) * r / D)
h = nonneg + idx + [ceil_def(c, a * D, r), floor_def(v, c * r, D)]
prove("L1  toStable(toShares(a)) >= a", h, v >= a)
prove("L2  (v - a)*D < r", h, (v - a) * D < r)

# L3 (P1c): a <= floor(sr/D) => ceil(aD/r) <= s
h = nonneg + idx + [floor_def(v, s * r, D), a <= v, ceil_def(c, a * D, r)]
prove("L3  a<=toStable(s) => toShares(a)<=s", h, c <= s)

# L4 (P1d): ceil(floor(sr/D) D / r) <= s
h = nonneg + idx + [floor_def(v, s * r, D), ceil_def(c, v * D, r)]
prove("L4  toShares(toStable(s)) <= s", h, c <= s)

# L5 (P1e): r >= D: ceil(aD/r) <= a, and a > 0 => >= 1
h = nonneg + idx + [ceil_def(c, a * D, r)]
prove("L5  toShares(a) <= a", h, c <= a)
prove("L5' a>0 => toShares(a) >= 1", h + [a > 0], c >= 1)

# L6 (P1k/P1j): y = floor(sr/D); rd(z) = floor((zD + floor(r/2)) / r) (half-up rayDiv)
h2 = Int("h2")
rd_y, rd_y1 = Ints("rd_y rd_y1")
h = [s >= 1] + idx + [floor_def(y, s * r, D), floor_def(h2, r, 2), floor_def(rd_y, y * D + h2, r),
                      floor_def(rd_y1, (y + 1) * D + h2, r)]
prove("L6a rd(y) in {s-1, s}", h, Or(rd_y == s, rd_y == s - 1))
prove("L6b rd(y) = s-1 => rd(y+1) = s", h, Implies(rd_y == s - 1, rd_y1 == s))
prove("L6c rd(y) <= s (no over-burn)", h, rd_y <= s)

# L7 (P1g/h): clamp row weight <= value of burned shares; unclamped row weight a <= toStable(ceil)
#   (unclamped: L1; clamped: equality). Monotonicity of toStable for the per-user total:
s1, s2, v1, v2 = Ints("s1 s2 v1 v2")
h = idx + [s1 >= 0, s2 >= s1, floor_def(v1, s1 * r, D), floor_def(v2, s2 * r, D)]
prove("L7a toStable monotone in s", h, v1 <= v2)
#   superadditivity: floor(s1 r/D) + floor(s2 r/D) <= floor((s1+s2) r/D)
v12 = Int("v12")
h = idx + [s1 >= 0, s2 >= 0, floor_def(v1, s1 * r, D), floor_def(v2, s2 * r, D), floor_def(v12, (s1 + s2) * r, D)]
prove("L7b sum of row values <= value of sum", h, v1 + v2 <= v12)

# L8 (P2c): n = 3 rows + fee row, sum(net) + F = G > 0, Q >= 0
Q, G, n0, n1, n2, F, f0, f1, f2, fF = Ints("Q G n0 n1 n2 F f0 f1 f2 fF")
h = [Q >= 0, n0 >= 0, n1 >= 0, n2 >= 0, F >= 0, G == n0 + n1 + n2 + F, G > 0,
     floor_def(f0, Q * n0, G), floor_def(f1, Q * n1, G), floor_def(f2, Q * n2, G), floor_def(fF, Q * F, G)]
prove("L8  sum credits + fee <= Q", h, f0 + f1 + f2 + fF <= Q)
prove("L8' Q - total <= n (=3)", h, Q - (f0 + f1 + f2 + fF) <= 3)

# L9 (P3a): curved branch, x > L >= 0, 0 <= m <= M <= 500
x, L, m, M, Fx = Ints("x L m M Fx")
cfg = [L >= 0, m >= 0, M >= m, M <= 500]
num = m * x * x + (M - m) * L * (2 * x - L)
h = cfg + [x > L, floor_def(Fx, num, x * B)]
fm, fM = Ints("fm fM")
prove("L9a curved fee >= floor(m x / B)", h + [floor_def(fm, m * x, B)], Fx >= fm)
prove("L9b curved fee <= floor(M x / B)", h + [floor_def(fM, M * x, B)], Fx <= fM)
prove("L9c curved fee <= x (fee never exceeds amount)", h, Fx <= x)

# L10 (P3d): monotone step x -> x+1 across both branches
F1 = Int("F1")
def fee(Fv, xv):
    flat = floor_def(Fv, M * xv, B)
    curved = floor_def(Fv, m * xv * xv + (M - m) * L * (2 * xv - L), xv * B)
    return Or(And(xv <= L, flat), And(xv > L, curved))
h = cfg + [x >= 0, fee(Fx, x), fee(F1, x + 1)]
prove("L10a F(x+1) >= F(x)", h, F1 >= Fx)
prove("L10b net(x+1) >= net(x)", h, (x + 1) - F1 >= x - Fx)

# L11 (P4c): m' = ceil(min R / quoted); Q >= m'  <=>  Q * quoted >= min * R
mn, R, qt, mp = Ints("mn R qt mp")
h = [mn >= 0, R >= 0, qt > 0, Q >= 0, ceil_def(mp, mn * R, qt)]
prove("L11 Q >= ceil(minR/quoted) <=> Q*quoted >= min*R", h, (Q >= mp) == (Q * qt >= mn * R))
