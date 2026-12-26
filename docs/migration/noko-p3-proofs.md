# noko-p3-proofs: repair proofs, models and their checks (phase 3)

Base commit `56b927c`. Slice `noko-p3-proofs`, a maintenance slice.

A tested prototype of every change below is
`docs/migration/patches/noko-p3-proofs.patch` (`$NOTES` is the notes directory of the
slice). It was made in a scratch clone of the base. The failure list with
verdicts and commits is `$NOTES/failures.md`. This document is the reference:
where the patch and this text differ, follow this text and report it.

## 1. Verified current gap

Ten Lean proofs do not compile and twelve Quint models do not typecheck at the
base. They were committed as "type checked and reviewed, not built". Every task
that uses one stops there, so the steps after it never ran. Repairing them
exposed further faults, some in production code.

### 1.1 Product defects

| Id | Where | Fault | Commit |
| --- | --- | --- | --- |
| P1 | `odin/nodecatalog/local/load_darwin.odin:43-46` | `context.allocator = front.wrap(...)` stands inside `if front.wrap != nil {}`. Odin restores the context at the end of a block, so the wrapped allocator is never used. Fault injection never reached the loader | `d813f61` |
| P2 | `odin/pluginexec/local/config_darwin.odin:105` | The same fault with `env.fault.config_memory`. The rule "a lost allocation is a problem, never a default" was untested | `1e3ea6c` |
| P3 | `odin/eventstore/store_darwin.odin:261-280` | A process lost inside its transaction leaves `events.db-journal` with an unsynced, zero header. SQLite does not treat it as hot and keeps the file. A writer whose own operation is refused changes nothing, so the file stays, and `replay` and `reconcile` go on returning `unsafe_store`. `noko-event-delivery.md:82` promises that the next authorized `deliver` or `ack` recovers the store | `008c919` |
| P4 | `odin/sandbox/cli/run_darwin.odin:96-100` | The comment states a macOS behaviour that does not exist, and the mutant `chld_ignored` could not be observed. The shipped behaviour (default SIGCHLD) is right and stays | `3d01fad` |
| P5 | `odin/connectors/host/cli.odin:329-336` | An unknown operation or release is refused before any IO, but `reason_exit` gives 1. The rule above the procedure and the CLI oracle both say 2 for a refusal before IO | `a89b738` |

P1 and P2 make the existing tests `only 0 faults` (three in
`odin/nodecatalog/local`) and `lost_configuration_runs_nothing`
(`odin/pluginexec/local`) fail. P3 makes the native case `reconcile-write` of
`verify:event-reconcile` fail with 10 failures. P5 is two failures of the
connector CLI oracle.

### 1.2 Lean proofs that do not compile

No theorem is false. Every statement stays; `charge_over` becomes stronger.

| File | Cause | Commit |
| --- | --- | --- |
| `odin/appshell/decide/proofs/Rows.lean` | `omega` rejects division by a variable | `b0366a8` |
| `odin/connectors/gmailwrite/proofs/Upload.lean` | deprecated `if_pos`, `if_neg` under `warningAsError` | `1f0a22b` |
| `odin/connectors/googledocs/proofs/Upload.lean` | the same, and `by cases h, fun` parses the comma as a further target | `7edc6fe` |
| `odin/connectors/notion/proofs/Publish.lean` | `simp only` unfolds the list lengths too far; deprecated names | `c4f0c8a` |
| `odin/eventsserve/proofs/EventsAgents.lean` | `simp_all` leaves goals that `omega` cannot read | `7743820` |
| `odin/flowrun/proofs/DynamicWave.lean` | `simp only` on a structure literal leaves projections | `5bb4574` |
| `odin/instancepatch/proofs/Resolve.lean` | `unfold` of a recursive definition; deprecated names | `5d43632` |
| `odin/pdfwrite/proofs/Write.lean` | deprecated names, an unused hypothesis, and the word `admit` in a comment, which the task greps for | `5bad8a8`, `abe802c`, `89d7665` |
| `odin/stepgrant/proofs/StepGrant.lean` | `rw` with a projection of a conjunction that is not reduced | `7b2e026` |
| `odin/workflowconvert/proofs/Report.lean` | deprecated names | `89d7665` |

