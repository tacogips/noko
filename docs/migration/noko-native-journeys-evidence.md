# Isolated native journey evidence

First design. Implementation waits for explicit approval from read-only design review.

## Scope and invariant

Keep `tests/native_parity/run.py OUTPUT_DIRECTORY CASE [CASE ...]` as the entry point.
Keep the empty directory requirement, case spelling, JSON and log filenames and existing evidence fields.
Leave all 449 inventory lines unchanged. Only the eleven IDs below can pass.
They name current native journeys. They make no claim of literal legacy command, output or backend equivalence.

For each mode and nonempty selection, success requires exactly one completed real journey per requested ID and no other results.
Each journey must pass every specified action on fresh fixtures in isolation.
An expected refusal counts only when the right operation fails for the intended reason and its state checks pass.
Reject invalid or duplicate requests before dispatch. Report unsupported IDs by name and return nonzero without success evidence for them.
Missing prerequisites, timeouts, cleanup failures and incomplete evidence fail the gate.

Keep plain Python modules under `tests/native_parity` for builds and process ownership, HTTP, durable fixture decoding, grouped surface checks and independent evidence verification.
Use only the standard library. Keep dispatch separate from the verifier's explicit case and action contract.
The only other implementation edit is `verify:native-journeys` and its addition to `tasks.test.depends` in `mise.toml`.
Leave Odin, operator registration, dependencies, proofs and other gates intact.

## Private execution

Use pinned mise tools and the existing Raven builds runner. Require `noko:raven`, `build:hako-sqlite` and `build:http-tls` without invoking `build:noko`.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before any HOME change.
For standalone isolation use `mktemp -d "$root/run.XXXXXXXX"`. Set TMPDIR, TMP and TEMP to the private run.
Separate per-mode binaries, scratch and evidence under the owned run. Keep retained verification artifacts under `.raven`.
Remove only owned scratch on exit. Preserve caller output and complete sanitized logs.

Build once per mode with `-debug -o:none` and `-o:speed`.
Use the current `build:noko` vendored inputs and full production `-vet -vet-packages` list for the normal CLI.
Build `odin/runhost/tests/driver` separately with vet and `-define:RUNHOST_DRIVER=true` only on the driver.
Share this private pair across selections in that mode. Standalone calls build privately when no pair is supplied.
Never require, replace, restore or stage through either release path.
Check every compiler output argument before launch. Reject destinations outside the fresh private directory.
Exercise successful builds and a forced failed build with the same destination checks.
Check absence or unchanged identity, timestamps and contents of `.raven/bin/noko`, `.raven/bin/runhost-driver` and `bin/runhost-driver` across both paths.
Never reproduce the old overwrite on a real release file.

Use private working directories, 0700 stores, 0600 files and an allowlisted child environment.
Copy fixture bytes before use. No provider, user configuration, real credentials, UI or external traffic.
Use literal and pass nodes only, except for the parked question fixture below.
Bound process waits, stop detection, reads, replies and cleanup. Close descriptors and sockets in finally blocks.
Kill and reap stuck children including stopped drivers. Require normal completion on success.

### Parked question fixture

A durable question needs an agent fanout worker and a launch grant. Only `GraphQl.session.stop` uses this exception.
Follow `tests/graphql_control/check.py`. Use items `left` and `right`, concurrency 1 and a boolean question on item 1.
The only scripted program is a private copy of the offline `odin/flowrun/tests/claude_fixture.py`.
Give the copy the pinned interpreter as its absolute shebang. Script its replies in a private home.
Pass `--authorize-launch --claude PATH --workdir DIR --home DIR` to the parking run.
All three paths are resolved absolute paths inside the owned run. Omit `--model`.
Require exactly one launch with prompt `left` in the fixture log after parking.
Require that log to stay unchanged through every refused control, the cancellation and the stale replay.
Cancellation receives no grant. Any other agent workflow or launched executable fails the journey.

## Journal regression

