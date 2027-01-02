# One complete Darwin command run per catalog call

Source review at `a3cea6ababd8fff6282b5c0c364d95889247f30b`. Design only.
The count gap is real in the source. **A single environment passed to the
current package cannot satisfy the tests.** Start with the Instagram peer
extraction below. Keep all six gates open. Enabling two flags in the shell
alone would expose further failures.

## What is counted

The following tasks source `tests/catalog_admission/counted.sh`. Each has
one command package call per selected mode in `mise.toml`.

| Task under `verify:` | Line | Output stem before the mode |
| --- | ---: | --- |
| catalog-admission | 1292 | admission-cmd |
| workflow-activation | 5047 | activation-cmd |
| workflow-consolidation | 5079 | consolidate-cmd |
| catalog-lifecycle | 5137 | lifecycle-cmd |
| graphql-catalog-roots | 5545 | roots-cmd |
| graphql-public-catalog | 6338 | public-cmd |

Keep the shared subshell boundary, mode loop from `scripts/check-modes.sh`
(none, also speed only for `ODIN_CHECK_RELEASE=1`), original output paths,
`-vet -vet-packages:main`, both Raven attributes, fatal bad memory and
`ODIN_TEST_THREADS=1`. Public also sets compiler `-thread-count:1`.
Serial tests still have no guaranteed relative order. Keep every other
package call and task dependency. The webcli account insertion from
`public-catalog-account-selection.md` is present. The earlier webhost
call still lacks the account define and private root. Its four guarded
tests can stop the task before main. This design authorizes no task edit,
browser pin change or inference of main success from that stop.

I found 739 distinct procedure names after test attributes in direct
`odin/cmd/noko/*_test.odin` sources, including Darwin files. No ignore
tag there. The registration breakdown follows the enclosing blocks,
including column-zero declarations inside a block.

| Condition | Declarations at this revision |
| --- | ---: |
| Ordinary | 693 |
| WORKBOARD_READ_BARRIER via DETAIL_BARRIER_BUILD | 3 |
| NOKO_MEDIA_PROCESS_FIXTURES | 2 |
| NOKO_INBOXPROOF | 38 |
| NOKO_INSTAGRAM_TLS_TEST | 3 |

The wrapper already enables the barrier and media. Thus 698 is a predicted
registration count, **not** a finished count or exit observation. The key
root is a required input to managed tests. It does not control registration.
The delegate topic ASan conditional exports a symbol. The desk owner flag
adds assertions inside an existing test as described in
`repair-desk-fixture.md`. Leave both defaults and dedicated lanes intact.
Keep `EES_REPLY_TEST_CUTS` off. Its process fixture in
`events_reply_fixture_darwin.odin` falls outside the scanned suffix.
Do not generalize the desk precedent into moving assertions out of tests.

Keep `test_count.py` unchanged, including its comment and build handling,
nonempty and distinct declarations, REQUIRED names in catalog, planhost
and flowapi, exactly one Finished match equal to current declarations and
the success text. No fixed denominator, new declarations, renames, suffix
moves, skip paths, filtered partitions, extra summaries or synthetic output.
Require one unfiltered native test invocation in each call. The shared main
branch alone should eventually add both missing defines and
`native_tests.STATE_LOG`. Compare its complete log with
`native_tests.clean` on every qualified declaration as an additional identity
check. Keep the original count check on that same log. A nonzero child,
peer or cleanup failure fails even with a successful summary.

## First independently reviewable change

In `odin/connectors/instagram/tests/offline.py` extract the existing peer
lifetime and output check. Proposed private Python API, with
`_instagram_peer` implemented by `contextlib.contextmanager` over an
`Iterator[_InstagramPeer]` and the record frozen.