### 1.3 Quint models that do not typecheck

| File | Cause | Commit |
| --- | --- | --- |
| `odin/appscreens/fence/ask.qnt` | action `select` redefines a built-in | `24d38c2` |
| `odin/appshell/decide/confirm.qnt` | field `run` is a keyword; `bad' = a or b` lacks parentheses | `b0366a8` |
| `odin/gitstep/git_step.qnt` | `next` redefined; action `resume_run` is matched as a test; a step after `.fail()` | `7b2e026` |
| `odin/runstate/dynamic_wave.qnt` | parameter `item` redefines a name | `5bb4574` |
| `odin/sandbox/machine.qnt` | two updates `x' = a or b` lack parentheses | `3d01fad` |
| `odin/specialist/matrix.qnt` | `to` and `next` redefined | `ea669d4` |
| `odin/voice/model.qnt` | `next` redefined | `180829e` |
| `odin/webdevice/session.qnt` | variable `enabled` redefines a built-in | `49c1912` |
| `odin/webeditor/drafts.qnt` | `next` redefined | `c9ac7cc` |
| `odin/workflowcall/calls.qnt` | field `action` is a keyword | `2ea4866`, `7b2e026` |
| `odin/workflowconvert/publish.qnt` | two updates lack parentheses | `89d7665` |
| `tests/http_models/Gate.qnt` | `next` redefined | `c74a1cd` |

`x' = a or b` parses as `(x' = a) or b`. The parentheses are the meaning, not
style.

### 1.4 Checks that are wrong

| Id | Where | Fault | Commit |
| --- | --- | --- | --- |
| C1 | `odin/connectors/host/model.qnt:191`, `tests/connectorhost/check.py:221` | `Set(true, true, false)` is a set, so the intended weights do not exist. 60,000 samples of `step` neither confirm nor dispatch, so `neverConfirmed` and `neverDispatched` find no counterexample | `a89b738` |
| C2 | `odin/connectors/host/replay/main.odin:273,287,306,322` | `fmt.aprint` of an enum is never freed. The replay driver fails on leaks. It was never reached, because C1 stopped the task first. Product code does not leak | `a89b738` |
| C3 | `tests/event_reconcile/proofs/check.py:144` | ITF integers `{"#bigint": "1"}` are compared with Python integers | `a89b738` |
| C4 | `tests/event_reconcile/probe/check.py:55` | The import path is relative to a folder that does not exist, so every negative probe failed on the import and passed by accident. `fill_keep` was missing from the private names | `a89b738` |
| C5 | `tests/google_docs/check.py:21-22` | `sys.path.insert(0, ...)` lets `import mutants` find the module of `tests/connector_base` | `f7bbc98` |
| C6 | `odin/pdfwrite/tests/check.py:399` | Expects `noko pdf validate` to accept a page with a font. Fonts are outside the strict subset (`noko-pdf-inspection.md:297`) | `f577068` |
| C7 | `mise.toml`, `verify:single-node-execution` | Expects 8 tests in `odin/noderun`; the ninth, `sleep_and_data_operations_become_a_two_step_plan`, came with data steps | `9b6f091`, `7b2e026` |
| C8 | `tests/sandbox_run/check.py:106` | Mutant `folder_kept` leaves a directory of mode 000. Raven cannot remove the run directory, and the task fails after all cases passed | `3d01fad` |
| C9 | `odin/connectors/gmailwrite/receipt_darwin_test.odin:312` | The context fault of P1 in a test | `7f7133b` |
| C10 | `odin/providertransport/launch_darwin_test.odin:1245,1433` | The same | `afb2c09` |
| C11 | `tests/connectorhost/cli_oracle.py` | Never ran before C1 and C2 were repaired: 23 failures, 2 of them from P5. See section 6.6 | `a89b738` |
| C12 | `tests/device_approve/check.py:35` | The model control replaces `(a or b)` by a condition without parentheses. The mutated model does not parse, so it is no control | `49c1912` |
| C13 | `odin/providertransport/launch_darwin_test.odin:2016` | `testing.log` does not exist in the pinned compiler. The line is compiled only when the gate replays the witnesses | `607ff73` |
| C14 | `tests/connectorhost/check.py:273` | The seeded defects `drop_owner`, `drop_generation` and `equal_expiry` cannot be seen through the command, because `prepare` (`ops_darwin.odin:183-203`) checks the same facts before admission. They "passed" only because the oracle always failed, and the expected reason in the loop was never used | `a89b738` |

