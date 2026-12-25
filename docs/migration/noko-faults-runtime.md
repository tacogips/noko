# Known failures of the runtime checks

Design for slice `noko-faults-runtime`, base commit `6a7d2fe`. It explains and repairs eight
failing checks of the full suite, run on `3f1178b` (logs in `notes/noko-full2`):
`verify:event-delivery`, `verify:event-occurrence`, `verify:event-reconcile`,
`verify:hook-intake`, `verify:graphql-work-control`, `verify:graphql-loop-views`,
`verify:topic-control` and `verify:connector-host`.

This phase allows type checks only. Every cause below comes from reading the code and the
existing logs. Nothing was built or run for this design.

## 1. Verdicts

| Check | Wrong part | Cause |
| --- | --- | --- |
| event-delivery, event-occurrence, event-reconcile | test | expects that a new delivery key writes nothing. **No event is applied twice or lost** |
| hook-intake | test and product | the client reads without a limit; a server that stops before accepting keeps its queue open |
| topic-control | product | `noko topic list --output ...` on the default store asks for bot 0 |
| graphql-work-control | check | takes the error `path` for data |
| graphql-loop-views | check | passes `ID@REV:DEF`; the command takes `ID:REV:DEF` |
| connector-host | test | a fixture is returned by value and points into the dead stack frame |

## 2. Evidence

### 2.1 Event store: `applied` on an alias

The failing line is the last admission in `independent_sources_do_not_block_or_move_each_other`
(`odin/eventstore/hook_darwin_test.odin:410`). Source `feeda` already stored the content of
seed 2 under key `k2`. The test sends the same content under the new key `k5` and expects
`applied = false`.

The contract says otherwise:

- `docs/migration/noko-verified-events.md` and `hookintake/policy/policy.odin`
  (`admit_effects`): an alias has the effect `new_keys = 1` and no new outcome.
- `hook_admit` sets `applied` when it committed any mutation (`hook_darwin.odin`, end of the
  procedure). For an alias this is one row in `hook_keys`.
- `duplicate_and_alias_retries_resolve_across_reopen_and_after_ack`, in the same file, expects
  `true` with `CODE_DUP` for the same step, and it passes.

Can the product apply an event twice, or lose one? By reading, no:

| Risk | Guard |
| --- | --- |
| same key again | `PRIMARY KEY(source, replay_key)`; `.Replay` resolves and writes nothing |
| same content, new key | `UNIQUE(source, relay_id)` on `hook_intake`; only a key is added |
| two processes | exclusive store lock, facts reloaded inside the transaction |
| process loss | event, intake row, key and checkpoint commit in one transaction |
| ambiguous commit | the key is read back before success is reported |
| same key, other content | `Conflict` (409), no write |
| blocked by an unsettled row | `Pressure` (429), nothing stored, so the sender retries |

The hostile test procedure also cannot do it: `hook_decision_ok` refuses a new intake row when
the relay row exists. The alias answer is 200, which tells the sender that the event is known.

The test has a real weakness. Its comment says "a relay identity of source b never resolves
under source a", but `feeda` owns the same content by then. The claim is only tested while
`feedb` alone holds it. Section 7 adds that step.

### 2.2 Hook intake: a client that waits forever

`cancellation_closes_without_a_reply` (`odin/hookintake/host_darwin_test.odin`) hangs on every
run, not only under load:

1. The client connects and stays in the listen queue.
2. `stop_request` is set. `accept_one` tests the flag before it accepts and returns.
3. `serve_once` returns. The listener is still open, because the test closes it in a `defer`.
4. `host_status` (`:61`) reads. The kernel holds the connection, so neither data nor an end
   arrives, and the `defer` is never reached.

The log agrees: `hookintake-none` started and never ended, and no accepted socket existed.

Can the real server do this to a client? For a limited time normally, without limit in one
case. `hk_run` (`odin/cmd/noko/hook_darwin.odin:329`) calls `serve_once` and then `hk_report`,
which writes to stdout and stderr. The listener closes only when `hk_run` returns. If nobody
reads stdout and the pipe is full, the write blocks and every queued client waits with it. This
holds for a second client behind a served one, and for a first client after a cancel or an
expired deadline. The design says "close on cancellation or transport failure", so the product
is wrong too.

An accepted client is safe: every wait in `serve_once` is bounded and its socket is closed on
every path. The store lock wait is bounded by `LOCK_POLLS`.

