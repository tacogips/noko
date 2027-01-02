# R2-F2 · Explicit root result export

First design. Implementation requires explicit approval from read-only design review.

## Observable contract

Accept only `noko session result ID --store ROOT` with the existing canonical
ID and root rules. Reject extra arguments including output options before IO.
Exit 2 for usage. Exit 1 for unavailable or invalid results and resource or
output failures. Use fixed stderr messages for usage, unavailable result and
write failure. Never echo arguments, paths, payloads, refs or underlying errors.

Exit 0 only after stdout accepts the entire verified byte slice. Emit nothing
else on either stream. Preserve byte order, whitespace and embedded or trailing
line breaks. Do no decoding, formatting or newline insertion. Every failure
before output leaves stdout empty. Handle short writes and broken pipes.
A failing output device may already have accepted a verified prefix.

Authorization requires all of the following for one selected image.

1. The requested ID, private store, host, binding, policy, receipt and header agree.
2. The selected committed head matches the receipt in identity, revision,
   chain digest and full terminal value. Replay reaches that same head.
3. The replayed root succeeded. Its exact bytes fit `fr.MAX_JOINED_BYTES`
   (196633). Their byte count and independently computed SHA-256 equal the
   receipt's declared sink Ref. The chain digest is a separate check.
4. All final binding checks pass before the first output call.

Keep authorization separate from length. An explicitly committed empty value
would require success, presence and SHA-256 of the empty slice. It would exit
0 without writing. Today `runstore/image.odin` rejects every zero-size success
and `runhost/result.odin` rejects empty agent blobs. A zero Ref, forged empty
Ref or absent terminal therefore fails closed on disk. Exercise authorized
empty output at the decision and writer boundary only. Preserve the codec.

## Ownership and read path

Keep the existing `odin/cmd/noko` session route. Add one branch in
`runhost/session_darwin.odin` and one explicit export entry in `odin/operator`
with matching discovery coverage. Keep status text and JSON, defaults,
GraphQL, events, diff, driver selection and all mutation paths unchanged.
No implicit export or payload logging.

* Put the pure release decision in a small Odin package under `odin` that
  replay can import without Darwin, provider or CLI dependencies. Take typed
  evidence and a borrowed byte slice. Compute the actual length and digest
  there. Return a denial or authorized length, including zero. Keep the
  single stdout writer and native orchestration in new runhost files.
* Extract the pinned scope of `session_read_darwin.odin` for both reads.
  Retain `walk_root`, host and file checks, canonical decoding, exact binding
  bytes, both run IDs, policy recomputation and full summary comparison.
  Status keeps its metadata-only path. Never close and reopen by path between
  confirmation and selection.
* Read the private frozen source under the pinned host within
  `fr.MAX_INPUT_BYTES`. Match the definition digest and use `fr.plan_compile`
  as in `runhost/execute.odin`. Never consult the original workflow or grants
  on disk outside the store.
* Add a read-only committed replay entry in `odin/runstore`. Share the
  descriptor lifetime and checks of `committed_darwin.odin` with sync disabled.
  Use private `replay_stream` on that selected fd with the expected header,
  receipt checkpoint, bound plan and two distinct workspaces. Require the
  exact final revision and digest even when the checkpoint is a valid prefix.
  Keep stream validation, seal reread, `rs.rebuild` and final named journal
  checks. No owner acquisition, private parser or changes to ordinary rebuild.
* Supply production `result_reader` with the pinned host, device and identity.
  Replay validates every required successful agent key, attempt, Ref, EOF,
  hash and text rule. Use `rs.terminal_result` from the rebuilt workspace.
  The verified plan supplies literal, pass and join semantics. Never select
  by file enumeration, last completion, matching digest alone or original
  source text. A child or orphan cannot authorize output.
* Stage the borrowed result in private bounded storage while pins are live.
  Recheck source and result file bindings against their opened identities
  and verified contents before release. Share private file validation with
  the existing reader. Retain bounded identity evidence for required reads
  and deny on overflow. Run `session_read_final_check` and store final checks
  after staging. Discard the candidate on any later failure. Only the caller
  after successful return may write. This validates a snapshot under existing
  immutable store assumptions. It cannot prevent changes after the last check.
  The source descriptor is held from its first verified read to the final
  check. Result files are checked again by name and content; their identities
  are not yet compared with the first reads.

Runhost owns the plan, buffers and workspaces. Check bounds before narrowing
or slicing. Defer explicit wiping of private scratch and output, allocator
release, plan release and fd closure on every exit. Borrow callbacks only
within the pinned call. Expose no descriptor or workspace through the CLI.
Allow only read operations on the store. No locks, sync, creation, publication,
repair, cleanup of store entries, launch, provider or app calls.

## Acceptance evidence

Run fresh real CLI processes in debug and `-o:speed`. Seed private synthetic
stores with production writers and the existing runhost offline driver.
End the creator before export. Reopen twice. Capture bytes privately and
compare directly and against the independently parsed status sink size and
SHA-256. Never print captured data on assertion failure.