C7 is the only count changed here. Other counts belong to `noko-p3-harness`.

## 2. User journey

1. A person runs `noko events reconcile`. The machine loses power inside the
   transaction. The next `noko events deliver` is refused with `uncertain`,
   which is right, and it retires the leftover journal.
2. The person runs `noko events reconcile` again. It is granted. At the base it
   answers `unsafe_store` until some other command happens to write.
3. A person lists the node catalog or runs a plugin while memory is short. The
   command reports the problem. It never shows a partial catalog or runs with
   default settings.

4. A person names a connector operation that does not exist. The message is the
   same as before, and the exit status is 2, as for other refused arguments.

No other command, flag, output or stored format changes.

## 3. Invariants

* I1. After `deliver` or `ack` accepted the token of an event, no
  `events.db-journal` from an earlier process exists, also when the operation
  itself is refused. A caller with a wrong token writes nothing: not even the
  journal changes, as `tests/event_delivery/check.py:413` requires.
* I2. Retiring a journal leaves `events.db` byte for byte unchanged, unless the
  journal was hot, in which case SQLite rolls it back during the open.
* I3. A `.Read` open never repairs. It still answers `unsafe_store`.
* I4. A context value that must hold for a procedure is set in the outer scope
  of that procedure, never in an `if` block.
* I5. Every theorem and invariant that existed at the base exists afterwards
  with the same or a stronger statement.
* I6. A renamed model field keeps its meaning, and its replay compares it.

## 4. Package boundaries and API

No public API changes and no new import in production code. New private names:

```odin
// odin/eventstore/store_darwin.odin
@(private)
retire_journal :: proc(h: ^Handle) -> Error
```

`odin/connectors/host/replay` gains `import "core:reflect"`.

## 5. Ownership and failure paths

* `retire_journal` borrows `h`. It allocates nothing and starts no thread. The
  caller already closes the handle on every return.
* It runs under the exclusive writer lock, after `check_authority` accepted the
  caller, and does nothing when there is no journal.
* A failed `leaf_exists` gives `.Storage`. A failed `BEGIN IMMEDIATE` or
  `CREATE TABLE` gives its own error, after `ROLLBACK`. The operation then
  fails with that error and the journal stays for the next writer.
* The table name is never committed. A schema change is used because it writes a
  page whatever the stored values are. `UPDATE meta SET next_row=next_row+1`
  would fail for a counter at its limit.
* P1: the arena owns the memory, `front` is borrowed. P2: `env.fault` is
  borrowed and nil in the shipped command.
* `reflect.enum_string` returns static text, so `Snapshot.reason` owns nothing.

## 6. Exact changes

### 6.1 Production Odin

`odin/eventstore/store_darwin.odin`, after the procedure that opens the store:

```odin
// SQLite rolls a synced journal back while a writer opens the store. It does not
// treat a journal that was never synced as hot and keeps the file, so every reader
// would go on refusing the store. One schema change that is rolled back makes
// SQLite delete the file. The database keeps its content. Only a writer whose
// caller holds the event's authority may call this: a refused caller writes nothing.
@(private)
retire_journal :: proc(h: ^Handle) -> Error {
	left, listed := leaf_exists(h.root_fd, "events.db-journal")
	if !listed {
		return .Storage
	}
	if !left {
		return .None
	}
	if e := begin(h); e != .None {
		return e
	}
	changed := sql_execute(h.db, "CREATE TABLE retired_journal(x INTEGER)")
	rollback(h)
	return changed
}
```

Directly after `authorized, why := check_authority(...)` in the four writers
`deliver` and `ack` (`store_darwin.odin`) and `deliver_bound` and `ack_bound`
(`bound_darwin.odin`):

