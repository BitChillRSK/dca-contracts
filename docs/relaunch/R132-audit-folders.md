# R132 — File audit reports by who performed the review

Status: **implemented; [PR #209](https://github.com/BitChillRSK/dca-contracts/pull/209) open** · Assigned: yes (2026-12-02) · Optional/further-review: no

Base: `main` at `5504f2b1` (R131, [#208](https://github.com/BitChillRSK/dca-contracts/pull/208), merged).

## Objective

Group the reports under `audits/` by who performed the review: `independent/` for outside security
researchers, `in-house/` for BitChill's own runs of automated auditors, and `v1/` for the 2025
reviews of the V1 protocol. Files move unchanged; links follow them. Documents only.

## Background

R131 filed the Kann Audits report under `audits/manual/`, next to the three October 2026 automated
runs at the top of `audits/` and the 2025 reports in `audits/pre-relaunch/`. Method and performer
coincide today, but the performer is what tells a reader how much weight a report carries, and it
stays meaningful if a firm ever signs an automated review. The repository already calls the old
protocol V1.

## Open product decisions

**none.** Owner decision (2026-12-02): `independent/`, `in-house/` and `v1/`.

## Scope

- [x] `audits/2026-10-02-Krait/`, `audits/2026-10-06-Nethermind/` and `audits/2026-10-13-Pashov-Skills/`
  move to `audits/in-house/`; `audits/manual/` becomes `audits/independent/`; `audits/pre-relaunch/`
  becomes `audits/v1/`. Every report is byte-identical.
- [x] Relative links that point into or out of the moved folders follow them: `audits/README.md`, the
  Nethermind and Pashov companion READMEs, `AUDIT_GUIDE.md`, `PASHOV_TRIAGE_DECISIONS.md`, and the
  report path in `fizz_data/invariant-context.md`.
- [x] `audits/README.md` states what each folder holds.
- [x] The public docs site links the old 2025 paths and lacks the Kann report:
  [docs#17](https://github.com/BitChillRSK/docs/issues/17) (`AGENTS.md`, **Consumer follow-up**).

## Out of scope

- Historical specs and logs that quote the old paths as plain text (R112–R118, R125, R131,
  `IMPLEMENTATION_ORDER.md` rows, `fizz_data/run-progress.md`): they record what each PR did.
- Any change to a report's content, to `src/`, tests or scripts.

## Files likely touched

`audits/**`, `AUDIT_GUIDE.md`, `docs/relaunch/PASHOV_TRIAGE_DECISIONS.md`,
`fizz_data/invariant-context.md`, this spec, `docs/relaunch/README.md`,
`docs/relaunch/IMPLEMENTATION_ORDER.md`.

## Required tests

None: only documents move or change (`AGENTS.md`, **Scale the gate to the change**).

## Success criteria

- [x] `git diff -M --summary` shows every report as a 100% rename.
- [x] No relative Markdown link in the repository points at a missing audit path.

## Reviewer checklist

- [ ] Matches **Scope**; nothing from **Out of scope**.

## ABI / deploy / cutover impact

None in the contracts. Links to the old paths from outside this repository break; the docs site is
[docs#17](https://github.com/BitChillRSK/docs/issues/17).