### 2.3 Topic list on the default store

`parse_repository` (`odin/topiccli/local.odin`) returns early for `list` and never sets
`req.bot`. `create`, `show` and `set-policy` add `--bot 1` (`LOCAL_BOT`) and go through
`parse_explicit`. So `store.list(dir, 0)` gives:

- on a store with topics: `Wrong_Bot`, "topic store belongs to another main bot";
- on a new store: `seed_default` with bot 0, which the domain refuses.

`noko topic list --output text` and `json` therefore never work for a user. The test is right.
`tests/topic_policy/cli_check.py` covers the command as well, but its task did not run in the
full suite.

### 2.4 Work control: refusals with a path

All nine failures have this body:

    {"data":null,"errors":[{"message":"Resolver failed","path":["workHandover"],"extensions":{"code":"RESOLVER"}}]}

`data` is null and nothing was dispatched. The command help promises "a fixed RESOLVER or
request error and no data", and that is what arrives. The nine cases are the ones that fail
inside the probe resolver (`work_control_args_ok`): the document is valid and an argument is
not. The GraphQL engine then names the field, as the GraphQL specification requires for a field
error. The name is public; it is in the help.

The check (`tests/graphql_work_control/check.py:347`) searches the whole text for
`"workHandover"`. That finds the path. It would also miss data under an alias. It should parse
the reply.

The owner failures use `work_control_failure_make`, which has no `path`. Both forms are allowed
and stay as they are.

### 2.5 Loop views: grant spelling

`parse.odin:122`, all six help texts, `docs/migration/noko-loop-read-commands.md:29` and
`tests/loop_cli/cli_cases.py` use `ID:REV:DEF`. `tests/graphql_loop_views/check.py:486` builds
`ID@REV:DEF`, which mixes in the form of `findings --grant`. Usage error is the right answer.

Line 644 has the same mistake and was hidden by it: `loop gates` on a damaged store must fail,
and it failed only because of the usage error. That case never tested the damage.

### 2.6 Connector host: a fixture that points into a dead frame

`Lab` (`host_darwin_test.odin:197`) holds two path buffers and two strings that point into them.
`install_with_fault` (`fault_darwin_test.odin:20`) fills a local `Lab` and returns it. The copy's
`store` still points into the old frame, so the path is garbage and `store_open` refuses it with
`Invalid_Request`. `unresolved_ambiguity_blocks_the_handle` keeps its `Lab` in one frame and
passes. The product is right to refuse.

## 3. User journey

1. `noko topic list --output text` prints the topics of the default store. On a new HOME it
   prints `topic:general`.
2. A sender that connects to `noko hook intake --once` while the command is stopping, expiring
   or already serving another request sees its connection close at once. It can retry, and does
   not depend on whether someone reads the command's output.
3. A maintainer runs the eight checks and gets a result. No test client waits forever.

No stored byte, exit status, reply or output line changes, except that the list command works.

## 4. Invariants

- F1. In one source, one content has one receipt and at most one event, under any number of keys.
- F2. `applied` is true exactly when the store committed a mutation. For an alias that is one key.
- F3. A relay identity is looked up in its own source only.
- F4. When `serve_once` ends without a peer after it started to wait, the listener is closed.
  With `bad_config` it never started, and the listener is untouched.
- F5. `hk_run` closes the listener before it writes the report.
- F6. Each of the four local topic commands uses the main bot 1 and no other.
- F7. A refused work edit has no `data`, or null, and exactly one fixed error.
- F8. A test client's wait has a limit, and reaching it is a failure. It never counts as "closed".

## 5. Packages, API and ownership

No package, import or exported signature changes. No dependency direction changes.

| Package | Change |
| --- | --- |
| `odin/topiccli` | `list` in the local form goes through `parse_explicit` with `LOCAL_SCOPE` and `LOCAL_BOT`; control `local_list_unbound` of the existing `TOPICCLI_MUTANT` |
| `odin/hookintake` | `serve_once` closes the listener when it ends without a peer; private `MUTANT :: #config(HOOKINTAKE_MUTANT, "")` with `keep_listener` |
| `odin/cmd/noko/hook_darwin.odin` | `hk_run` closes the listener before the report |
| `odin/eventstore` | comment of `Hook_Result.applied`; private `HOOK_MUTANT :: #config(EVENTSTORE_HOOK_MUTANT, "")` with `relay_any_source`; production SQL is unchanged |