```odin
	if authorized {
		if e := retire_journal(&h); e != .None {
			return {}, e
		}
	}
```

Not in `reconcile` or `reconcile_bound`: their read-only open refuses a journal
first, and `bound_a_hot_journal_is_never_repaired_by_a_reader` requires that.

`odin/nodecatalog/local/load_darwin.odin`:

```odin
	memory := virtual.arena_allocator(&arena)
	if front.wrap != nil {
		memory = front.wrap(front.ctx, memory)
	}
	// Set in this scope: a context set inside an if block ends with that block.
	context.allocator = memory
	context.temp_allocator = context.allocator
```

`odin/pluginexec/local/config_darwin.odin`, first statement of `load_config`:

```odin
	// Set in this scope: a context set inside an if block ends with that block.
	context.allocator = env.fault.config_memory if env.fault != nil && env.fault.config_memory.procedure != nil else context.allocator
```

`odin/sandbox/cli/run_darwin.odin`, in `handle_signals`:

```odin
	// An ignored SIGCHLD can discard the status that run waits for. macOS keeps
	// the status when the ignore was inherited through exec, POSIX does not
	// promise it, so the default is always set. The mutant keeps an
	// inherited ignore in force.
	reap := posix.SIG_DFL
	when sandbox.MUTANT == "chld_ignored" {
		inherited: posix.sigaction_t
		if posix.sigaction(.SIGCHLD, nil, &inherited) == .OK && rawptr(inherited.sa_handler) == posix.SIG_IGN {
			reap = posix.SIG_IGN
		}
	}
	posix.signal(.SIGCHLD, cast(proc "c" (posix.Signal))reap)
```

`odin/connectors/host/cli.odin`, `reason_exit`: `.Unsupported` moves from the
last case to `case .Invalid_Request, .Denied, .Unsupported: return 2`. The other
three places that return `Unsupported` cannot be reached from the command,
because the arguments were admitted against the same table before.

### 6.2 Lean

Take the ten hunks of the patch. The rules:

* `if_pos` becomes `ite_eq_left`, `if_neg` becomes `ite_eq_right`, only in the
  ten files. `fun h => by cases h, ...` becomes `fun h => (by cases h), ...`.
* `Rows.lean`, `few_rows`: before `omega`, generalize `o / row`, `view / row`
  and `(o + view + row - 1) / row`, each `at *`.
* `Publish.lean`: state `tailLen (p :: rest) = 1 + p + tailLen rest` and
  `joinedLen (p :: rest) = p + tailLen rest` by `rfl`, rewrite with them, then
  `simp only [guardGo]`.
* `EventsAgents.lean`, `launch_within_limit`: replace the two `simp_all`
  alternatives by the `simp only [...] at *`, `have low : Access.readOnly.rank = 2 := rfl`,
  `omega` alternative.
* `DynamicWave.lean`, `opened`: `obtain`, `dsimp only`, four goals by `omega`.
* `Resolve.lean`: `simp only [resolve]` for `unfold resolve`.
* `StepGrant.lean`: `have payload : p = q := split.1`, then `rw [h.1, payload, rest]`.
* `Write.lean`: `charge_over (cap used : Nat)` loses the hypothesis
  `used ≤ cap`. In the comment, "command admit work" becomes "command accept work".

### 6.3 Quint and the replays

| File | Rename or change |
| --- | --- |
| `ask.qnt` | `select` → `choose` |
| `confirm.qnt` | field `run` → `runId` in `Confirm` and `Event`; parentheses around the right side of `bad'` |
| `git_step.qnt` | `next` → `made`; `resume_run` → `resume`; `push_needs_permission_run` asserts `s.phase == "push_send" and s.sent == 0 and s.remote == 0 and safe` before its last step, which is `.then(send_ok.fail())` |
| `dynamic_wave.qnt` | parameter `item` → `k` (the record field stays `item`) |
| `machine.qnt` | parentheses around the right sides of `strayed'` and `recaused'` |
| `matrix.qnt` | `to` → `upTo`, `next` → `after` |
| `voice/model.qnt` | `next` → `after` |
| `session.qnt` | `enabled` → `active` |
| `drafts.qnt` | parameter `next` → `fresh` |
| `calls.qnt` | field `action` → `decided`, with its comment |
| `publish.qnt` | parentheses around the right sides of `foreignPublished'` and `foreignRemoved'` |
| `Gate.qnt` | `next` → `heir` |

