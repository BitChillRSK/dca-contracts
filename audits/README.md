# Security reviews

For the current scope, trust boundaries, and accepted risks, start with
[`AUDIT_GUIDE.md`](../AUDIT_GUIDE.md).

Reports are filed by who performed the review. [`independent/`](./independent/) holds reviews by
outside security researchers. [`in-house/`](./in-house/) holds BitChill's own runs of automated
auditors. [`v1/`](./v1/) holds the 2025 independent reviews of the V1 protocol, which the relaunch
replaces.

| Date | Reviewer | Kind | Code reviewed | Findings | Report |
|------|----------|------|---------------|----------|--------|
| April 2025 | [Ivan Fitro](https://twitter.com/FitroIvan) | Manual | V1 protocol (Tropykus and Sovryn lending, Money on Chain purchases) | 3 Medium, 4 Low, 2 Info | [PDF](./v1/2025-04-29-Ivan-Fitro.pdf) |
| June 2025 | [Ivan Fitro](https://twitter.com/FitroIvan) | Manual | Mitigations of the April findings, and the Uniswap V3 integration | 1 Low, 1 Info | [PDF](./v1/2025-06-02-Ivan-Fitro.pdf) |
| 2026-10-02 | [Krait](https://github.com/ZealynxSecurity/krait) by [Zealynx Security](https://zealynx.io) | Automated (AI) | Relaunch `src/` at `5a9ff0fe`, without `src/tropykus-legacy/` (not deployed) | 0 Critical, 0 High, 0 Medium; observations only | [report](./in-house/2026-10-02-Krait/krait-report.md) · [JSON](./in-house/2026-10-02-Krait/krait-findings.json) · [candidates](./in-house/2026-10-02-Krait/findings/) |
| 2026-10-06 | Nethermind AuditAgent (BitChill-supplied report) | Automated (AI) | Relaunch at `284b3500` on `docs/r113-audit-readiness-docs`; 37 contracts listed in the report | Original: 3 Medium, 3 Low; all six have explicit BitChill dispositions | [original report](./in-house/2026-10-06-Nethermind/audit-agent-report.md) · [provenance and dispositions](./in-house/2026-10-06-Nethermind/README.md) |
| 2026-10-13 | [Pashov skills](https://github.com/pashov/skills) solidity-auditor by Pashov Audit Group | Automated (AI) | Relaunch at `d5c09c32` on `refactor/r115-drop-single-rbtc-withdraw`; `src/` without `src/tropykus-legacy/`, and the deploy scripts | 2 findings (confidence 75), 28 leads; owner-approved [dispositions](../docs/relaunch/PASHOV_TRIAGE_DECISIONS.md) | [report](./in-house/2026-10-13-Pashov-Skills/dca-contracts-pashov-ai-audit-report-20261013-135445.md) · [provenance and triage notes](./in-house/2026-10-13-Pashov-Skills/README.md) |
| 2026-10-16 | [Pashov skills](https://github.com/pashov/skills) X-Ray | Automated (AI) pre-audit map | Same `src/` as the 2026-10-13 scan | No findings; invariants, entry points and threat model | [X-Ray](./in-house/2026-10-13-Pashov-Skills/x-ray/x-ray.md) · [notes](./in-house/2026-10-13-Pashov-Skills/README.md#x-ray) |
| 2026-10-17 | [Pashov skills](https://github.com/pashov/skills) Fizz | Automated (AI-written fuzzing suite, Medusa) | Same `src/` as the 2026-10-13 scan | 106 properties; 0 SHOULD-HOLD failures, 2 EXPLORATORY for review | [report](../fizz_data/report.md) · [properties](../PROPERTIES.md) · [notes](./in-house/2026-10-13-Pashov-Skills/README.md#fizz) |
| November 2026 | Kann Audits | Manual, with a review of the fixes | Relaunch at `a229ea3b`: the 17 relaunch implementation files under `src/`, without the interfaces or the legacy handlers; fixes reviewed through `8cf01e68` | 6 Low, 30 Info; 22 fixed, 14 acknowledged | [PDF](./independent/2026-12-02-Kann-Audits.pdf); fixes in [R121](../docs/relaunch/R121-kann-audit-followups.md)–[R129](../docs/relaunch/R129-kann-fix-review.md) |
| December 2026 | [Zealynx Security](https://zealynx.io) (Carlos Vendrell Felici) | Manual, with stateful fuzzing, mutation testing and formal verification, and a review of the fixes | The 17 relaunch implementation files under `src/` at `6e9a92f` (tag `audit/zealynx-scope`); review days 10 to 16 December | 1 Low, 4 Info; 4 fixed, 1 acknowledged | [PDF](./independent/2026-12-21-Zealynx-Security.pdf); [section below](#zealynx-security-review-december-2026) |


## 2025 manual reviews

Both were performed by Ivan Fitro, an independent researcher (later of Pashov Audit Group and
OpenZeppelin), on the code as it stood in 2025. Several contracts had different names then (`AdminOperations`,
`TropykusDocHandler`), and the findings were addressed in that generation of the code.

The 2026 relaunch changed most of what those reports describe: OpenZeppelin v5.7.0, solc 0.8.36, the
idle, LayerBank, and Sovryn route map, the protected purchase window, exact lending-share consumption,
and fees taken in rBTC. Some 2025 mitigations were later removed or redesigned on purpose, among them
the owner's stuck-rBTC rescue and the hashed schedule id. The reports are evidence about the 2025
code, not about the relaunch. The reason for each later change is in its spec under
[`docs/relaunch/`](../docs/relaunch/).

## Krait AI audit (October 2026)

Krait is Zealynx Security's open-source AI security auditor. BitChill ran it on the relaunch code; it is
an automated audit, not a manual engagement by Zealynx Security's auditors. The report is as Krait
produced it, with a **Resolution** section at the end stating what BitChill fixed or accepted. The
`findings/` folder holds all 33 candidates Krait raised and the reason each was kept, downgraded, or
dismissed. Limits the report states: external protocol source (Money on Chain, Sovryn, LayerBank,
Uniswap) was not in scope, and the repository's test and fork lanes were not run as part of the audit.
The R112 response changed comments and documents. R114 later changes lending accounting, so the
final release differs from the code Krait audited.

The report and its candidate files cite documents as they stood at `5a9ff0fe`. Where a candidate
cites README "Compromised swapper", that procedure is in
[`docs/relaunch/CUTOVER_RUNBOOK.md`](../docs/relaunch/CUTOVER_RUNBOOK.md#compromised-swapper).

## Nethermind AuditAgent scan (October 2026)

BitChill supplied this automated report from Nethermind's AuditAgent.
It is not a manual engagement by Nethermind's auditors.
The original artifact is unchanged; its companion document records provenance, reproductions, and all six decisions.
None of the six mechanisms is dismissed as a false positive.
BitChill resolves the batch failure in findings 1/5/6 with one per-row share clamp and funded weights.
It accepts the peg and unsupported-wallet limitations and mitigates manager assignment mistakes
through deployment checks. The [dispositions](./in-house/2026-10-06-Nethermind/README.md) describe the remaining risks.
The reproductions use local mocks; they do not measure live incidence or prove profitable pool manipulation.

The follow-up changes executable lending and purchase accounting. Regression tests and full default,
deploy, and lending-fork gates validate those changes. The original report remains byte-identical.
The final release must be reviewed with these fixes; the report describes the earlier audited revision.

## Pashov skills AI scan (October 2026)

BitChill ran Pashov Audit Group's open-source solidity-auditor skill in Claude Code on the relaunch code.
It is an automated scan, not an engagement with Pashov Audit Group's auditors.
The scan ran 3 passes of 12 agents, and all 36 agent runs returned a report.
The report is the unchanged output of the skill. It has 2 findings at confidence 75 and 28 leads.
A lead is a code smell with an incomplete exploit path, not a scored finding.
The owner approved a disposition for each finding and lead in the
[disposition register](../docs/relaunch/PASHOV_TRIAGE_DECISIONS.md); R117 and R118 implement the
selected fixes. The [companion document](./in-house/2026-10-13-Pashov-Skills/README.md) records provenance,
the judging rules, and triage notes.

After the scan, BitChill ran two more skills from the same repository on the same `src/`.
X-Ray wrote a pre-audit map: invariants, entry points and a threat model. It has no findings.
Fizz wrote and ran a stateful fuzzing suite, [`test/fizz/`](../test/fizz/), with 106 properties
against local mocks of the venues. No SHOULD-HOLD property failed. Two EXPLORATORY properties failed.
One confirms the scan's lead on deposits inside the protected window, which is dust without a lending
loss. The other was too strong for an owner-set 1-wei minimum. The campaign was short (8.5 minutes).
The companion document has the details and the limits.

## Kann Audits review (November 2026)

Kann Audits' security researchers reviewed the relaunch code by hand from 16 to 23 November 2026, then
reviewed BitChill's fixes from 25 November to 1 December. The scope was the 17 relaunch implementation
files under `src/` (1,531 nSLOC). The interfaces and the legacy handlers in `src/sovryn-legacy/` and
`src/tropykus-legacy/` were not in scope.
[R130](../docs/relaunch/R130-interface-natspec.md) checks their documentation against the fixed code.
The [report](./independent/2026-12-02-Kann-Audits.pdf) names `c53ca0e9` as the
audited commit. Its in-scope files are identical to `a229ea3b`, the commit the specs cite. The final
commit is `8cf01e68`.

The report counts 6 Low and 30 Informational findings, no Critical, High or Medium: 22 fixed and 14
acknowledged. Each finding ends with BitChill's response. The fixes and documentation changes are
[R121](../docs/relaunch/R121-kann-audit-followups.md) to
[R129](../docs/relaunch/R129-kann-fix-review.md).

The researchers filed their findings as GitHub issues in a private repository, and the specs cite those
issue numbers. They map to the report as follows:

| Report | Issue |
|--------|-------|
| L-01, L-02, L-03, L-04, L-05, L-06 | #1, #14, #3, #4, #7, #17 |
| I-01, I-02, I-03 | #10, #12, #16 |
| I-04 to I-06, I-23 to I-28 | #18; I-23 and I-26 also #20 items 6 and 4 |
| I-07 | #19 |
| I-08 to I-14, I-29 | #20 |
| I-15, I-16, I-17, I-18 | #21, #22, #23, #24 |
| I-19, I-20 | #27, #28 (found in the fix review) |
| I-21, I-22 | #5, #6 |
| I-30 | #25 |

The report leaves out #9, #13, #26 and one item of #18, which were documented in the repository before
the review, and does not count one other item of #18. #2 was closed as invalid and #15 as a duplicate
of #14. BitChill's responses treat #8 as not an issue and #11 as a duplicate of #4.

## Zealynx Security review (December 2026)

Carlos Vendrell Felici of [Zealynx Security](https://zealynx.io) reviewed the relaunch code by hand on five
days between 10 and 16 December 2026. The scope was the 17 relaunch implementation files under `src/`, at
the frozen commit `6e9a92f46c7e86cc07c7d57276c05c7030f21649` (tag `audit/zealynx-scope`), the same files as
Kann Audits' review. The interfaces, the legacy handlers, the deployment scripts and the off-chain services
were not in scope. The report also records which keeper changes it read, for L-01 and I-04. The
[final report](./independent/2026-12-21-Zealynx-Security.pdf) is dated 21 December 2026.

The report counts one Low and four Informational findings, and no Critical, High or Medium. Four are fixed
and one is acknowledged. No fix changed the audited Solidity files.

| ID | Finding | Status |
|----|---------|--------|
| L-01 | Stale schedules could delay weekly DOC purchases | Fixed in the keeper, which now drops stale schedules and retries. The contract keeps its all-or-nothing batches ([R66](../docs/relaunch/R66-batch-row-front-running.md)). A retry inside the protected window still needs an operator. |
| I-01 | Sender fees could leave idle balances underfunded | Acknowledged. BitChill accepts the risk, stated in [`AUDIT_GUIDE.md`](../AUDIT_GUIDE.md). The proposed contract check, [#216](https://github.com/BitChillRSK/dca-contracts/pull/216), was closed without merging. |
| I-02 | The guide understated price risk on Uniswap | Fixed in documentation, [#215](https://github.com/BitChillRSK/dca-contracts/pull/215). |
| I-03 | Missing checks after the Safe accepts ownership | Fixed in documentation, [#215](https://github.com/BitChillRSK/dca-contracts/pull/215): the cutover runbook now reads and compares every setting after the last accept. |
| I-04 | Large batches could exceed the keeper's gas limit | Fixed in the keeper, which now splits large batches and treats an estimate at the node cap as unknown. The measurements behind it are [R134](../docs/relaunch/R134-handler-row-gas.md), [#217](https://github.com/BitChillRSK/dca-contracts/pull/217). |

L-01 and I-04 are changes to the keeper, which is not in this repository. The report checked L-01 by reading
the code, and I-04 with tests and a run on a local fork. It did not verify the production deployment.

Besides the findings, the review added tests under [`test/zealynx/`](../test/zealynx/): Echidna and Medusa
suites ([#218](https://github.com/BitChillRSK/dca-contracts/pull/218)), Halmos and Z3 proofs
([#219](https://github.com/BitChillRSK/dca-contracts/pull/219)), 22 Foundry tests that catch 24 deliberate
changes the earlier suite missed ([#220](https://github.com/BitChillRSK/dca-contracts/pull/220)), and Kontrol
proofs ([#225](https://github.com/BitChillRSK/dca-contracts/pull/225)).

**Kontrol limits.** Kontrol proved 15 claims: ten that user actions are refused during the five-block
protected purchase window, four that one user cannot change another user's position, and one that a
withdrawal inside the window does not stop the due purchases. Another 15 proofs did not finish. The
proofs start from one state and use the default compiler profile, so they do not cover the `via_ir` build
that is deployed, gas costs, or a purchase being included in time. The same 30 tests also run as ordinary
Foundry tests, and `make check-deploy` runs the whole suite against the `via_ir` build. See
[`test/zealynx/kontrol/README.md`](../test/zealynx/kontrol/README.md).

## Static analysis

`make slither` and `make aderyn` are triaged in
[`docs/relaunch/R73-RELEASE_RECORD.md`](../docs/relaunch/R73-RELEASE_RECORD.md#static-analysis-triage).
Analyzers are not audits.
