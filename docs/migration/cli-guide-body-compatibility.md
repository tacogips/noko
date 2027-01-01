# CLI guide body compatibility

## Decision and evidence

Change only the physical bytes of `odin/guides/text/ai.md` and
`odin/guides/text/connector.md` in the implementation. This document is the
design only. The reference is `b3a41081556cb72e0e0ce1b00e2d5e1e68c36df1`.
At design HEAD `16666d314` the only intervening file is
[cli-test-selection.md](cli-test-selection.md).

The supplied `.riela/incoming/guide-parent.log` ends with nine tests and
one failure, `guides.every_body_has_the_form`. Line 48 reports decimal
226, 128, 147 twice for ai (two UTF-8 U+2013 characters). Line 45 reports
connector too long. The log shows no numeric process exit status. This is
failure evidence only. The separate eight-test expectation in
`verify:help-guides` cannot explain either body defect. Leave counts, test
tags, modes, fixtures, checks, scheduling and all bounds to their existing
owners. Never select away a case to match a count.

## Exact edits

Use reference line numbers, LF throughout, and retain every byte outside the
listed spans. The sizes below are source arithmetic for review. Measure the
actual implementation again before acceptance.

| Body | Original bytes | Change | Expected bytes |
| --- | ---: | ---: | ---: |
| ai | 4582 | -4 | 4578 |
| connector | 8564 | -386 | 8178 |

In ai lines 69 and 76 replace only the range separators with ASCII 0x2D,
giving `1-4096` visible ASCII bytes and descriptor numbers `3-65535`.
Both endpoints remain inclusive. Keep the colon exclusion, EOF, distinct
private pipes, revocation, independent matching grants, request limits,
destination restrictions, one POST, deadline, discard-on-failure, unknown
outcome, no retry and exit guidance verbatim. The separate leaf help in
`odin/aicli/decision_public.odin` states the same limits and stays untouched.

Both edits follow the exact `## Public typed decisions and extractions`
separator. Preserve the entire prefix including the adjacent
`noko ai decide --help` and `noko ai decide-public --help` lines once.
In `tests/quotaquery/discovery.py` and `tests/native_completion/services/quota.py`,
removing that pair from the prefix and prepending the frozen header must
recover the original ai-guide fixture exactly. Candidate guide output uses
the header plus the full current body. Keep the independent original
baseline, transcript, quota anchor, direct help and pipe probes unchanged.

Connector needs at least 372 bytes removed. Replace the following six spans
(1842 bytes including their line feeds) with the corresponding text below
(1456 bytes). Each block ends with one LF. Preserve surrounding blank lines.

**Line 49**

```text
Sign in for your role.
```

**Lines 59-61**

```text
`services.list` takes a project number and lists enabled services only.
Get the number in `projects/N` via separately granted `projects.get`.
Check a service with `services.get`. Absence from the list does not prove it is disabled.
```

**Lines 72-78**

```text
Apply the reviewed preview ID and digest to the same account and target.
Status uses the ID and saved target. Plan workflows with `--plan --snapshot SNAPSHOT --step STEP`.

Register a workflow with operation, account and typed operands in its native step.
Copy the exact snapshot from `noko workflow catalog show`, preview that step
and launch with its ID and confirmation within five minutes of approval.
```

**Lines 87-90**

```text
Resume uses the saved snapshot and never repeats a started change.
After interruption, status can poll saved operations even after approval expires.
If the reply was lost before Noko saved the operation ID, status reports `outcome_unknown`.
```

**Lines 101-102**

```text
On macOS, offline lists show each executable operation's canonical grant,
example, effect and required account authority.
```

**Lines 113-119**

```text
Use the exact listed suffix for operation help. Set `native.op` to `FAMILY.OP`.
Register with `noko workflow register FILE --output json` and get the snapshot
with `noko workflow catalog show ID`. Launch authority is supplied separately
with the exact `--connector-grant FAMILY.OP@ACCOUNT` and the reviewed rights
for that operation. See `docs/connectors/service-workflow-discovery.md` for
example definitions and catalog commands.
```

Keep every fenced command and example byte-for-byte, including both status
examples. Preserve the local-only offline/read-only scope, untrusted results,
activation, expiry and exit codes. Keep the effects comparison, all pin and
cap requirements and the explicit denial of installation access or directory
authority. Preserve the Google Service network opt-in, one role per account,
exact unchanged operation grant, all 22 operations in their four role rows,
both login examples, expiry recovery and callback warning, target and effect
review, separate plan/apply/confirm/status and stored run/resume examples.
This retains the requirements of [google-service.md](google-service.md).

Leave the entire saved Google productivity and social sections intact,
including direct help links, secondary rights on resume, all eight social
families, account and operation grants, and discovery references. Keep all
Wrike, Resend and Document OCR list and detail examples. Never abbreviate
a suffix, substitute a qualified ID for a bare operation or imply that
discovery grants execution.

## Existing typed boundary

`odin/guides/guides.odin` embeds each body with `#load(..., string)` in
the sorted static table. No new API, imports, allocation, normalization,
runtime file lookup or locale selection. Retain these signatures.

```odin
Guide :: struct {word, summary, body: string}
Request :: enum u8 {Pass, Root, Command, Unknown, Usage}
count :: proc "contextless" () -> int
at :: proc "contextless" (i: int) -> (g: Guide, ok: bool)
find :: proc "contextless" (word: string) -> (g: Guide, ok: bool)
route :: proc "contextless" (args: []string) -> (r: Request, g: Guide)
render :: proc "contextless" (g: Guide, storage: []u8) -> (text: string, ok: bool)
render_root :: proc "contextless" (storage: []u8) -> (text: string, ok: bool)
guide_main :: proc(args: []string) -> (code: int, handled: bool)
```

