# Reading completed pre-plan profile runs

First design only. Implementation requires explicit approval from read-only design review.

## Compatibility decision

The pinned writer at `e2d16fb06f3cf04b08085436fd4f5672f406fa23` sealed
Claude Code medium with `claude-sonnet-5-5`. The reported four failures in
`case_legacy` concern status, terminal resume, stray pin status and restored
status. Strict `profile_open` rejects the catalog before journal replay.
Merely accepting it there would expose recovery and receipt repair.

Amend `noko-sonnet-profile.md` during implementation. Replace its inspection-only
limit with one additional observation rule. Keep its entire active policy,
inspection snapshot and proofs. The fixed default remains 5.6. Reuse
`PROFILE_HISTORICAL_CLAUDE_MODEL`. Add no production model literal.

The regression uses these workflow commands with synthetic absolute paths.

```sh
noko workflow run --store "$store" --run-id 1 --authorize-launch --workdir "$wd" --default-profile claude --profile claude "$exe" "$private" "$file"
noko workflow status --store "$store" --run-id 1
noko workflow resume --store "$store" --run-id 1 --authorize-launch --workdir "$wd" --default-profile claude --profile claude "$exe" "$private"
```

Only the old writer runs the first command. Preserve normal parsing and
typed validation. Terminal resume also works without grant flags. Supplied
flags confer no authority. Neither read needs a provider, executable hash,
private provider root or live grant. Never infer a model from a fingerprint.

## Decision and ownership

Keep one private, allocation-free decision in `odin/runhost`. Its inputs
describe the caller, operation, verified binding class and version, sealed
catalog class, integrity, terminal agreement and exact receipt. Its only
historical outcomes are refusal and a final view.

* Admit a historical view iff the caller is unguarded workflow CLI status
  or resume, the binding is native `NOKOHST3` with kind Profile and version
  Legacy, the approved historical slot is present, and every check below
  succeeds. Require a rebuilt terminal cause other than None. A structural
  summary alone never suffices.
* Keep the ordinary path for current catalogs and all other protocols.
  Invalid bytes fail closed. Never retry a failed plan open as legacy.
  `binding_is_v3` also matches `NOKOPLN3`. Check both axes explicitly.
  Ignore any legacy `instance` without opening it. Preserve mandatory plan pins.
* Pass CLI origin privately from `process_main` through `execute_with` to
  `execute_reopen`. Keep public `execute`, `status_snapshot` and guarded
  control strict. No request flag or public historical capability.
  Preserve `profile_manifest_decode`, `profile_open` including gitfinal,
  `model_operation` inspect versus set, session receipt reads, rerun parent
  verification, derived, review, window and monitored routes.
* No historical authority for set, exact retry, rerun, continue, cancel,
  control, pending waits, safety stops, crash repair or any live resume.
  This holds for every selection, unused slot and fingerprint, even one
  calculated for 5.6. Keep whole-catalog current grant checks. A sealed
  fingerprint is opaque during observation. Its grant inputs are unavailable.

## Checked read

1. Keep private root, host, device, file and owner checks. Store acquisition
   can create `owner.lock`. Use an existing-only acquisition for candidate
   reads. Share the runstore lock implementation with creation disabled.
   If the lock is absent, classify read-only before allowing ordinary creation
   for unrelated records. Refuse historical or indeterminate candidates.
   Revalidate under ownership. Never authorize observation from a preliminary
   read. Keep existing busy semantics. Audit `cancel_busy` separately.
   It can place a marker before normal reopen. Require strict profile
   validation before that write for profile bindings.
2. Keep `verify_binding_any`, exact size, seal, policy, boot and run identity.
   For eligible native profiles classify the original private manifest once
   with the shared bounded parser. Require the original framed commitment,
   digest, exact end, sorted unique catalog, member default and every tuple.
   Only the existing inspection marker for Claude Code medium may differ.
   Share strict installation for current bytes. Keep historical evidence
   local to the read. Never populate session launch manifests, grant arrays,
   active flags or model resolution from it. Never re-encode or upgrade it.
3. Keep progress mode, manifest and evidence checks, owner inspect, source
   hash, legacy admission, stored limit, plan recheck and agent mask.
   Rebuild the selected journal with the ordinary result reader. Validate
   results and require header, identity, revision, digest and full terminal
   agreement across inspect, replay and committed history. Reject live heads
   before the normal status, recovery or grant branches.
