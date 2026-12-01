# R131 — Publish the Kann Audits report

Status: **implemented; [PR #208](https://github.com/BitChillRSK/dca-contracts/pull/208) open** · Assigned: yes (2026-12-02) · Optional/further-review: no

Base: `main` at `7eda3e24` (R130, [#207](https://github.com/BitChillRSK/dca-contracts/pull/207), merged).

## Objective

Publish Kann Audits' final report under `audits/manual/`, apart from the automated runs, and make the
audit index and `AUDIT_GUIDE.md` point to it. Documents only; no executable code changes.

## Background

Kann Audits' researchers reviewed the 17 relaunch implementation files under `src/` by hand from 16 to 23
November 2026 and reviewed the fixes from 25 November to 1 December. The final report counts 6 Low
and 30 Informational findings (22 fixed, 14 acknowledged), with `8cf01e68` as the final commit. The
findings were filed as issues in a private repository, and the specs cite those issue numbers; the
report uses its own IDs.

The three October 2026 reports are automated runs by BitChill. The Kann report is the only relaunch
review by outside researchers, so it gets its own folder, `audits/manual/`. The automated runs stay
where they are, so the paths that earlier specs quote stay valid.

## Open product decisions

**none.** Owner decisions (2026-12-02): publish the final report; keep it in a subfolder of its own.

The file is named like the 2025 reports, date then reviewer. The date is 2026-12-01, when the fix review
ended and Kann delivered this version: the report covers commits through `8cf01e68`. Its cover still
gives 23 November, the end of the first review, as the date reported.

## Scope

- [x] `audits/manual/2026-12-01-Kann-Audits.pdf`: the final report, byte for byte as Kann sent it
  (SHA-256 `fcb79525b6d6f3929df272b27acbc111cb73ce2c2b3ff5d93ddf4d618193c31e`).
- [x] `audits/README.md`: the Kann row and section give the scope, the review dates, the counts, the
  report link, and the mapping from issue numbers to report IDs.
- [x] `AUDIT_GUIDE.md`: the audit-history paragraph points to the report and the mapping.

## Out of scope

- Moving the automated reports or the 2025 reports.
- The **Required before mainnet** list in `AUDIT_GUIDE.md`.
- Any change to `src/`, tests or scripts.

## Files likely touched

`audits/manual/2026-12-01-Kann-Audits.pdf`, `audits/README.md`,
`AUDIT_GUIDE.md`, this spec, `docs/relaunch/README.md`, `docs/relaunch/IMPLEMENTATION_ORDER.md`.

## Required tests

None: only documents change (`AGENTS.md`, **Scale the gate to the change**).

## Success criteria

- [x] The published PDF's SHA-256 matches the hash above.
- [x] Every relative link added in `audits/README.md` and `AUDIT_GUIDE.md` resolves.
- [x] The mapping covers every report ID, L-01 to L-06 and I-01 to I-30, exactly once.

## Reviewer checklist

- [ ] Matches **Scope**; nothing from **Out of scope**.
- [ ] No private-repository issue is linked from a public document.

## ABI / deploy / cutover impact

None.
