# CLI reply fixture split (scope I)

This is the independent design required by [CLI test selection](cli-test-selection.md).
Source baseline `16666d314d454f2c1745037aa6d6eae65e670318`. The invariant
is that the sender's transport depends only on Darwin and the existing cuts
define. Only the reader fixture depends additionally on test mode. A tag
alone would break the ordinary cuts-enabled CLI.

## Two files in odin/cmd/noko, package main

1. In `events_reply_fixture_darwin.odin` prepend exactly `#+test\n` before
   `#+build darwin`, following the deliverylocal precedent. Retain the
   filename, package, imports and private `ees_reply_fixture_imports :: proc()`
   verbatim. The helper already accounts for every file-local import with
   cuts off. Keep the existing `when EES_REPLY_TEST_CUTS` around everything
   from `Reply_Test_Reader` through the test. Remove only the preceding
   three declarations inside that block.
2. In `events_reply_worker_darwin.odin` keep `#+build darwin` alone.
   Immediately after the private default-false config place a separate
   top-level `when EES_REPLY_TEST_CUTS` containing that contiguous block
   byte-for-byte, in order, with unchanged visibility and bodies.

```odin
Ees_Reply_Test_Transport :: struct {
    roots: cert_store.Store,
    grants: [1]transport.Test_Grant,
    setup: transport.Test_Setup,
}
ees_reply_test_transport_open :: proc(f: ^Ees_Reply_Test_Transport) -> bool
ees_reply_test_transport_close :: proc(f: ^Ees_Reply_Test_Transport)
```

Add exactly `import "core:crypto/cert_store"`, `import "core:os"` and
`import "core:strconv"` to the worker. Reuse its `transport` alias. For
cuts-off vet use only discarded references in the compile-time `else` of
the existing `when` inside `ees_reply_test_cut :: proc(point: string)`:

```odin
_ = cert_store.init
_ = os.exit
_ = strconv.parse_u64_maybe_prefixed
```

These are procedure values, with no calls, environment reads or setup.
Require pinned-compiler vet evidence for all three references. Preserve the
cuts-on body and every cut site. No new helper, testing import in the worker,
duplicate definition, new file, package, export, flag or runtime branch.
The fixture keeps the following declarations unchanged.

```odin
Reply_Test_Reader :: struct {
    transport: Ees_Reply_Test_Transport,
    client: chat.Client,
}
reply_test_reader_open :: proc(_: rawptr, _: ^Ees_Sources, reader: ^Ees_Reader, _: mem.Allocator) -> (rawptr, bool)
reply_test_reader_close :: proc(user: rawptr) -> bool
reply_test_reader_exchange :: proc(_: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation
@(test)
events_reply_process_fixture :: proc(t: ^testing.T)
```

| Darwin mode | Worker and sender | Fixture file | Additional test |
|---|---|---|---|
| Ordinary, cuts off | nil setup | absent | none |
| Ordinary, cuts on | all three declarations, real fixture setup | absent | none |
| Test, cuts off | nil setup | imports and helper only | none |
| Test, cuts on | same three declarations and setup | helper, reader, callbacks and test | main.events_reply_process_fixture |

Both files remain excluded elsewhere. Never infer selection from a suffix,
a staged copy or linked symbol elimination.

## Lifetime and failure contract

Keep `ees_reply_send_once :: proc(user: rawptr, ticket: rh.Inbound_Ticket) -> rh.Inbound_Completion`
and `ees_reply_exchange :: proc(job: ^Ees_Reply_Run, ticket: rh.Inbound_Ticket, token: string, setup: ^transport.Test_Setup) -> rh.Inbound_Completion`
unchanged. Preserve binding, positive generation, admission and exactly
one matching credential name. Failed setup returns the existing unknown
completion with ticket identity intact. Never retry with nil.

Parse `NOKO_REPLY_TEST_PORT` as u64 and require 1–65535 before narrowing.
Read `NOKO_REPLY_TEST_CA` with context.allocator, defer deletion of the
successful PEM buffer and destroy initialized roots on append failure.
Keep the single grant for api.fixture.test at 127.0.0.1, the checked port,
false flag and zero-result resolver. Setup borrows the inline grant slice
and roots pointer. Never copy or move the initialized owner. The sender's
stack storage survives exchange, including cancellation and guard join.
Close the client before the deferred store destroy on normal unwinding.

The reader allocates its own stable state with `new`, returns nil/false on
allocation failure, frees on transport failure and closes a successful
transport before freeing on wrong secret count or failed chat open.
Only publish on success. Exchange substitutes the client in a request copy.
Close client, destroy roots once, then free state with the original allocator.
Keep the existing raw pointer lifetime, stop checks and all bounds.
Intentional process cuts use `posix._exit(86)` without normal cleanup.

## Tracked consumers and staging

Inspection of `git show HEAD:tests/event_reply_worker/check.py` resolves the
earlier sparse-checkout uncertainty. It takes CLI, runner and a fresh work
path, creates private state and invokes the runner as `[self.fixture]`.
It neither stages Odin nor builds or filters that binary. No tracked build
invocation supplying the cuts define was found alongside it. Supply and
record the exact selection independently. An empty mode returns immediately.