Replays that read a renamed field:

* `odin/appshell/decide/replay/main.odin`: `want["runId"]`, `event["runId"]`,
  mismatch label `runId`. The Odin field `Confirm.run` stays.
* `odin/workflowcall/replay/main.odin`: `action` → `decided` in the struct, the
  exact field list, the decoder, `apply_step` and `compare`.
* `tests/app_shell/check.py:274,285,287`: `["run"]` → `["runId"]`.
* `tests/app_shell/checks_test.py:80,89,647`: the same key in `sent`,
  `confirmed` and the case "a boolean run". Other `"run"` keys in the file are
  not model records and stay.

### 6.4 Connector host (C1, C2)

In `model.qnt`, before the deliberately false values:

```quint
  // The choices of `step` that no guard refuses at the current generation. Most
  // samples of `step` never pass the ten guards of an invocation, so the search
  // for a confirmed or dispatched one follows this part of it.
  action admitted: bool = {
    nondet kind = Set("install", "activate", "invoke").oneOf()
    nondet now = Set(100, 150, 199).oneOf()
    act({ ...base, kind: kind, gen: st.cur.gen, now: now, done: now })
  }
```

Every transition of `admitted` is a transition of `step`, so a counterexample
under it is one of the model. `check.py` passes `--step admitted` for
`neverConfirmed` and `neverDispatched`, and `--step step` for the other two.
Samples, steps and seed stay. The 20 seeds of the real invariant keep `step`.

In the replay, `fmt.aprint(why)`, `fmt.aprint(out.reason)` and
`fmt.aprint(s.state, ...)` become `reflect.enum_string(...)`.

### 6.5 Other checks

* C3: add `plain()`, which decodes `{"#bigint"}` recursively, and return
  `plain(json.loads(...)["states"])` from `load_states`.
* C4: `os.path.relpath(package_dir, d)`; add `"fill_keep"` to `PRIVATE_STORE`;
  `must_name=f"'{name}' is not exported by '{alias}'"`.
* C5: `sys.path.append` for both folders.
* C6: `oracle.document(..., plain=False)`. With `plain=True` there is no font
  object, `/Resources` is `<< >>` and a page is `20 40 24 24 re f`.
  `pages_section` then expects:
  * `a`, `b` and their merge: exit 4, empty stdout, stderr exactly
    `noko: error: the PDF uses an unsupported feature (unsupported-content)\n`;
  * the plain pair and its merge: exactly
    `{"schema":"noko.pdf.validate/1","valid":true,"findings":[],"pageCount":N}`
    with N = 3, 2 and 5.
* C7: `names.py finished 8` becomes `finished 9` on the `noderun` line only.
* C8: at the end of `Case.close`, walk `self.app` top down and set mode `0o700`
  on every directory that is not a link. It runs after the verdict of the case.
* C9: `context.allocator = row.refuse > 0 ? mem.Allocator{flat_refusal, &scan} : context.allocator`.
* C10, both places: `context.allocator = REFUSING if refuse_thread == i + 1 else old`.

* C12: the replacement becomes `'(device == "approved")'`. With it Quint reports a
  violation of `safe`.
* C13: `log.info("slot witness replay completed")` with
  `@(require) import "core:log"`. The gate looks for that text in the output.
  `tests/provider_transport/gate/evidence_test.py:205` compares the source line,
  so it changes to `log.info("...")` as well.
* C14: seed defects that reach the command, and require the first failure to be
  the case that the defect breaks:

  | Defect | First failure starts with |
  | --- | --- |
  | `drop_target` | `changed bytes: exit 0 want 1` |
  | `allow_downgrade` | `reinstall below the floor: exit 0 want 1` |
  | `retain_grant` | `revoke noko.document.detect: exit 1 stderr b'noko: connector: revoke: corrupt` |

  The three replaced defects stay in the unit tests and in the replay controls,
  where each must fail on its own field. `prepare` stays as it is.

