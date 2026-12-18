"""L9 (fee bounds) and L10 (fee and net monotone) as a chain of small steps z3 can close.
Each step is proved by showing its negation UNSAT over unbounded integers. Products that would make a step
nonlinear are named (P, Q, K, N0, N1 ...) and linked by the identity steps, so every step is either a
polynomial identity, a sign fact, a cancellation by a positive factor, or linear. The chain is written
beside each block. Integer semantics equal EVM semantics because PurchaseFees.sol:197-215 cannot wrap for
x < 2^96, M <= 500 (numerator < 2^203, denominator < 2^110), and halmos P3b/P3c prove the bytecode computes
exactly F(x) = floor(M x / B) on x <= L (or m == M) and floor(num(x) / (x B)) on x > L.
Run: python -I lemmas_z3_fee.py
"""
import time
from z3 import Ints, Solver, And, Not, Implies, unsat, sat

B = 10_000
x, L, m, M = Ints("x L m M")
Fx, F1, fm, fM, P, Q, K, N0, N1, Z, y, u, v, w = Ints("Fx F1 fm fM P Q K N0 N1 Z y u v w")
cfg = [L >= 0, m >= 0, M >= m, M <= 500]


def num(z):
    return m * z * z + (M - m) * L * (2 * z - L)


def prove(name, hyps, goal, t_ms=60_000):
    s = Solver()
    s.set("timeout", t_ms)
    s.add(*hyps)
    s.add(Not(goal))
    t = time.time()
    r = s.check()
    tag = "PROVED (negation unsat)" if r == unsat else ("REFUTED" if r == sat else "UNKNOWN/" + str(r))
    print(f"{name:<66} {tag:<24} {time.time() - t:6.2f}s", flush=True)
    if r == sat:
        print("   ", s.model(), flush=True)


# generic facts used by the chain
prove("G1 sign: u,v,w >= 0 => u*v*w >= 0", [u >= 0, v >= 0, w >= 0], u * v * w >= 0)
prove("G2 scale: y >= 0, P <= Q => y*P <= y*Q", [y >= 0, P <= Q], y * P <= y * Q)
prove("G3 cancel: y > 0, y*P <= y*Q => P <= Q", [y > 0, y * P <= y * Q], P <= Q)
prove("G4 cancel strict: y > 0, y*P < y*Q => P < Q", [y > 0, y * P < y * Q], P < Q)
prove("G5 squares: 0 <= L < x => L*L <= x*(x+1)", [L >= 0, L < x], L * L <= x * (x + 1))

# L9: on the curve (x > L >= 0), m x^2 <= num(x) <= M x^2, so floor(m x/B) <= F(x) <= floor(M x/B) <= x
prove("L9.1 identity num(x) - m x^2 = (M-m) * L * (2x - L)", [], num(x) - m * x * x == (M - m) * L * (2 * x - L))
prove("L9.2 identity M x^2 - num(x) = (M-m) * (x-L) * (x-L)", [], M * x * x - num(x) == (M - m) * (x - L) * (x - L))
#   G1 with (M-m, L, 2x-L) and (M-m, x-L, x-L) => m x^2 <= num(x) <= M x^2 on the curve.
#   Upper: F*x*B <= num <= M*x*x; G3 with y = x, P = F*B, Q = M*x gives F*B <= M*x; then linear:
prove("L9.3 F*B <= Q, fM*B <= Q < (fM+1)*B => F <= fM", [Fx * B <= Q, fM * B <= Q, Q < (fM + 1) * B], Fx <= fM)
#   Lower: (F+1)*x*B > num >= m*x*x; G4 with y = x gives m*x < (F+1)*B; then linear:
prove("L9.4 P < (F+1)*B, fm*B <= P => fm <= F", [P < (Fx + 1) * B, fm * B <= P], fm <= Fx)
prove("L9.5 fee <= amount: F*B <= M*x, M <= 500, x >= 0 => F <= x", [Fx * B <= Q, Q <= 500 * x, x >= 0], Fx <= x)

# L10a: F(x+1) >= F(x).  Curve: N0 = num(x), N1 = num(x+1).
prove("L10.1 identity x*num(x+1) - (x+1)*num(x) = m x (x+1) + (M-m) L^2", [],
      x * num(x + 1) - (x + 1) * num(x) == m * x * (x + 1) + (M - m) * L * L)