Follow `odin/runhost/{pure,binding_plan,admit_pin_darwin,session_read_darwin}.odin`.
Compute expectations in Python before reading status. Check envelope sizes, hashes and the sealed head independently.
For unchanged fanout bytes let revision be SHA256 of the file and instance be SHA256 of ASCII `noko-instance-1`, revision and four zero bytes concatenated.
Require ordinary `NOKOPLN1` and compare the private 32-byte instance pin with that value.
Hash raw bytes throughout. Encode only final display digests as lowercase hex.

Compute base as SHA256 of the following concatenation in order, as `policy_digest` does.

* ASCII `noko-local-v1/runhost-2/node-access/stated-or-default` for records created
  now. Records created before `agentSandbox` use
  `noko-local-v1/runhost-1/claude-code/deny-all/no-tools` and stay locked.
* The 32-byte grant fingerprint
* Recorded 16-byte boot ID and little-endian u32 limit 256
* Little-endian u64 journal start time, deadline 300000 and stall 0

Derive the grant fingerprint from `grant_fingerprint` in `odin/runhost/pure.odin`.
Without a launch grant it is SHA256 of the single byte `0x00`. The fanout journal fixture uses this form.
With a launch grant it is SHA256 of byte `0x01` followed by executable, working directory, home and model in order.
Prefix each field with its byte length as little-endian u32. The omitted model contributes four zero bytes and no data.
Use the exact path bytes passed on the command line. The parked question fixture uses this form.

Only ordinary `NOKOHST1` uses base directly.
In `GraphQl.session.stop` require that binding magic and compare the `session status` policy with the granted base.
Require the no-grant base to differ. A question run has no instance pin.
For `NOKOPLN1` hash ASCII `noko-durable-plan-1`, magic, revision, instance and base in order.
Reject unexpected magic. Show the old base-only oracle disagrees on the real typed run.

Use the stopped revision-one fixture for a decisive positive control.
Change only source whitespace to derive a second definition and pin. Recompute policy with the same boot and timing.
Re-encode the alternate header, header digest, binding checksum, embedded binding, matching journal header and seal, receipt chain and receipt checksum.
Require real `session status` to accept this pair with the alternate pin and exact projected identity.
Then restore the original committed journal and its chain value in the receipt and reseal the receipt.
Keep the accepted alternate binding and pin byte-identical. Require read-only rejection with exit 1.
This isolates header disagreement from an invalid policy, missing pin or stale head.
Restore and confirm the original before continuing the driver.
Retain the completed-run alternate case too. Update both definition and policy in the terminal and decisive identities as well as the embedded binding and all checksums.
Keep malformed binding and stale policy as separate refusals.

## Acceptance matrix

Compare CLI exit, exact stdout bytes and stderr separately. Require clean stderr on success.
Pin diagnostics from shipped code. Usage exits 2 and data errors exit 1 with empty stdout.
For durable reads and refused controls compare all relative paths, inodes, nanosecond mtimes and file bytes before and after each attempt.
For SQLite compare logical rows, receipts and published values across reopen.

* `Cli.workflow.run` checks fanout items as compact JSON plus LF, step limit 3, malformed JSON and missing entry.
* `Cli.workflow.validate` checks strict `--file` revision, instance and maxIssues 256, exact syntax and graph diagnostics with offsets and missing flag usage.
* `Cli.session.status` retains every existing action. Check live and completed heads, exact JSON including decisive key and sink size and hash, text, absent sources, locked read versus busy workflow status, unknown ID and usage. Keep the valid changed-limit header, stale, missing, malformed and wrong-head receipts, absent journal, binding cases above and damaged header and frame chain.
* `Cli.workflow.inspect` checks plain and strict versioned fanout. Require the validation fields plus entryStep 0, nodeCount 2, stepCount 3, dependencyCount 2 and diagnosticCount 0 in compact output. Test strict syntax, missing entry, bad flag and missing operand.
* `Cli.session.logs` exercises `session events`. Decode committed frames independently as in `tests/session_events/check.py`. Exclude the revision-one header. Check exact redacted revision, kind, serial, attempt, outcome and cause, sessionId, headRevision, nextAfter and hasMore. Walk limit-one pages without gaps or repeats through an empty head page. Check default and multirow pages, limit 0 and 65, after 4097, absent run and corrupt journal.
* `Cli.session.export` exercises `session result`. Require exactly `["left","right"]` without LF. Check missing run, damaged result evidence and bad arguments.
* `Cli.memory.save` exercises scoped `memory put`, `get`, `update` and `history`. Put alpha at expected 0 with delivery d1 and update to beta at 1 with d2. Check raw reads and exact LF-terminated tab rows of version, parent, live and independently hashed payload. Check newest first and bounded history. Replay d1 idempotently. Reject a fresh stale write with conflict and verify unchanged head and history. Check usage.