```python
@dataclass(frozen=True)
class _InstagramPeer:
    root: Path
    pem: Path
    port: int
    audit: Path

def _instagram_peer(run_root: Path) -> AbstractContextManager[_InstagramPeer]: ...
def _instagram_env(peer: _InstagramPeer) -> dict[str, str]: ...
def _check_instagram_output(stdout: bytes, stderr: bytes) -> None: ...
```

The caller lends an existing canonical private directory. The context owns
a fresh child, key, certificate, listener, server, worker and all observations.
Yield only after startup. Borrow paths and port until exit. Return only
`NOKO_INSTAGRAM_TEST_PEM`, `NOKO_INSTAGRAM_TEST_PORT` and
`NOKO_INSTAGRAM_TEST_AUDIT` as strings from the environment helper.
The dedicated CLI continues setting HOME and all three temp variables to
the peer root, using its current argv, 180-second child bound, output
checks before forwarding either stream and return-code check. Preserve
`OFFLINE_TESTS` and the outer 240-second exact clean verdict in
`tests/native_completion/social/instagram_tls.py`. The future counted
caller keeps its own HOME and TMPDIR. Odin creates a fresh
`instagram.XXXXXXXX` under TMPDIR per case and borrows the grants and
trust store through the synchronous client lifetime. It needs no peer HOME.

Keep the real OpenSSL invocation and timeout, one-day certificate with all
three SANs, loopback ephemeral bind, TLS and zero DNS fallback. Run Python
with assertions enabled. Keep all eight disclosure sentinels, request
assertions, errors, exhausted prefixes and exact 13-key request Counter.
The three added names are `main.instagram_private_feature_binding`,
`main.instagram_private_upload_continuation` and
`main.instagram_private_upload_range_boundaries`. The other three in
the six-name lane already register. Only 456 consumes the ordered
(offset, retained length) pairs (0,3), (3,2), (5,3). It receives partial
disconnects then success. The peer appends, flushes and syncs the actual
audit before each outcome. Require fresh absence then exactly these lines
with final newlines.

```text
0 8 8 abc settled
3 8 5 de settled
5 8 3 fgh complete
```

Never prefill the audit. Odin uses the observations for signed progress.
457 and 458 independently check 65536 and 65537 patterned bytes, including
the 457 publish disconnect. Preserve ordering within an operation only.
On every exit shut down the started server, join, close and remove only
its directory. Retain original failures alongside cleanup failures. Bound
stalled handshakes and reads before admitting a shared caller, since
`shutdown()` alone cannot interrupt a blocked handler.

Limit this first change to that extraction and focused Python controls.
Exercise the unchanged dedicated invocation and social launcher checks,
alternate test order, repeated fresh contexts, setup and child failure,
sentinel disclosure, missing/extra request, wrong offset, stale audit and
worker error. Require the exact six successes and peer observations on the
positive path. No counted wiring yet. This reuses the existing protocol
without changing a transition, algorithm, Odin import or production API.

## Inbox inputs and consumers

The independent ordered ledger is `tests/inboxproof/inventory.py`, checked
by `check_declarations` in `check.py`. In `events_inboxproof_*_test.odin`
the guarded contributions are base Darwin 5 (two schema, replay, inventory,
history), owner 4, relay 1, relay regression 11, reply 4 and reply
controls 13. The first three owner tests are outside the guard. The two
draft controls and five transport names in NATIVE also already register.
Do not add the ledger wholesale to the count.

Use only the current coordinator-owned Inbox dispatch. Its Raven pin matches
the source gitlink here. Preserve all 23 producer signatures, readiness,
ordered declarations, directed tests including retention, both safe checks,
eleven refutations, seeds, bounds, mutants, restoration and dedicated native
commands. The consumer needs three different closed roots.

* `NOKO_INBOXPROOF_ITF` names `current/products/T`. Use both models'
  named and sim lanes, six reply and five relay named traces and 100
  simulations of 61 rows each per model. Keep seed 12345, 1000 samples,
  60 steps, row/s schema, 8 MiB limit and exact ordered `trace_rows()`.
  Require separate inventory and production replay completions, each
  211 files and 12,394 rows. Inventory alone proves no replay.