### 6.6 The connector CLI oracle (C11)

* Root help. `noko service discover` prints "compiles built-in connectors ..."
  since `2657991`. Require that exact line once, remove it, and require that the
  rest names neither `connector` nor `gmail`. No connector command enters root
  help.
* Restored target. The change time of the file is part of the approved target
  (`odin/connectors/host/input_darwin.odin:131`, `noko-connector-host.md:42`).
  Links and mode changes therefore end the approval. Expect `target_changed`,
  then revoke, activate again and require that the invocation runs. The later
  case "same bytes, new file" then starts from a live approval.
* Dotted leaf. `invalid_request` has exit status 2.
* Downgrade after remove. The slot was only revoked. Remove it, require
  `downgrade` for release 1, and install release 2 again for the cases below.
* Limits of release 1. Every operation of the first store already has the floor
  2, so release 1 can never be installed there. Run the detect cases in a second
  store `limits` with its own `Lab`, and add its failures to the first.

No case is removed. Each expected value follows the design or a rule in the
source, not the output of a run.

A scan of all tracked Odin files outside `vendor` for a context set in an `if`
block found no other site that needs the value after the block.

## 7. What Lean and Quint must establish

* All ten proofs pass `raven lean prove`, which treats warnings as errors and
  audits axioms. No `sorry`, no `native_decide`, no new axiom.
* All twelve models typecheck, their named runs pass, their invariant holds at
  the samples, steps and seeds of their own task, and the replay through
  production decisions agrees where the task has one.
* `connectors/host/model.qnt`: the invariant for 20 seeds, four real
  counterexamples to the deliberately false values, and a clean replay with
  `leaks=0`.
* The retirement of a journal needs no new model. It changes no event state;
  the store test and the native crash case cover it.

`Resolve.lean` proves `resolve [] = none`, while `instancepatch.resolve` returns
the model of the offer for a plan without agents. Do not change either here.
Say in the notes whether a plan without agents can reach it.

## 8. Acceptance tests

New test in `odin/eventstore/store_bound_darwin_test.odin`, before
`bound_revision_generation_and_row_limits_refuse_before_wrapping`:
`bound_a_writer_retires_an_unsynced_journal_without_a_change_of_its_own`.
The expected values come from the reviewed contract, not from a run:

1. `b_scene(t, .Issued)` gives an uncertain event at revision R.
2. Put 512 zero bytes as `events.db-journal`. That is a journal whose header was
   never synced.
3. `replay` and `reconcile(.Retry)` give `Unsafe_Store`. The file is kept.
4. `deliver` with a wrong token gives `Wrong_Token`. The journal still holds the
   same 512 bytes and `events.db` is unchanged.
5. `deliver` at R gives `Uncertain`. The file is gone and the bytes of
   `events.db` equal those before step 2.
6. `reconcile(.Retry)` at R gives `Pending` with result revision R + 1.

`bound_a_hot_journal_is_never_repaired_by_a_reader` stays unchanged.

`verify:event-reconcile` counts store tests in the source, so its count follows.
Check `odin/eventstore/check.py` and `tests/hook_intake/check.py` for a fixed
count and raise it by exactly one if there is one.

### Mutation controls

Each is applied, seen to fail for the named reason, and reverted.

| Control | Must fail |
| --- | --- |
| M1. Remove the call of `retire_journal` in `deliver_bound` | the new store test at step 5 |
| M7. Call `retire_journal` without the test of `authorized` | the new store test at step 4, and `ack-write` of `verify:event-delivery` |
| M2. Move `context.allocator = memory` back into the `if` of `load_through` | three tests of `odin/nodecatalog/local`, "only 0 faults" |
| M3. `-define:SANDBOX_MUTANT=chld_ignored` (existing, run by the task) | the SIGCHLD case of `tests/sandbox_run` |
| M4. Existing `REPLAY_CONTROLS` of connector host and the three CLI defects of C14 (run by the task) | each on its own field or case |
| M6. Give `.Unsupported` exit status 1 again | the two "refusal" rows of the connector CLI oracle |
| M5. Restore `d / "x"` in the event probe | the event probes, starting with the public one |