#   G1 (m, x, x+1) and (M-m, L, L) => x*N1 >= (x+1)*N0.
#   Fx*x*B <= N0; G2 (y = x+1) => (x+1)*Fx*x*B <= (x+1)*N0 <= x*N1; G3 (y = x) => Fx*(x+1)*B <= N1.
#   N1 < (F1+1)*(x+1)*B; G4 (y = x+1, P = Fx*B, Q = (F1+1)*B) => Fx*B < (F1+1)*B; linear:
prove("L10.2 Fx*B < (F1+1)*B => Fx <= F1", [Fx * B < (F1 + 1) * B], Fx <= F1)
# L10b: net(x+1) >= net(x)  <=>  F(x+1) <= F(x) + 1.
#   Curve: from L10.1, x*N1 - (x+1)*N0 = m K + (M-m) L^2 <= m K + (M-m) K = M K (G5, G2), K = x(x+1).
#   G2 with y = M-m >= 0, P = L*L, Q = K gives (M-m)*L*L <= (M-m)*K; then:
prove("L10.3 (M-m)*LL <= (M-m)*K => m*K + (M-m)*LL <= M*K", [P == (M - m) * L * L, Q == (M - m) * K, P <= Q],
      m * K + P <= M * K)
#   F1*(x+1)*B <= N1 (x G2 by x): F1*B*K <= x*N1;  N0 < (Fx+1)*x*B (x G2 by x+1): (x+1)*N0 < (Fx+1)*B*K.
#   So F1*B*K < (Fx+1)*B*K + M*K, i.e. K*(F1*B - (Fx+1)*B - M) < 0; G4 with K > 0 => linear:
prove("L10.4 F1*B < (Fx+1)*B + M, M <= 500 => F1 <= Fx + 1", [F1 * B < (Fx + 1) * B + M, M <= 500, M >= 0],
      F1 <= Fx + 1)
prove("L10.5 the K step (G4 instance, P = F1*B, Q = (Fx+1)*B + M)",
      [K > 0, P == F1 * B, Q == (Fx + 1) * B + M, K * P < K * Q], F1 * B < (Fx + 1) * B + M)
#   Flat segment (x+1 <= L, or m == M): floor(M(x+1)/B) - floor(Mx/B) in {0, 1} because 0 <= M <= 500 < B:
prove("L10.6 flat step: F = floor(Q/B), F1 = floor((Q+M)/B), 0 <= M < B => F <= F1 <= F+1",
      [Fx * B <= Q, Q < (Fx + 1) * B, F1 * B <= Q + M, Q + M < (F1 + 1) * B, M >= 0, M <= 500],
      And(Fx <= F1, F1 <= Fx + 1))
#   Boundary x = L -> L+1: F(L) is on the flat segment, F(L+1) on the curve. With K = L+1, Z = M L, N1 = num(L+1):
#   flat Fx*B <= Z < (Fx+1)*B, curve F1*K*B <= N1 < (F1+1)*K*B. Together with the curve (x > L) and flat (x+1 <= L)
#   steps above, this covers every x >= 0.
prove("L10.7 identity num(L+1) = M (L+1)^2 - (M-m)", [], num(L + 1) == M * (L + 1) * (L + 1) - (M - m))
prove("L10.8 identity M(L+1)^2 - (M-m) - M L (L+1) = M L + m", [],
      M * (L + 1) * (L + 1) - (M - m) - M * L * (L + 1) == M * L + m)
#   So N1 = K*Z + Z + m >= K*Z, and N1 <= M*K*K = K*(Z + M):
bnd = cfg + [K == L + 1, Z == M * L, N1 == num(L + 1)]
prove("L10.9 boundary: K*Z <= N1", bnd, K * Z <= N1)
prove("L10.10 boundary: N1 <= K*(Z + M)", bnd, N1 <= K * (Z + M))
#   F(L+1) >= F(L): K*(Fx*B) <= K*Z <= N1 < K*((F1+1)*B); cancelling K > 0 gives Fx*B < (F1+1)*B, then L10.2:
prove("L10.11 boundary K step (lower)", [K == L + 1, L >= 0, Fx * B <= Z, K * Z <= N1, N1 < (F1 + 1) * K * B],
      Fx * B < (F1 + 1) * B)
#   F(L+1) <= F(L) + 1: K*(F1*B) <= N1 <= K*(Z + M); cancelling K > 0 gives F1*B <= Z + M; then, linear:
prove("L10.12 boundary K step (upper)", [K == L + 1, L >= 0, F1 * K * B <= N1, N1 <= K * (Z + M)], F1 * B <= Z + M)
prove("L10.13 F1*B <= Z + M, Z < (Fx+1)*B, M <= 500 => F1 <= Fx + 1",
      [F1 * B <= Z + M, Z < (Fx + 1) * B, M >= 0, M <= 500], F1 <= Fx + 1)