* `tests/productivitynative/consumer/stage.py` copies the entire Odin tree,
  patches transport and main and adds its own fixture. Both reply sources
  travel unchanged. Even `tests/command_steps/mutations.py`'s tree copy
  and `tests/graphql_dispatch/check.py`'s suffix exclusion retain both
  nonsuffix paths. Preserve tags, mutation anchors and relative imports.
  A staged ordinary worker must be self-contained for the three declarations
  even if the fixture is omitted. A cuts-on test needs both current files.
* `tests/native_completion/services/export.py` filters suffixes and build
  constraints in `platform_file`, so its Darwin snapshot can include both
  files and follow fixture imports despite the tag. Verify staged bytes
  against the candidate and review changed snapshot digests independently.
  Preserve source, toolchain and driver pins and before/after checks.
* `tests/browser_account/launch.json` lists both paths in both amd64 and
  arm64 ordinary CLI graphs and records both import lists in `odinEdges`.
  Expect removal of I only for this slice, retention of the worker with
  three added imports, and unchanged fixture imports wherever selected.
  Reconcile reachable edges per graph including tests. Combined A–I expects
  38 CLI removals among the 48. The old production pin conflicts with
  this change. Leave browser acceptance open for separate graph and
  `MANIFEST_SHA256` review under `browser-launch-gate.md`. No manifest,
  gate, staging, scheduling or validation edits here.

## Coordinator acceptance, still open

Compare parent and candidate with identical pinned toolchain, target,
prepared libraries, attributes, collections and suite flags. Check the
two-file delta and exact moved bytes independently, then evaluate A and I
together on one combined candidate per the parent plan. Never splice logs.

1. For both default cuts and `-define:EES_REPLY_TEST_CUTS=true` use
   `odin check odin/cmd/noko -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access`
   without optimization flags. Require ordinary linked builds and
   `-build-mode:test` builds with the same vet checks, dependency JSON
   and existing mode helpers (normally `-o:none`). Compare the four rows,
   including worker presence and source-level branch identity. Keep
   `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, one test thread and state logging.
   Compare ordered full qualified rosters and exact terminal successes
   under each original selection. Reject missing, duplicate, extra or
   failed names. Keep unrelated defines separate.
2. For the harness use the ordinary default CLI and a cuts-on test runner
   restricted to `-define:ODIN_TEST_NAMES=main.events_reply_process_fixture`
   since it receives no arguments. Confirm the singleton selection. Run
   `python3 -B tests/event_reply_worker/check.py CLI RUNNER NEW_WORK`
   with assertions enabled, private HOME and temp directories, synthetic
   tokens and private loopback TLS only. Preserve stdin generation 7,
   source grants, remote sources, chat replies, limit one and preview-only
   dry run. Command results are 0 for serve/preview and 1 for refused/
   preview-refused. The asserting runner exits 0 for all four normal
   modes. Retain ready/stopped and refusal diagnostics, token exclusion,
   preview health and termination, timeouts and child reaping.
3. Require Telegram, custom-root Discord and Slack delivery with exact
   POST targets and bodies, rejection and truncated-response uncertainty.
   Keep malformed/EOF preview, absent or unrelated live credentials,
   every altered and duplicate grant, no side effects or connections on
   denial, forged emit and observation-only mixed rules. Keep real
   registration, catalog, list and replies with no seeded rows.
   For each Telegram cut require exit 86, ready without stopped, armed
   checkpoint at batch 1 with candidate 2, and the original claim,
   receipt, session, attempt and proof assertions before restart.

   | Cut | Before restart | Final outcome | Total POSTs |
   |---|---|---|---:|
   | witnessed | no claim or receipt | delivered | 1 on resume |
   | admitted | reserved, no receipt, refused retry unchanged | no_effect | 0 |
   | projected | reserved, receipt | no_effect | 0 |
   | activated | active, pending | no_effect | 0 |
   | fenced | issued, uncertain | uncertain | 0 |
   | response | issued, uncertain | uncertain | 1 before cut |

   Require no resumed requests after a claim, stable session identity,
   one final receipt, disarmed batch 2, exact timestamps and public
   mappings, persisted step order and accepted output. A runner smoke
   success alone cannot establish recovery.
4. Retain every test, importer, negative control, replay and mutant in
   the parent plan, including Inbox input seals, clean and restored
   controls and failures at intended observations after successful mutant
   builds. Preserve offline dispatch, strict CLI dependencies requiring
   voice and forbidding tests under odin, global tag controls, runhost
   and Raven boundaries, browser launch, package, safety and final full
   integration gates. Record revisions, flags, selections, final exits
   and complete private log and report paths. Missing or partial evidence
   stays open. This declaration move changes no transition or exact
   algorithm and adds no formal obligation. Existing obligations remain.

Design only. No implementation, compilation, test or formal execution.