Ownership and failure paths:

- The caller still owns the `Listener`. `serve_once` may close it. `listener_close` clears `open`,
  so the caller's `defer` is then a no-op and no descriptor is closed twice.
- Closing a listener makes the kernel reset the connections in its queue. The client sees a
  reset or an end of stream. Both count as closed.
- If the report cannot be written, the exit status rules stay the same.
- There is no new allocation, thread or callback. The argument array in the topic parser lives on
  the stack for the call. `parse_explicit` borrows only `store` from it, and that is cleared.
- The three controls are empty strings in production. No test control adds a runtime branch.

## 6. Model and proof

None. No state machine or arithmetic changes. The admission model (`intake.qnt`), its Lean proof
and the ledger model already state F1 and passed in the full run. F3 is a property of a SQL text,
which only a native test can reach. F4 to F6 are single assignments or calls on one path.

## 7. Acceptance

Expected values are derived from the contract, not from program output.

### Native tests

**N1** `eventstore.independent_sources_do_not_block_or_move_each_other`. Existing steps stay.

| Step | Expected |
| --- | --- |
| new: `feeda`, `k2`, seed 2, right after `feedb` stored seed 2 and before the ack | not applied, `CODE_BLOCKED`, receipt 0. Resolving to `feedb` would give receipt 2 |
| `feeda`, `k5`, seed 2, after `a2` | applied, `CODE_DUP`, receipt 3, position 2, not dead |
| tally around that step | equal except `keys` plus 1 |
| totals: `a1`, `b1`, `a2`, alias | intake 3, keys 4, checkpoint 3, events 3, cursor of `feeda` 1 |
| key row of `k5` | `seq` 3 |
| `k5` again, then `k2` again | not applied, `CODE_DUP`, receipt 3, position 2, tally unchanged |

**N2** `hookintake.cancellation_closes_without_a_reply`: two clients in the queue, stop, serve.
Both clients end with status 0 and 0 bytes within the limit, and `l.open` is false.
`no_peer_expires_without_a_reply` also expects `l.open` to be false.
`bad_config_refuses_before_accept` also expects `l.open` to stay true.

**N3** `host_status`: a read that reaches the limit fails the test with
`the server left the client waiting`. The limit is 5 seconds. `serve_once` has returned by then,
so all bytes are already in the socket and the value does not race with the server.

**N4** `topiccli.repository_grammar_selects_local_defaults_from_one_slug`: `req.bot` is 1 for
create, set-policy, show and both list forms, and `store` is empty.
`local_commands_succeed_on_a_private_store_without_leaks` stays and gains, in a second new
directory, `list --output text` as the first command: `topic:general\n`, twice.

**N5** the three tests of `connector_host` that exist only with `HOST_FAULTS`. Assertions unchanged.

**N6** `main.work_control_refused_documents_perform_no_dispatch`: each launch binding variant and
the odd hex, short and long signature bodies start with `{"data":null,"errors":[`. The oversized
body is refused by a limit and keeps its present assertion.

### Process checks

**P1** `tests/graphql_work_control/check.py`: the refusal oracle parses the body. It accepts an
object with one error from the fixed table of messages and codes, `data` absent or null, and a
`path` only for RESOLVER and only `["workHandover"]`. Self-test of the oracle in the new task:

| Body | Verdict |
| --- | --- |
| the nine logged bodies; the same without `path`; `{"errors":[BAD_REQUEST]}` | accepted |
| `data` with six slots, with or without `errors` | refused |
| `{"data":{"workHandover":null},"errors":[...]}` | refused: the contract is null data |
| `data` under an alias; two errors; unknown code; a message from another code; a slot name in the message; a second path element; no errors | refused |

**P2** `tests/graphql_loop_views/check.py`: both grants use `ID:REV:DEF`. New: `loop gates` of runs
20 and 21 equals `TWICE`. On a damaged copy `loop gates` gives exit 1, empty stdout and exactly
`noko loop: read unavailable\n`.

**P3** `tests/hook_intake/process/check.py`, new case `queued-peer-release`: section 9, step 5.

**P4** `general_and_empty_homes` of `tests/topic_policy/cli_check.py` against a real `noko`:
default lists in text and JSON for new and used homes.

### Mutation controls