* `NOKO_INBOXPROOF_HISTORY` names `current/products/history` with the
  sole managed 61-row `torn_archived_inputs_test.itf.json`.
  `NOKO_INBOXPROOF_PREFIXES` names the private sibling of `current`
  containing prune-12, prune-11, torn-21 and torn-20 ITFs in that replay
  order. Derive from current prune and the alternate via `Bundle.align`,
  retaining the pinned archive, audit, seven comparisons and exact typed
  deltas. Require five production replays totaling 125 rows. Never substitute
  archive bytes, truncate by hand or replace current sim/0.

**Handoff blocker.** `stage()` publishes `stage.json` and returns an exit
code. It offers no standalone validated fixture import. A path, latest
directory, matching revision, JSON status or bare `dispatch.revalidate`
is insufficient. Before wiring, agree a coordinator handoff with the Inbox
owner. Smallest proposed interface inside the live producer scope is
`consume(roots: InboxRoots) -> None`, where frozen `InboxRoots` has
`itf: Path`, `history: Path`, `prefixes: Path`. The producer calls it
synchronously with borrowed immutable products only after successful
publication and full revalidation. Failure raises and invalidates counted
acceptance. Keep ordinary standalone stage semantics. No scheduler change
or implicit formal execution from counted. If separate processes are
required, obtain independent approval for equivalent reopening and
revalidation before use. There is no such approval assumed here.

Bind the exact clean checkout, revision, modes, tool and formal origins,
transitive inputs, readiness, plans, results, log bytes and exits, mutation
receipts, compiler closures, corpus, history bundle, alignment and derived
bytes before and after use. Compare the published canonical bytes to the
recomputed aggregate and recheck candidate and policy. Use the producer's
existing checks, including `check_history`, with intact descriptors and
closed private trees. A dedicated binary closure cannot attest the counted
binary. Record its own build inputs, flags and executable separately.
Reuse only intact identical evidence under existing policy. No ambient
fixture discovery, symlink aliases, writable sharing or stale fallback.

## One runner, separate fixture scopes

Keep the shell-owned canonical Darwin per-user build root resolved through
`scripts/odin_paths.py` before HOME changes. Keep fresh `run.XXXXXXXX`,
trusted ancestors, 0700 admission-keys and home, compile-time
`SERVICEKEY_TEST_ROOT`, private HOME, XDG_CONFIG_HOME and TMPDIR/TMP/TEMP.
Run `tests/media_speech/speech_fixture.py` once on the empty home. It calls
both write functions, checks the synthetic AV input and supplies both plans,
grants, samples and runs directory. Both media home variables must equal
HOME. Keep the synthetic token and absent phase, speech run 1 and tools
run 2, including stale refusal, resume and status checks. No crash cut.
Use a minimal child environment with pinned tools, private XDG paths and
only explicit synthetic inputs. No inherited selectors, catalog FDs,
credentials, proxies, account access, real provider, desktop or external
network. Keep binaries, traces and complete private evidence under the
coordinator's Raven output. Remove only owned scratch after all users end.

A future test-only adaptation needs review. Keep every original
`@(test) proc(t: ^testing.T)` name, body and assertion. The runner owns
`t`. One option is a counted-only compile-time private fixture directory
with fixed subdirectories per consumer. Use test-local acquisition around
the unchanged body, never runtime detection of a missing fixture as a
reason to succeed. Proposed file-private Odin boundary for each affected
test in package main:

```odin
Catalog_Case :: enum { Invalid, Inventory, Replay, History, Expiry, Relay,
                      Chat, Origin, Stream, Reopen, Send }
catalog_case_run :: proc(t: ^testing.T, kind: Catalog_Case,
                         body: proc(t: ^testing.T)) -> bool
```

