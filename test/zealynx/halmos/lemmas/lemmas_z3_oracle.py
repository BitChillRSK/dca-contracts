"""L12 (P4a2): the oracle floor f = floor(u*p/price), u = a*10^(18-d) (USD 18-dec), p in [0.95e18, 1e18].
Integer semantics = EVM semantics: halmos P4a3 proves the bytecode computes exactly this floor, and
u*p < 2^100 * 2^40 * 2^60 for a < 2^100 (no checked-mul revert). Run: python -I lemmas_z3_oracle.py
"""
import time
from z3 import Ints, Solver, And, Not, unsat, sat

u, p, price, f = Ints("u p price f")
h = [u >= 0, p >= 95 * 10**16, p <= 10**18, price > 0, f * price <= u * p, u * p < (f + 1) * price]


def prove(name, goal):
    s = Solver()
    s.set("timeout", 60_000)
    s.add(*h)
    s.add(Not(goal))
    t = time.time()
    r = s.check()
    tag = "PROVED (negation unsat)" if r == unsat else ("REFUTED" if r == sat else "UNKNOWN/" + str(r))
    print(f"{name:<52} {tag:<24} {time.time() - t:6.2f}s", flush=True)


prove("L12a floor*price <= u*1e18 (never above oracle value)", f * price <= u * 10**18)
prove("L12b floor*price > u*p - price (at most 1 wei below pct)", f * price > u * p - price)
# L12b one-shot is slow for z3's NIA; the same fact with the product named (P = u*p) is linear:
P = Ints("P")[0]
s2 = Solver()
s2.set("timeout", 60_000)
s2.add(price > 0, f * price <= P, P < (f + 1) * price, Not(f * price > P - price))
t = time.time()
r = s2.check()
print(f"{'L12b with P = u*p named':<52} {'PROVED (negation unsat)' if r == unsat else 'UNKNOWN/' + str(r):<24} {time.time() - t:6.2f}s", flush=True)

# L12c (P4b): the floor is monotone in the input: a <= a' => floor(a*k/price) <= floor(a'*k/price), k = scale*pct.
a1, a2, k, f1, f2, K1, K2 = Ints("a1 a2 k f1 f2 K1 K2")
s3 = Solver()
s3.set("timeout", 60_000)
# G2 instance (named products K1 = a1*k <= K2 = a2*k for k >= 0) then floors, all linear in the named terms:
s3.add(k >= 0, a1 >= 0, a2 >= a1, price > 0, K1 == a1 * k, K2 == a2 * k, K1 <= K2,
       f1 * price <= K1, K1 < (f1 + 1) * price, f2 * price <= K2, K2 < (f2 + 1) * price, Not(f1 <= f2))
t = time.time()
r = s3.check()
print(f"{'L12c floor monotone in a':<52} {'PROVED (negation unsat)' if r == unsat else 'UNKNOWN/' + str(r):<24} {time.time() - t:6.2f}s", flush=True)
s4 = Solver()
s4.set("timeout", 60_000)
s4.add(k >= 0, a1 >= 0, a2 >= a1, Not(a1 * k <= a2 * k))
t = time.time()
r = s4.check()
print(f"{'L12c.0 a1 <= a2, k >= 0 => a1*k <= a2*k':<52} {'PROVED (negation unsat)' if r == unsat else 'UNKNOWN/' + str(r):<24} {time.time() - t:6.2f}s", flush=True)