| Control | Define | Must fail | How |
| --- | --- | --- | --- |
| C1 | `TOPICCLI_MUTANT=local_list_unbound` | both tests of N4 | in the task |
| C2 | `HOOKINTAKE_MUTANT=keep_listener` | N2, with the text of N3 | in the task |
| C3 | `EVENTSTORE_HOOK_MUTANT=relay_any_source` | N1, at the new blocked step | in the task |
| C4 | bodies of P1 marked refused | the oracle | in the task |
| C5 | close after the report in `hk_run` | P3: second client still waiting after 5 s | by hand, build phase |
| C6 | `Lab` returned by value | N5 | by hand, build phase |

C3 in detail: without the source in the query, `feeda` finds the row of `feedb`, the double
answers `Alias`, and the store commits key `k2` with receipt 2 instead of `CODE_BLOCKED`.

## 8. The new task

Add at the end of `mise.toml`, and add `"verify:known-faults-runtime"` at the end of the
`[tasks.test]` `depends` list:

```toml
[tasks."verify:known-faults-runtime"]
description = "Verify the repaired known failures of the runtime checks: alias receipts of the event store, bounded hook clients and release of queued ones, topic list on the default store, connector publication cuts, work control refusals and loop reads, with three compiled mutants"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
python -B tests/known_faults_runtime/check.py
'''
```

`tests/known_faults_runtime/check.py` runs independent chains of commands with at most three
workers, prints one line with exit status and log path for each command, continues after a
failure and exits 1 if anything failed. Its steps:

| Step | Command | Requirement |
| --- | --- | --- |
| `oracle` | cases of P1 in the process itself | each verdict as in the table |
| `eventstore` | `odin test odin/eventstore`, two names (N1 and the alias retry test) | exactly 2 pass |
| `eventstore-control` | the same with C3 | fails, names N1, `1 test failed` |
| `hookintake` | `odin test odin/hookintake` | exactly 22 pass |
| `hookintake-control` | one name (N2) with C2 | fails, names N2, contains the text of N3 |
| `topiccli` | the two names of N4 | exactly 2 pass |
| `topiccli-control` | the same with C1 | fails, names both |
| `connector-faults` | `odin test odin/connectors/host -define:HOST_FAULTS=true`, three names | exactly 3 pass |
| `work-control-native` | `odin test odin/cmd/noko`, one name (N6) | exactly 1 passes |
| `signer`, `work-control` | build the signer, then `check.py --refusals SIGNER NOKO` | ends with `graphql work control acceptance ok`, at least 150 assertions |
| `producer`, `reader-probe`, `loop-views` | two builds into one directory, then `check.py --findings PRODUCER NOKO` | exit 0 |
| `hook-process` | `process/check.py --debug NOKO --only queued-peer --only cancellation` | `2 case runs`, no `SKIP` |
| `topic-list` | P4 | returns without an assertion |

`NOKO` is `check_modes.noko()`. No step builds `noko`. The big tasks keep their full runs.

## 9. Implementation instructions

1. Read the odin-safety rules. Work only in this checkout. Run `odin check` and the type check
   only. Do not build, test or run.

2. **`odin/topiccli/local.odin`.** Replace the `if a == .List` block of `parse_repository`:

   ```odin
   if a == .List {
   	// The local defaults complete the explicit form, as for the other commands.
   	full := [?]string{ACTION_NAMES[.List], FLAG_NAMES[.Store], LOCAL_SCOPE, FLAG_NAMES[.Bot], LOCAL_BOT, FLAG_NAMES[.Output], rest[1]}
   	req, usage = parse_explicit(full[:])
   	if usage != .None {return {}, .Bad}
   	when MUTANT == "local_list_unbound" {req.bot = 0}
   	// The store placeholder is never opened.
   	req.store, req.local = "", true
   	return req, .None
   }
   ```

   `repository_form` already guarantees two arguments with `--output` first. `positional` stays
   false, as today. Extend the two tests of N4. In `local_test.odin` compare with
   `tp.MainBot_ID(1)`. In `local_store_test.odin` move the directory setup into a file-private
   helper `fixture_make(t, buf) -> Fixture_Store` and the clean up into `fixture_drop`. The
   caller owns the buffer; the path is cloned into temporary memory as now. Do not return a
   struct that points into itself.