Use the define name that `tests/sandbox_run/mutants.py` uses for M3.

## 9. The mise task `verify:notion-write`

The task exists at `mise.toml:2564` and is in the `depends` of `[tasks.test]`.
Only its proof was broken. Its content stays exactly:

```toml
[tasks."verify:notion-write"]
description = "Verify noko notion writes: package boundaries, Lean request limits with production vectors, unit tests, loopback writes, publishing and uploads against a model of Notion, the real command without network, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/notion --require odin/connectors/auth --require odin/connectors/transport --require odin/connectors/secret --forbid odin/connectors/google --forbid odin/connectors/gmail --forbid odin/connectors/web --forbid odin/approot --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
.raven/raven lean prove odin/connectors/notion/proofs/Publish.lean
odin build tests/notion_write/vectors $check_plain -vet -out:"$d/vectors"
python -B tests/notion_write/cases.py proofs "$d/vectors"
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in notion:28 registry:2 transport:7; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$mode/$package-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  fixture=$(mktemp -d "$d/$mode/notion-cmd-fixture.XXXXXXXX")
  odin build odin/cmd/noko -build-mode:test -vet -vet-packages:main -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/notion-cmd-tests"
  out=$(cd "$fixture" && TMPDIR="$fixture" "$d/$mode/notion-cmd-tests" -tests:main.notion_wipes_its_token_storage_before_it_reports 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished 1 tests?"
  odin build tests/notion_read/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  python -B tests/notion_write/cases.py run "$d/$mode/driver" "$root/$check_noko" "$d/$mode/run"
done
python -B tests/notion_write/mutants.py "$d/mutants"
'''
```

## 10. Implementation instructions

1. Read `AGENTS.md`, the skills odin-coding, raven-lean and raven-quint, and
   `shared/odin-safety/SKILL.md` with `GUIDE.md`.
2. Run `git apply --check "$NOTES/prototype.patch"`, then `git apply` it. Compare
   the result with section 6. If it does not apply, make the changes by hand
   from section 6.
3. Confirm that `git status` shows no change in `vendor/`, no deleted file and
   no change of `mise.toml` other than C7.
4. Run `raven lean prove` for the ten proofs and `raven quint check` for the
   twelve models and `odin/connectors/host/model.qnt`.
5. Run the store tests, then controls M1 and M2.
6. Run at most three tasks at a time, in the foreground:
   `verify:gdocs-write`, `verify:gmail-write`, `verify:pdf-write`,
   `verify:sandbox-run`, `verify:voice-input-lifecycle`,
   `verify:connector-host`, `verify:single-node-execution`,
   `verify:event-reconcile`, `verify:lean`, `verify:notion-write`.
7. Run the tasks touched by a repair but outside the gate:
   `verify:node-catalog`, `verify:plugin-catalog`, `verify:provider-transport`,
   `verify:event-delivery`, `verify:hook-intake`, `verify:git-steps`,
   `verify:workflow-calls`, `verify:dynamic-fanout`, `verify:step-combinations`,
   `verify:matrix`, `verify:http-models`, `verify:device-approve`,
   `verify:workflow-draft`, `verify:workflow-convert`, `verify:events-agents`,
   `verify:instance-agents`. Section 12 lists where these stop today. A stop at
   exactly that place is reported, not repaired here.
8. For `verify:app-shell` and `verify:app-instances`, run the proof, the model
   check, the `model` stage and `tests/app_shell/checks_test.py`. Do not run a
   stage that opens a window.
9. The proof sweep is complete (`$NOTES/sweep`). Prove again only the proofs that
   you changed beyond the patch.
10. Run the odin-safety check with `--base 56b927ccec2d0e3d469f1a8b02c65494cda612bb`.
    Repair or explain each finding on a changed line.