For each HTTP attempt launch a fresh real `workflow serve` with `--once`.
Pipe a synthetic 64-character lowercase hex bearer plus LF on stdin. Never log it, request headers or unsanitized exceptions.
Validate the announced `http://127.0.0.1:PORT/graphql` before connecting directly.
POST JSON with exact Host including port. Check HTTP status, response shape, data or specific error, child exit and streams.
Test missing and wrong bearer and wrong Host on each mount. Require no protected data or effects.

* `Cli.serve.graphql` uses `--once FILE`. Query all eight metadata fields against the independent inspect fixture values. Reject an unknown field.
* `GraphQl.session.status` uses `--runtime ID --store ROOT --once`. Check sessionStatus ID, revision and terminal cause against the sealed successful fixture and fresh CLI status. Require HTTP 200 with null data and RESOLVER for missing and damaged receipts. Reject mutation and multiple aliases.
* `GraphQl.session.stop` uses `--control ID --store ROOT --once --allow cancel --if-revision R`. Park with the parked question fixture above. Check its policy. Confirm the pending question and current revision. Reject stale launch and request revisions, unmounted resume and transport refusals before cancellation. Reopen after each and require the same pending state. Check usage before token input or listener announcement. Send `mutation { workflowCancel(ifRevision: "R") }` with actual R. Require an advanced decimal revision matching fresh session status and cause `cancelled`. Reject stale replay without change.
* `GraphQl.workflow.list` uses `--catalog --once --read`. Pass private config, store and project directory descriptors via `NOKO_CATALOG_{CONFIG,STORE,PROJECT}_FD` as in `odin/catalog/check_server.py`. Initialize and import demo with a synthetic 32-hex request and reason. Parse `catalogList(limit: 25) { bytes }` as nested JSON. Require exactly the imported live entry and first snapshot, and equality with CLI list. Deny ungranted source export and verify unchanged catalog.

## Proof and integration

Check exact selection by comparing multiplicities before indexing. Require distinct nonempty actions in prescribed order, independently derived expected values and actual observations from completed calls.
Verify case, backend, mode association, pass flag, exit, nonempty log and every action outcome against the independent contract.
Reject duplicate JSON keys, missing, empty, extra, repeated, mislabeled, failed or no-op evidence even with a true pass flag.
Exercise each defect by mutating private copies of real evidence. Require rejection of each mutant.
Run all eleven together and each alone in both modes with fresh outputs.
Run the real entry point for `Cli.auth.invite` and require exit 1, the unsupported diagnostic and no passing record.
Check duplicate selection and mixed supported and unsupported input too.

These are Python harness checks. No Odin decision, ownership rule, state machine or public import changes.
Existing Lean, Quint, replay, memory and boundary gates remain in the aggregate.
Any needed Odin edit reopens design review and requires its own proof and boundary plan.

After approval and implementation the verification node runs `git diff --check HEAD` and `mise run --jobs 1 verify:native-journeys` once in the foreground.
Record final exit statuses and complete log paths. An incomplete run stays open.
The coordinator runs `mise run test` on integrated sources and owns operator registration and general documentation.