Only the counted build uses this adapter. Reject invalid kind or missing
inputs before invoking the body. Invoke once synchronously, require no test
failure and checked restoration, and assert the returned bool. Do not add
a registration or change the dedicated builds. Borrow the handle and
callback for that call only. Own saved values, including absence versus
empty, in a checked local arena through restoration. Take copies before
environment mutation. Check every acquisition and unwind partial setup
in reverse. Save cwd by descriptor, stdin and any redirected descriptors,
signal actions and mask before mutation. Restore after workers join, check
closes and restoration even after assertion failure. A broken restoration
must stop further unsafe execution and fail the run. No pointer into
reset temporary storage or unjoined callback. Serial execution is necessary
but insufficient if another worker can still observe process globals.

* At entry require absent standard and mutant selectors, including empty
  exports. Install ITF only for inventory and replay. Install history and
  prefixes only for history. Preserve the explicit absence assertion at
  `events_inboxproof_darwin_test.odin:541–544`. Never clear a supplied
  mutant to make it pass. Keep the reply fixture's own HOME/catalog
  save/clear/restore and canonical, owner, path (including 1024-byte
  limit), kind, size and directory checks.
* Reuse two independent `tests/inboxproof/loopback.py` peers. Scope
  `NOKO_INBOXPROOF_FIXTURE_ROOT` and `_PORT` to the matching case.
  Expiry uses normal mode, ca.pem, original.json, no control port and
  exactly one connection each for room-full and room-one-free with the
  `inboxproof-` prefix. Replay, owner-recovery, cleanup and relay use
  replay mode with `NOKO_INBOXPROOF_RELAY_CONTROL_PORT`, explicit
  `NOKO_CATALOG_CONFIG` and `NOKO_CATALOG_STORE` under that peer root,
  no project or descriptor overrides. Keep fresh replay-XXXXXX owners,
  instance/profile, golden bytes, frame size, peer counters, signed
  messages, partial frames, acknowledgements and Finish/Lost shutdown.
  Require nonempty replay traffic, all native observations and no errors.
  The two modes accept disjoint routes. Nesting wrappers overwrites the
  same keys. Separate static bindings avoid an order-sensitive multiplexer.
* Independently supply `tests/eventrelay/loopback.py`'s
  `NOKO_RELAY_FIXTURE_ROOT`, `_PORT` and `_CA` for ordinary transport.
  Keep the exact attempt Counter including INVALID_FRAMES, nonce checks,
  stock reconnect, deadline, cancellation and signed reopen. This peer
  cannot serve Inbox or the chat origin relay. Keep all dedicated 180-second
  wrapper bounds. Factor peer lifetimes only where required, with distinct
  ephemeral loopback listeners, readiness, checked shutdown and joins.
* The four unconditional `events_chat_darwin_test.odin` entries consume
  per-process stdin frames and `CHAT_INPUT_CA/PORT/EXIT`. Use separate
  private homes, registered workflows, grants, projects, rewound private
  stdin files and actual peers from `tests/events_emit_serve`.
  For primary use `chat_inputs.py`'s successful serve mode, limit four,
  at least four dials, provider request and receipt checks. For origin
  chat use the bounded successful overlap case in `event_origins.py`
  with its own Box, credential, limit one and replies off. Keep dedicated
  refusals, zero-dial checks and reply journeys. For stream and reopen
  use `relay_resume`'s real RelayPeer and credentials. Stream needs two
  dials, a gap and two settled identities. Reopen needs one dial, no gap,
  the exact prior receipt prefix and checkpoint, then one fresh third
  identity. Check drain and unchanged history. **Reopen cannot depend on
  stream running first.** It needs an independently prepared production
  predecessor in a separate Box, using the same stream operation and
  validating both settlements before use. The current producer runs two
  selected processes in sequence. A reviewed way to seed that predecessor
  without a second counted test or fabricated state is still required.