4. Require the permanent model lock. Under the short lock share the read
   checks from `model_load` with an explicit catalog and local history.
   Validate `NOKOPHS1`, identity, masks, targets, revisions and every anchor
   against `st.committed` and `observe_model`. Reject overflow or unmatched
   anchors. Recheck lock, manifest and history bindings and bytes before
   publication. No history installation or rewrite.
5. Both commands require the existing private receipt. Use `receipt_view`
   and `encode_receipt` with exact binding bytes, run ID, stamp revision,
   chain and terminal. Require `observe_receipt`, byte equality and
   `revalidate_receipt` with the held descriptor. Recheck owner, selected
   head, root, host, binding and source. Reject even a repairable ancestor.
   Return through `fill_view` and normal rendering before `ensure_receipt`.
   Never enter publication, staging, cleanup of pending data, recovery,
   pool creation, dispatch or journal mutation.

Preserve each command's original exit and stdout bytes without plan fields.
On historical failure use existing bounded errors and nonzero exit. Suppress
structural fallback and partial views. Keep usage errors unchanged. Borrow
catalog and plan views only under their owners. Defer unlock, descriptor
close, owner release, buffer clearing and allocator-matched cleanup on every
exit, including failed allocation. Keep modelswitch and adapter imports intact.

## Acceptance and proof

* Preserve the pinned writer, matrix, fixtures, validators and every existing
  assertion. Keep `durable_plan_check.py`, `check.py`, `sources.py` and
  `authority_replay_check.py` unchanged. Add independent cases under
  `tests/launch_profiles`. Use genuine pre-plan output for the integration
  oracle. For local coverage use a separate scratch writer with the existing
  earlier tuple edits and legacy creation selected before policy derivation.
  Assert native magic, absent pin, matching policy, journal, results,
  history and receipt. Never patch the pinned writer. Changing magic
  alone is a negative case. Compare both commands byte for byte against
  their respective earlier outputs twice, with and without a stray pin,
  then hide providers. Cover restoration and non-default run IDs.
* Independently damage binding, commitment, tuple, lock, source, journal,
  result, history mask and older anchor. Reseal outer checks where needed.
  Exercise missing, truncated, linked, stale valid, divergent, wrong-run
  and wrong-terminal receipts. Include a terminal journal cut before receipt
  publication. Compare complete inventories, bytes, inodes and modification
  times across success and refusal. Trap attempted receipt publication in
  a scratch build even on exact matches. Require zero starts and markers.
* Retain interrupted mixed cases 61–64 including crossed fingerprints and
  unused Claude. Add actual native legacy live, pending and safety-only
  refusals, guarded and busy cancellation, set and retry, completed plan
  refusal and relabel refusal. Exercise current 5.6 dispatch, legitimate
  receipt repair and ordinary, two-model and other profile controls.
* Run an executable Lean decision and theorem via Raven alongside
  `Modelswitch.lean`. Prove the historical view equivalence above, zero
  mutation and launch permission for every historical input, and equality
  with the prior decision outside the exception. Exhibit a reachable view
  and current launch. No admits or new axioms. Native tests establish the
  evidence predicates and actual IO.
* Add independent Quint init, operation, inputs and observables. Include
  deterministic Rust `_run` witnesses for both reads and each refused
  boundary. Run Raven check and `safe 1000 60 12345`. Replay from a separate
  consumer through production CLI decisions on mapped synthetic stores.
  Compare outcome, bytes, launches and writes at init and every step.
  Require specific divergences for compiled scratch mutants admitting plan
  or live records, skipping history, repairing receipts or granting authority.
  Missing fixtures, build failures and crashes never count as detection.
* Add only test hooks to `test:launch-profiles` in `mise.toml`, already in
  `test`. Retain existing counts, proofs, replay and dependency probes.
  Check external imports and require private evidence access to fail for
  visibility. Run checked single-thread Odin tests with fatal bad memory,
  allocation failure and release cases. Exercise real CLI and driver in
  debug and `-o:speed`. Check runstore ownership tests if changed.

Use pinned mise tools and bounded offline fakes. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for private TMPDIR, TMP and TEMP. Isolate
synthetic HOME, stores, workdirs and recordings there. Separate Raven builds
and traces under `.raven`. Clean only owned scratch. No user data, secrets,
live providers, UI, network or services. Missing prerequisites fail closed.

Verification owns one foreground pass. Run both prescribed Git checks,
the serial Raven, HTTP TLS and Hako SQLite prerequisites, then the supplied
exact pinned `case_legacy` invocation before
`mise run --jobs 1 verify:durable-plan ::: test:launch-profiles`.
Record final status and complete log path per command. Incomplete evidence
leaves the gate open. The coordinator runs `mise run test` after integration.
This design reports no verification results.