The last procedure belongs to `odin/cmd/noko/help_main.odin`. It borrows
argv after the program name. Lookup misses return an empty guide and false.
Guide strings have static lifetime. Successful output borrows the host's
16384-byte local buffer until reuse or return. Write synchronously through
`help_write`. Exact fits succeed, short storage returns empty text and false
even if scratch bytes changed. No partial guide is published on overflow.
Pass continues dispatch without writing. Unknown or usage returns 2, render
or write failure 1, success 0. Keep SIGPIPE handling.

In `main.odin` root `--help` and `-h` still select operator discovery.
Guide handling precedes model defaults. Preserve `help`, `help help`,
`help --help`, `help -h` and `--skill` as root forms. Root uses
`text/noko.md`, description `Navigate the noko commands and their guides.`
and exactly one generated bullet per table row. Keep the 57 sorted unique
words, summary rules (10-80 bytes, final period, no colon-space) and
descriptions `Run one agent turn or inspect a quota response.` and
`Install and call versioned local connectors.` unchanged. For each word
`help WORD` and `WORD --skill` must emit exactly
`---\nname: noko-WORD\ndescription: SUMMARY\n---\n\n` plus its physical body.
Keep deeper skill operands with their parser and the existing Darwin social
family guide exception in `guide_main`.

Darwin `connector_family_help` handles separate real connector help before
defaults. Keep the registered family check and the existing guides API.

```odin
Productivity_Help_Request :: enum u8 {Pass, List, Operation, Usage}
Productivity_Help_Status :: enum u8 {Unknown, Ready, No_Space}
productivity_help_request :: proc(args: []string) -> Productivity_Help_Request
productivity_help :: proc(storage: []u8, family, operation: string) -> (string, Productivity_Help_Status)
```

For docs, sheets, drive, calendar and gmail preserve exactly
`FAMILY --help --operations` and `FAMILY OP --help --operation`.
Ordinary help passes through. Malformed selector tails with help remain
usage errors. Empty operation selects all rows internally. The host rejects
an explicit empty suffix. Ready borrows caller storage (32768 bytes in the
host), Unknown and No_Space return empty text, mapped to 2 and 1 respectively.
Keep case-sensitive bare suffix lookup, ordered rows, roles, fields, effects,
rights, exact grants and synthetic examples, including held Gmail send_draft.

## Acceptance still open

The coordinator owns execution on the implementation commit. No compilation,
tests or formal work took place in design.

1. Review the two-file diff and raw bytes against the spans. Each body starts
   with `# noko WORD\n`, has Commands, Examples and Notes level-two headings
   once each in order and ends with exactly one LF. Require LF or 0x20-0x7E
   only, at most 400 bytes per line and 8192 per body including LF. Retain
   machine and model exclusions. No trimming, encoding fallback or truncation.
2. Keep package isolation, vet and safety gates, unfiltered guides with all
   nine named cases including productivity and body form, fatal bad memory,
   all five selected main help cases and flowgraph. Keep configured modes.
   Require dispatch parity and every eligible operator syntax alternative
   (at least 80 comparisons), including standalone `google-service`.
   The independent count/tag change must land before claiming the aggregate
   gate passes. Preserve the entire `verify:help-guides` task and prerequisites.
3. Retain all three phases of `tests/help_guides/check.py`. Source must
   agree with dispatch and the complete word inventory, including ai run,
   quota, decide and connector list, create, install, inspect, activate,
   resolve, invoke, revoke, remove, upgrade. Keep whole-word boundaries,
   workflow actions, private child exclusion and GC warnings.
   Use a freshly built candidate with embedded bytes. Compare both guide
   routes, root aliases and unchanged root bytes, exit 0 and empty stderr.
   Preserve all discovered help forms (floor 20), workflow golden and action
   ownership, model help, usage refusals, closed stdout and empty private
   HOME and working directory. Keep the minimal child environment. Compare
   the two changed guides under C and an available UTF-8 locale as a separate
   offline byte check without changing harness environments.
4. Retain quota discovery and native completion comparisons, Google Service
   offline checks, and `tests/{serviceworkflow,socialnative}/discovery.py`
   plus `tests/productivitynative/consumer/discovery.py` with their C locale,
   independent inventories and baselines. Preserve 181 root IDs and 36
   service extension IDs, disjoint inventories, exact list/detail concatenation,
   legacy help, social guide/skill parity and all denial probes for aliases,
   wrong families, case, qualified names, duplicate selectors and extra
   operands. The general help scanner alone cannot establish suffix coverage.
   Use private fixtures without live providers, credentials or network.
5. Require four clean named tests in controls. For `skill_anywhere` require
   help_words_route to pass and skill_is_exact to fail. For `publish_short`
   require render_writes_front_matter to pass and render_refuses_one_byte_short
   to fail. Each mutant invocation must run one case with the expected status
   and named failure where applicable. Keep source seeds for renamed and
   leaked private child, zzcommand, obsolete GC promise and root summary,
   and lost session lineage, notion publishPage, gdocs untrash, apple
   set-flagged, calendar free-busy and workflow convert.
6. Record revision, inputs, modes, actual names and counts, final exit status
   and complete log path per check. Missing evidence, missing baselines,
   stale binaries and count mismatches leave acceptance open. Reserve the
   complete project suite for final integration. This text correction adds
   no state machine or exact algorithm, hence no new Quint or Lean obligation.
   Existing proof, replay and release gates remain in force.