* `delegate_send_reports_incomplete_jsonl_through_launch` requires
  `tests/completion_output/send.py`'s private World, cwd, HOME, executable
  under agent home, generated model value and `NOKO_TEST_SEND_` keys
  CUT, ROOT, EXEC, AGENT_HOME and MODEL. For example use routing-prefix,
  the real offline Agent, observe Running then release, check the 19-byte
  accepted.stdout prefix, incomplete diagnostic, single launch, settlement,
  control comparison and reopen. Keep all dedicated cuts and their own
  child signal targets. Never signal the aggregate runner to simulate a cut.
  Do not write relative outputs in the checkout. Preserve unrelated
  harness-only defaults such as service child, calendar and drive and
  their separate integration gates.

The four event and one send tests currently have **mandatory** inputs
even without the missing defines. Their producers own private processes
and inspect separate stdout and stderr. Preserve those observations with
case-local capture and independent runner logging, or leave integration
blocked. `odin test` from the checkout with one inherited stdin and a
merged log cannot by itself provide these scopes. If a private runtime
cwd requires separating compilation, review the established
`odin build -build-mode:test` plus one unfiltered invocation precedent
in `tests/native_tests.py` first. Preserve all flags, build failure and
the complete single runner log. No inner selected test as a proxy for
a counted body. Keep direct `odin test` wherever feasible.

Signal interception is a concrete hazard. Events serve installs INT and
TERM handlers and can ignore PIPE. The refusing-server test saves INT
and TERM locally. JSONL launch ignores PIPE and `flowrun.darwin_arm`
takes INT, TERM and HUP. Disarm restores defaults, losing prior runner
handlers. Preserve the actual incoming dispositions and masks around
each affected operation, including failed arm. Leave Matrix's default
lane and separate unblocked SIGPIPE death control intact. Check stop flags,
hook pointers, descriptors, cwd, environment and worker quiescence across
orders. The owner must observe cancellation independently even if the
child intercepts a signal and exits zero. On timeout, signal, partial
startup or failed child, fail closed, stop and reap owned children,
wake and join peers, close sockets and files, preserve logs and verify
no surviving writers. A wrapper timeout killing only the compiler is
insufficient.

## Approval and acceptance

The extraction alone needs ordinary harness controls. Before implementing
any new cross-process coordination, stateful fixture lifecycle, recovery
or ordering protocol, obtain independent design approval and have the
coordinator model the actual transitions and invariants in Quint, simulate,
check and replay against the implementation with negative controls.
Require exclusive case ownership, no use before readiness or after release,
no stale predecessor, no next case after failed restoration and no success
with outstanding work. Prefer existing synchronous scopes. No new exact
algorithm is proposed. A new verified calculation would need its Lean
statement and proof first. Keep existing models and proofs unchanged.

For later integration the coordinator should record the clean parent and
candidate, exact argv, mode, input descriptors, final exits and complete
log paths. Establish the real baseline even if it fails before a summary.
Exercise reversed and interleaved case orders in separate diagnostic
runs, including reopen first, expiry after replay, history before and
after standard replay, and media after send. Reject missing, substituted,
duplicate or skipped names, stale or changed products, swapped peers,
bad frames, lost control, missing markers, leaked synthetic secrets,
interrupted setup, stuck children and failed cleanup. Check per-test
Running to Successful intervals for the exact ordered inventory, replay
and history lines with no mixed or mutant markers. Preserve the stricter
single-test `history_log` verdict in its own lane. Never splice logs.

Require all six real tasks through their remaining consumers, dependency
checks, CLI builds, proofs, witnesses, replay, mutants and process suites,
plus unchanged Inbox, social, event, send, key, media, desk, browser and
signal controls. Retain check modes, Odin checks and safety, applicable
sanitizers and final integration suite under coordinator ownership.
No compilation, tests, formal execution or runtime verdicts in this review.