11. If a task still fails, decide product or check with evidence, add it with
    its commit to `$NOTES/failures.md`, and look for the same fault in sibling
    checks. Leave `noko-p3-units` and `noko-p3-harness` work to those slices.
12. Report each command with its exit status and log path. Report what did not
    run as not run.

## 11. State of the prototype

Run in the scratch clone with every change of section 6. The checkout itself is
unchanged. The implementer runs everything again; these results are no evidence
for the gate.

| Check | Result |
| --- | --- |
| `verify:notion-write` | pass, 509 s |
| `verify:gdocs-write` | pass, 292 s |
| `verify:gmail-write` | pass, 438 s |
| `verify:pdf-write` | pass, 282 s |
| `verify:single-node-execution` | pass, 185 s |
| `verify:voice-input-lifecycle` | pass, 535 s |
| `verify:sandbox-run` | pass, 278 s |
| `verify:connector-host` | pass, 506 s |
| `verify:event-reconcile` | pass, 473 s, 1989 native checks |
| `verify:lean` | pass, 34 s |
| `verify:event-delivery`, `verify:node-catalog`, `verify:plugin-catalog`, `verify:provider-transport`, `verify:workflow-draft` | pass |
| `tests/app_shell/checks_test.py` | 104 tests pass |
| `raven lean prove`, ten repaired proofs | pass |
| Model stages with replay of git-steps, workflow-calls, dynamic-fanout, app-shell, app-instances, matrix, http-models, sandbox | pass |
| odin-safety check against the base | 12 files, 0 findings |
| M1, M2, M5, M7 applied by hand | fail for the named reason |
| M6 | the command built before the change fails exactly the two rows |
| M3, M4 | run inside their tasks |

Every proof of the repository also ran once through `raven lean prove`, on the
base or, where repaired, in the clone. The only failures left are the 14 files
that `$NOTES/failures.md` explains: ten need the LEAN_PATH of their own task and
four are negative controls that must fail. `lean-odin/Audit.lean` is a program.

## 12. Left open

* `odin/sessiondiff/proofs/Merge.lean:63,70,78,86` uses the deprecated names in
  alternatives that are not taken. It passes. The file belongs to
  `noko-p3-units`.
* The compiler warns that `convert_prepare`
  (`odin/cmd/noko/workflow_convert_darwin.odin:672`) may return the address of
  its local `watch`. The local is an allocator state and the results are strings
  from the backing allocator, as its lifetime comment says. No change here.
* `verify:app-shell` and `verify:app-instances` in full, because they start the
  application.
* These tasks use a repaired model or proof, and that part passes, but they stop
  at another fault. The faults are outside proofs, models and the gate of this
  slice. Hand them over with this evidence:

  | Task | Stops at |
  | --- | --- |
  | `verify:git-steps`, `verify:step-combinations` | `odin/flowplan/git_test.odin:126`, `git_graph_rules`: want `Role_Conflict`, got `Invalid_Entry` (`noko-p3-units`) |
  | `verify:workflow-calls`, `verify:dynamic-fanout` | dependency report: `odin/flowrun` reaches `odin/flowplan` through `odin/planhost`, which the task forbids |
  | `verify:http-models` | dependency report: `odin/planhost` is reached but forbidden |
  | `verify:hook-intake` | its dependency `verify:discovery`: `workflow --help` has no dedicated help, `storage s3` exits 0 (`noko-p3-harness`) |
  | `verify:matrix` | `odin/specialisthost/service_darwin_test.odin:780`: the query plan of `NEXT_JOB` does not use `specialist_continuations_task` (`a378c16`) |
  | `verify:device-approve` | `suite_test.odin:503`: `devices` without memory gives `None`, not `Store_Unavailable`; and polls beside the command are not all 200 |
  | `verify:workflow-convert` | its dependency `verify:documents-host`: `documents_path_allocation_failures_stop_before_any_effect` |
  | `verify:events-agents` | its native journey: "timed out waiting for run 1 completed" |
  | `verify:instance-agents` | its native cases: `catalog init` ends with status 1. The scratch location may be the reason; run it in the checkout first |

## Gekko gaps

None. This slice touches no rendering or Metal code.