3. **`odin/hookintake/host_darwin.odin`.** Add near `stop_flag`:

   ```odin
   // Compile-time seeded defect for a negative control. Empty in production.
   @(private)
   MUTANT :: #config(HOOKINTAKE_MUTANT, "")
   ```

   and in `serve_once`:

   ```odin
   if !accepted {
   	// This host serves one request. Closing the listener resets peers that are
   	// still queued, so none of them waits for the caller.
   	when MUTANT != "keep_listener" {listener_close(l)}
   	return
   }
   ```

   Update the ownership note at the top of the file: the caller owns the listener, and `serve_once`
   closes it when it ends without a peer. Do not close it after a served request: tests
   use one listener for two exchanges.

   **`odin/cmd/noko/hook_darwin.odin`**, `hk_run`: between `serve_once` and `hk_report` add
   `hi.listener_close(&l)`, with a comment that a blocked report must not hold queued clients.
   Keep the `defer`.

4. **`odin/hookintake/host_darwin_test.odin`.**
   - `HOST_WAIT :: 5 * time.Second`. `host_connect` sets
     `net.set_option(sock, .Receive_Timeout, HOST_WAIT)` and expects nil.
   - `host_status :: proc(t: ^testing.T, sock: net.TCP_Socket, loc := #caller_location) -> (status: int, bytes: int)`.
     In the loop: `.Interrupted` continues. `.Would_Block` and `.Timeout` fail the test with
     `the server left the client waiting` and stop. Darwin reports an expired limit as
     `.Would_Block`. Any other error, or 0 bytes, is the end. Pass `t` at every call.
   - Extend the three tests of N2. Connect both clients before `stop_request`. Call `stop_clear`
     directly after `serve_once`, as now, so a failure cannot leak the flag into later tests.
   - The package keeps 22 tests. Do not change `HOOKINTAKE_TESTS`.

5. **`tests/hook_intake/process/check.py`.** Add `import fcntl` and the case after `cancellation`:

   1. `fx = Fixture(binary, f"qp-{label}", SVIX).init()`, `before = fx.snapshot()`,
      `it = Intake(fx, binary)`, `read_end, write_end = os.pipe()`.
   2. `p = subprocess.Popen(it.argv(), env=dict(BASE_ENV), cwd=str(fx.dir), stdin=PIPE,
      stdout=write_end, stderr=PIPE)`, append to `LIVE`, write `fx.reg_bytes()`, close stdin and
      set `p.stdin = None`.
   3. Read the announce line from `read_end` with `select` and a 20 s limit. Take the port.
   4. Fill the pipe. Set `O_NONBLOCK` on `write_end` with `fcntl`, write 512-byte blocks and then
      single bytes until each raises `BlockingIOError`, then restore the flags. The flags belong
      to the shared pipe, so they must be restored before a client connects.
   5. Open client 1, then client 2. Client 1 sends `b"GET / HTTP/1.1\r\n\r\n"`. Its reply must be
      `reply_bytes(400)`.
   6. Client 2: `settimeout(5)`, `recv(1)`. `b""` or `ConnectionResetError` is released.
      `socket.timeout` is a failure: "a queued client waits for the reader of the report".
      Any data is a failure.
   7. `check(p.poll() is None, ...)`: the process was still blocked on the report. Without this
      the case would prove nothing.
   8. Close `write_end`, read `read_end` to its end with a 20 s limit, wait for the process with a
      20 s limit. Exit 1. The last line parses as JSON with `status` 400, `committed` false.
      `fx.snapshot() == before`.
   9. Close both pipe ends and both clients in a `finally`, each once.

6. **`odin/eventstore`.** `hook_types.odin`: state at `Hook_Result.applied` that it is true when a
   mutation was committed, and that an alias commits one key and no event. `hook_darwin.odin`: add
   the private `HOOK_MUTANT` constant and

   ```odin
   HOOK_RELAY_SQL :: "SELECT ... WHERE i.relay_id=?2" when HOOK_MUTANT == "relay_any_source" else "SELECT ... WHERE i.source=?1 AND i.relay_id=?2"
   ```

   Copy the production text unchanged. Then edit N1. Do not change `admit_ok`, the other tests or
   the test double.

7. **`odin/connectors/host/fault_darwin_test.odin`.** `install_with_fault :: proc(t, lab: ^Lab, f) ->
   (Reason, Mode)`. Each loop body declares `lab: Lab` and passes `&lab`. Add at `Lab`:
   `// lifetime: store and input point into the buffers of this value. Never copy or return it.`