* Cover a literal with escapes and multibyte text, an agent, pass through,
  and an ordered join larger than 4096 bytes with reversed worker completion.
  Change the original file. Include a valid unrelated blob. Verify exact
  binary stdout including controls allowed by the plan. Exercise arbitrary
  octets including NUL and invalid UTF-8 directly through the byte writer.
  Reject invalid agent text under the existing 4096-byte rule.
* Test missing, active, failed, cancelled and stale sessions, a newer sealed
  head beyond the receipt, wrong ID, foreign binding, altered policy, source,
  receipt, frame and seal. Include structurally valid but unreplayable history.
  Test missing, truncated, extended, same-length corrupted and substituted
  agent files, wrong attempt, links and unsafe metadata. Inject wrong uid
  through metadata tests without changing system ownership. Vary declared
  length and hash separately with otherwise matching evidence.
* Use deterministic barriers after staging to replace a binding, receipt,
  source, blob or selected journal. Require denial and zero writer calls.
  Exercise allocation failure at each owner, repeated release paths, bounds,
  short writes and closed pipes. Check leaks with tracked allocation and fd
  counts. Assert fixed errors and absence of synthetic canaries.
* Compare recursive names, identities, modes, ownership, link counts, sizes,
  modification times and content hashes before and after every stable case.
  Account separately for fixture changes at barriers. Audit the production
  call path and count forbidden effects including transient writes, sync,
  lock and launch attempts. Check unchanged status and default goldens.

## Proof and integration gates

Prove a runnable Lean release theorem over evidence, declared Ref, candidate
bytes and an abstract digest. Release implies confirmed exact head, successful
root, presence, bound, equal length and digest and final validation. Prove
denial emits nothing, authorized empty differs from denial, and every modeled
read step preserves the store. Include positive vectors to exclude constant
denial. No admits or new axioms. Native IO, hash implementation and evidence
collection remain separate test obligations.

Model init, pin, confirm, replay, stage, invalidate, finish and emit in Quint.
Check unchanged store, zero forbidden effects and no premature emission.
Record operations and inputs. Require deterministic witnesses for literal,
agent, empty decision, stale head, child substitution, digest mismatch and
late denial. Replay seeded and directed traces from an external Odin consumer
through production decisions using only inputs. Compare phase, authorization,
count, emitted bytes and effects at init and every step. Require targeted
mutants dropping digest, root, final check or read-only guards to diverge
on named witnesses. A compilation failure does not count. Retain seed and
trace path. Minimize real failures and keep regression traces under tests.

Add `verify:root-result` to `mise.toml` and the test aggregate. Include Lean,
Quint, replay, mutants, checked ownership, both CLI builds and external
public import tests. Check transitive imports with the package design helper
and negative private access probes. Keep runstore independent of runhost
and the pure decision independent of IO. Preserve all existing gates and pins.

Use pinned tools only. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before changing HOME. Create `mktemp -d "$root/run.XXXXXXXX"` for isolated
HOME, TMPDIR, TMP, TEMP and fixtures. Clean only that run. Separate builds,
traces and retained logs under scoped `.raven` paths. No personal data,
live credentials, external services, network, GUI or user workspaces.
Missing prerequisites, witnesses or incomplete logs fail the gate.

After approval and implementation the verification node owns
`git diff --check HEAD` and
`mise run --jobs 1 verify:root-result ::: verify:discovery`.
Record each final exit status and complete log path. The coordinator runs
`mise run test` on integration. Merge only the result dispatch, discovery
entry and aggregate dependency alongside other lanes. Leave dependency
gitlinks and unrelated commands untouched.

## Implementation notes

Status. Sources and tests are written. Nothing here is claimed as passing until
the verification node reports exit statuses and log paths.

Files.

* `odin/rootresult` holds the pure decision and the single writer contract.
* `odin/runstore/committed_replay_darwin.odin` is the read-only replay entry.
  It takes no owner, lock or sync.
* `odin/runhost/root_result_darwin.odin` pins, stages, rechecks and emits.
  `session_darwin.odin` gains one dispatch line.
* `odin/operator` gains `noko.session.result` at ordinal 71 in a new export group.
  Existing ordinals and sections are unchanged.
* `tests/root_result` holds the Quint model, the Lean theorem, the ITF replay
  and native tests, mutants, fixture preparation, the CLI check and two
  import probes.
* `mise.toml` gains `verify:root-result` and lists it in the test aggregate.

Known gaps against the design. They stay open.

* A newer sealed head beyond the receipt and reversed worker completion are
  not seeded by the CLI check. Replay of both is covered by existing runstore
  tests.
* Wrong ownership is not injected. The shared metadata checks are reused as is.
* The late replacement seam is a public variable in runhost for the native
  tests. It is nil in production.
