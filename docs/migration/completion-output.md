# Report incomplete help and send output

P2 `script-output-loss`. Design for review against `cfa2a0dd6d2d0b54a2a0c642b1d2db19237c3f16`.
Source inspection only. Implementation, independent acceptance and all execution remain open.

## Contract and evidence

A successful command must have delivered every required stdout byte to the
descriptor. This means successful writes, with no claim about consumption by
a reader. For JSONL, a failed write can leave an arbitrary prefix, even part
of a line. Stop publishing to that stream at the first failure. Finish the
already authorized work under its original rules. A delivery failure changes
the command result to failure, never the stored outcome or permission to act.

The comparison point is `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.

* Rust `src/commands/sandbox/run.rs:46–71,140–150` selected HelpOnly before
  execution and printed USAGE. Its child forwarding at 252–258 is separate.
  `src/commands/tui.rs:25–35` described a different host interface.
  `bins/noko-app/src/main.rs` called the desktop runner. Neither supplies
  the native inspection or app usage bytes. Preserve the current literals,
  [desktop entry](desktop-runtime-interface.md), [inspection](console-inspection.md)
  and the zero-dispatch rule in `ODIN-PACKAGES.md`.
* Rust `src/commands/send.rs:227–272,340–373,446–465,507–546` printed
  routing after receiving an ID, state changes, output and completion,
  or a separate detached receipt or error. Its JSONL `println!` calls
  offer no recovery contract for a broken pipe. In particular completion
  printing preceded an owned host join. Keep the native accounting order
  and [delegate contract](noko-delegate-agents.md) §§9–10, including native
  progress fields, truncation, failure and interruption semantics.
* Native `odin/cmd/noko/main.odin:285–291,467–472,517,775–778` distinguishes
  root help, guides, the two TUI routes, delegate send and sandbox run.
  `tui_desk_claims` does not take --help. The four branches below print
  with `fmt.println` then return 0, unlike `help_main.odin:15–19`.
* In `odin/cmd/noko/delegate_darwin.odin:166–198,514–536,567–612,644–671`,
  both announce and print_progress discard the stdout result. A later
  checked result, hosted interruption receipt or successful proposal print
  can mask that failure. The interruption error write is unchecked too.
  D5 in `tests/delegate_agents/check.py` checks intact bytes and D7 checks
  truncation. Neither demonstrates a transient failed first write.

## Help owner and files

Change only the successful help arms in these Darwin entry files. Pass the
specified constant plus exactly one LF. Return 0 on full transfer with empty
stderr. On failure return 1, with one best-effort static diagnostic on fd 2,
`noko: error: writing the result failed\n` (use `noko-app:` for the app).

| Invocation | File under odin | Branch and literal |
| --- | --- | --- |
| `noko-app --help` | `cmd/noko-app/main_darwin.odin` | run, USAGE |
| `noko tui --help` | `tui/status_darwin.odin` | process_main, HELP |
| `noko tui --inspect --help` | `cmd/noko/tui_inspect_darwin.odin` | inspect_main after inspect_parse, tui.INSPECT_HELP |
| `noko sandbox run --help` | `sandbox/cli/run_darwin.odin` | process_main after parse, USAGE, including -h and all existing help selections |

Use one small Darwin leaf `odin/helpout/write_darwin.odin` for these four
callers. Own only synchronous process help delivery. Import core POSIX,
keep the transfer loop private and avoid pulling PDF, workflow, GUI or
terminal dependencies into other hosts. Borrow literals and descriptors,
allocate nothing and never close inherited fds. In these exit-only arms
protect both writes against SIGPIPE before writing, checking installation
of SIG_IGN. Fail closed without writing if protection fails. Leave normal
startup and its signal dispositions untouched. Advance by each positive
count within the remaining range, retry EINTR on the untouched suffix,
fail on zero, impossible count, EAGAIN or other error. Never restart the
line. A failed diagnostic cannot turn failure into success.

No new spelling, parser or dispatch changes. Keep usage errors at 2,
sandbox cleanup and separator semantics, non-Darwin stubs and child
forwarding unchanged. No HOME setup, activation, logging, store, quota fd,
stdin read, tty setup, screen, sandbox planning, execution or fallback on
either help outcome.

## Send owner and files

Keep orchestration in `odin/cmd/noko/delegate_darwin.odin`. Move its small
output helpers to sibling `delegate_output_darwin.odin` with package-private
visibility as needed. Keep unrelated callers' defaults unchanged. No new
public sink, flags, environment switches, worker state or service protocol.

1. At the launch boundary give each JSONL invocation one stack-owned
   output record containing a synchronous write-all proc, borrowed context
   and initially clear loss flag. Production binds the existing
   `pdfcli.write_all`. Allow a private test binding through the same launch
   path. Pass by pointer only on the command thread. Keep
   `delegate_send_main`'s early SIGPIPE protection for stdout **and** stderr.
   Since `flowrun.native_ignore_sigpipe` discards installation status,
   check protection locally before JSONL admission (including proposal
   preview via launch). On setup failure return 1 before commit or launch
   without risking a signal on diagnostic output. Do not change shared
   signal code or install a handler per frame.
2. Route JSONL routing, every observed progress including terminal progress,
   interrupted error, detached and interrupt receipts and final stdout
   through that record. Keep the existing bounded transfer in
   `pdfcli/stall_darwin.odin`, including short writes, EINTR, EAGAIN,
   stall deadline and flag restoration. A recovered short write is fine.
   A false result can mean bytes already escaped. Latch loss, skip all
   later stdout writes even if writable again, never retry a frame,
   append a repair newline, invent an error frame or print a final success
   after a gap. The output and terminal lines currently share one buffer.
   Treat a failure anywhere in it identically. Keep existing stderr
   reporting independent, including truncation and the underlying failure.
3. Keep the renderers and healthy wire bytes in `odin/delegate/render.odin`.
   Guard JSONL staging against short builder growth before handing bytes
   to the sink. Reserve checked capacity for literal framing, decimal widths
   and bounded quoted fields (see `specialistcli.quoted_len`), checking
   arithmetic before growth. For the failed-state branch use the already
   reserved empty stderr builder for the ended message in the JSONL case
   and quote it before adding its LF, avoiding the unchecked inner builder.
   Limit any renderer edit to that branch. Reject failed staging as loss,
   never infer completeness from a trailing LF. Keep the 1,048,576-byte
   answer cut and existing escaping. Borrow rendered bytes only through
   the synchronous call. No builder, row, temporary ID slice or callback
   data survives a polling reset. Keep the launch ID in its existing
   caller-owned buffer through reporting.
4. Compute the ordinary return code first. At the single launch return
   boundary after direct or hosted processing, if loss occurred attempt
   once on stderr `noko: send: incomplete JSONL output for drone ID\n`
   using the original ID. Keep any nonzero code, otherwise return 1.
   Do this explicitly before return, never by mutating a deferred result.
   Keep the existing final write error when applicable. No payload, paths,
   secrets, assertion of failure of the turn or recommendation to resend.
   A broken stderr cannot erase the failure. No change to text progress,
   ordinary JSON, drone status/follow, serve, or other help paths.

### Effects while output fails

* Direct admission commits Starting under the run lock **before** routing.
  Even loss there or during first progress must still reach the existing
  signal arm, start guard and single start decision. Preserve arm failure
  settlement, launch refusal, cancellations and deadlines. During live
  progress always continue `tick_slot` (lines 262–300), counter persistence,
  stop checks, join/destroy, result mapping, answer and usage settlement,
  release and final reread. Keep three settle tries, stale handling and
  lost-owner recovery. Do not short-circuit any of these on the loss flag.
  Keep answer lookup and terminal diagnostics even when stdout is muted.
* Hosted admission commits Queued. Preserve host ownership, observation,
  host-stopped withdrawal and interrupt-to-receipt behavior. A lost receipt
  cannot withdraw, cancel or requeue the row. Detach still returns after
  its one receipt attempt. A hosted waiter still follows until the ordinary
  return condition. Neither client takes over execution.
* `turn_proposal_darwin.odin:139–152,170–179` accepts a local preview tail
  through the same parser. Preserve admission evidence and the guarded
  `turn_with_live` decision even on loss. Suppress `turn_print` after a gap.
  On an intact stream retain its existing preview bytes and count a failed
  preview print as delivery failure. No edits to proposal authorization,
  confirmation, dismissal or continuation. No output failure creates
  authority to repeat an effect.

## Independent acceptance files

The test owner adds the following files separately. Use private checkout
run directories per AGENTS.md with isolated HOME, XDG, cwd, profile and
temporary paths. Use only synthetic offline fixtures and controlled pipes.
Bound, join and reap every fixture. No live account, device, provider,
delivery, signing, transaction, visible window or real user data.

* `tests/completion_output/help.py` drives both actual binaries. Pin literal
  expected bytes independently of production constants. For every row use
  a writable pipe, a file opened read-only as fd 1 (keep it open), and a
  pipe with no reader and default unblocked SIGPIPE. Require exact output
  and exit 0 or the specified stderr and normal exit 1, never signal death.
  Break fd 2 too. Verify empty private trees, untouched input and no child,
  activation, terminal escapes or startup markers. Include sandbox -h,
  --backend auto --help, --help --bogus, invalid options before help,
  malformed inspect tails and invalid app args. Keep separator cases in
  `sandbox/cli/cli_test.odin` without launching a command.
* `odin/helpout/write_darwin_test.odin` scripts the private transfer
  primitive for split success, EINTR between writes, zero, overcount,
  prefix then EPIPE, failed protection and failed diagnostics. Assert exact
  suffixes and call counts.
* `odin/cmd/noko/delegate_output_darwin_test.odin` injects a recording sink
  into real launch processing. Fail once before routing bytes, after a
  routing prefix, at first, live and terminal progress, inside output,
  between output and completed, on error, truncation, interruption,
  receipt and preview. Make subsequent writes succeed and assert none
  reach stdout. Assert exact observed prefix, one incomplete diagnostic
  when possible and nonzero result even for Completed. Exercise refused
  staging allocations, stderr failure and a fresh healthy invocation.
  Use fixture events to hold a worker live through the failing progress
  call. Release it independently of any later output. Include failure
  plus signal, refusal, settle failure and already nonzero outcomes.
* `tests/completion_output/send.py` independently exercises real fd loss
  with the offline fixture pattern of `tests/delegate_agents/check.py`.
  Compare direct, hosted wait, hosted interrupt and detach against healthy
  controls. Close the reader after routing while the fixture is held,
  then release it. Also start with read-only stdout and both pipes broken.
  Check exact healthy frame order, IDs, escaping and types, unchanged
  text/JSON and no completed after truncation. Reopen private storage and
  compare ID, one admission, actual launch count, counters, terminal state,
  answer bytes, totals, usage and released locks against controls. For
  detached or interrupted waits let the host settle independently first.
  Check guarded preview evidence once and no unintended decision. Require
  no replay after reopen. A nonzero status alone proves none of this.

Reject controls that discard routing or progress failure, reset loss on
later success, publish after a partial line, return before join, cancel on
EPIPE, repeat admission or skip settlement. Preserve all existing negative
controls, input limits, proofs, replays and acceptance expectations.

## Integration and rollback

Only the named production and independent test files belong to this slice.
Shared dispatch `odin/cmd/noko/main.odin`, `ODIN-PACKAGES.md`, README,
task manifests, aggregate gates and migration ledgers stay with integration.
No routing change is needed. Leave scheduling and validation tools, vendor,
gitlinks, shared writers, stores and formal inputs untouched.

This is synchronous delivery and exit propagation under existing contracts.
No new formal obligation. A changed lifecycle, recovery or concurrent writer
requires a separately reviewed amendment, Quint simulation then verification
before implementation. A changed exact algorithm requires its Lean theorem
before Odin. Stop for review if either boundary moves.

Coordinator owns package and importer checks, vet, fatal bad-memory tests,
safety, applicable sanitizer and allocation checks, dependency isolation,
the new cases and all existing app entry, TUI inspection/list/topics,
terminal, sandbox, delegate, proposal and mutation gates. Reserve the full
suite for final integration. Record exact tested revision, inputs, observed
effects, final exit and intact complete log path for each check. Missing or
partial evidence leaves the gate open.

Roll back the scoped host and staging edits together and remove the new leaf
only after its callers are reverted. Retain regression evidence and reopen
P2. No schema migration or reversal of committed turns. Inspect the existing
drone by ID before any operator decision. Never resend as rollback.