8. **`tests/graphql_work_control`.** New `refusal.py` with `FIXED` (code to message, copied from the
   GraphQL package's documented codes: BAD_REQUEST, UNAUTHENTICATED, SYNTAX, UNSUPPORTED,
   OPERATION_SELECTION, UNKNOWN_FIELD, VALIDATION, COERCION, FORBIDDEN, RESOURCE_LIMIT, RESOLVER,
   INTERNAL) and `problem(body) -> str | None`. The allowed keys are `data` and `errors`;
   `message`, `path` and `extensions`; `code`, and `limit` only for RESOURCE_LIMIT. `refused` in
   `check.py` uses it. An empty body stays allowed as today: a large refused upload can lose its
   reply to a reset. Count empty bodies and require that only `oversized body` has one.
   Add the leading option `--refusals`: only `refusals()` runs per binary, then the same leak scan
   and exit rules. Without it nothing changes. Extend N6 in
   `odin/cmd/noko/work_control_server_darwin_test.odin`.

9. **`tests/graphql_loop_views/check.py`.** Fix both grants. At the damage site use
   `grants[0].replace("@", ":", 1)`, because the revision must be read before the damage. Add the
   assertions of P2. Add the leading option `--findings`: only `finding_reads` runs per pair, and
   the leak scan and the minimum count stay.

10. **`tests/known_faults_runtime/check.py`** as in section 8. Take `private_run_dir` and `counted`
    from `tests/hook_intake/check.py` by copying the form (that file runs on import). Rules:
    - Children get `TMPDIR`, `TMP` and `TEMP` of the private directory below
      `DARWIN_USER_TEMP_DIR`; stores need private ancestors. Remove only that directory at exit.
    - Every `odin test` has `-vet`, the custom attributes `raven_checked,raven_wrap`,
      `ODIN_TEST_THREADS=1`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and an explicit `-out` in
      `RAVEN_RUN_DIR`. `eventstore` needs `EVENTSTORE_TEST_ROOT`, a new 0700 directory per run.
      `odin/cmd/noko` uses `-vet-packages:main,workcontrol`.
    - Modes come from `check_modes.select` for passing tests and `check_modes.tool()` for controls.
    - Each step has a limit of 1800 seconds. A step that reaches it failed. That includes controls:
      a timeout never counts as a rejected mutant.
    - A control must exit nonzero, print a `Finished` line and name the expected test, so that a
      compile error does not pass as a kill.
    - For P4 import `tests/topic_policy/cli_check.py` by path, set `NOKO` and `SCRATCH`, and call
      the function. It does not use `DRIVER`.

11. Add the task and the dependency to `mise.toml`. Change nothing else there.

12. Run the type check and the safety check with `--base 6a7d2fe`. Write
    `notes/implementation.md`: each test and control as NOT RUN, and section 10 as the list of
    what to watch.

## 10. For the build phase

Status: implemented as described. Only type checks ran. No test, mutation control, process
check or task was built or run, so all eight checks stay open.

- N2 relies on Darwin resetting queued connections when a listener closes. If the client instead
  waits, C2 and the clean run fail in the same way.
- P2 now reaches the damage cases of `loop gates` for the first time. The GraphQL read uses the
  same `runhost.loop_reader_load` and refused all of them in the full run.
- After the three connector tests pass, `verify:connector-host` continues with stages the full run
  never reached. The same is true for `verify:topic-control` and `verify:hook-intake`. New failures
  there are new findings, not a sign that these repairs are wrong.
- The eight original tasks must run once in full.

## 11. Left open

- `verify:windows`, `verify:review-persist`, `verify:plugin-owner-policy`,
  `verify:cache-maintenance`, `verify:workflow-copy`, `verify:mail-collection`, `verify:review-skip`,
  `verify:local-plugin-lifecycle` and `verify:storage-soko` belong to other slices.
- `serve_once` checks its deadline before the first poll. A machine that stalls for the whole
  deadline can therefore expire with a client in the queue. That client is now released, not
  served. `stalled_peer_gets_a_timeout_reply` (150 ms) could then fail; it cannot hang.
- Owner failures of the work control host have no `path`, probe failures do. Both are within the
  contract.

## 12. Gekko gaps

None. The slice has no window, drawing or input code. Neither Emaki nor Bukko is touched, so no
duplication between them was seen.
