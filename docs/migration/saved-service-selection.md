# AUTH-05 · Select a managed runtime by profile

Design for independent review on ab1602a0fd3c20bf2386545979d1af264b4a4f30.
The managed-key-inventory dependency is present, including list at index
151. This revision answers both P1 findings in .raven/completion/design-review.json
at 4d26e676910a4f4eb2542e9edd8ec19ea9e48ca7. Only this design changed
since the reproduction, so its inputs still match. Keep vendor/raven at
15dfed5a8bc4a1f932357a1de2b3c5ca445a7133. No dependency repair.

## Reproduction and verdict

With ODIN_CHECK_RELEASE unset, ran
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/selection-build.json build:noko-check`.
Exit 0, build only, zero acceptance checks. Complete log
`.raven/checks.mfvy7ezh/builds.log`. Paths here are relative to this checkout.
The foreground offline fixture via `mise exec -- python -B -` exited **1**
on the missing client assertion. Complete log
`.raven/completion/selection-probe.log`. No service secret was logged.

Reproduce with .raven/check/noko, resolving scripts/odin_paths.py first.
Use a new run.XXXXXXXX there as cwd and all temp variables, 0700 private
home, profile P, P/credentials, keys and runs, minimal PATH, closed stdin
and 20 s child bounds. Use the literal demo in tests/service_keys/check.py:65–70,
workflow run --store RUNS --run-id 7 FILE, issue a generation 2 session.status
key for a fresh 16-byte instance I with TTL 300 to P/credentials/R (random
16-byte lowercase hex name), then start workflow serve --managed runtime 7
--store RUNS with the same keys, instance, generation and scope. Read its
announced URL U. Both setup commands exited 0. The authenticated POST below
returned 200, sessionId "7", revision "4", terminal cause "succeeded".
Run each following tail after `serve client` in a fresh process.

```text
status --profile-dir P --endpoint U --instance I --generation 2 --ref R --run-id 7
save --profile-dir P a --endpoint U --instance I --generation 2 --ref R --run-id 7
list --profile-dir P
use --profile-dir P a
status --profile-dir P --remote a
```

All five exited 2 with zero stdout and exactly
`noko serve: error: unknown serve command` on stderr. The fixture killed
and reaped the owned listener (-9) and removed its scratch. Repeat the
same tails after successful enrollment for the positive regression.
With just the raw key as in this baseline, status and save must instead
fail closed with an unenrolled reference. Unknown-command rejection cannot
establish that distinction. No race, ledger or discovery failure inferred
from the probe.

* Product gap for all five. odin/cmd/noko/main.odin:401–403 already routes
  serve. odin/webcli/webcli_darwin.odin:179–194 rejects client at 186,
  rejects operands on existing probes at 192 and :688–700 has only host,
  help and probe. :670–682 and odin/webhost/graphql_probe_darwin.odin:73–109
  consume one HOME record, one probe bearer and a port-specific probe reply.
  No owner, name, durable choice or late-result check. The explicit URL
  in odin/cmd/noko/task_takeover_darwin.odin:29–43,65–85 belongs to another
  operation. odin/cliargs/cliargs.odin:167–182,383 validates names only.
  Keep these behaviors. Add a separate exact client branch below.
* Enrollment and late publication are missing client obligations.
  odin/webhost/device_darwin.odin:63–76,213–229 and
  odin/webdevice/local/store_darwin.odin:499–526 already collect once.
  odin/cmd/noko/managed_serve_darwin.odin:174–205,278–316,318–363 and
  odin/servicekeys/local/listener_darwin.odin:91–145 authorize a request
  at the server. An earlier successful dispatch says nothing about a
  later switch or revoke. Neither protocol needs weakening or replacement.
* Coverage gap. tests/local_web/cli.py:644–722 checks local state and
  framing. tests/web_auth_device/check.py:289–295,336–355 checks collection
  and replay. tests/service_keys/check.py:641–677 uses a Python client.
  All remain valid. None drives the above selection through the executable.
  Preserve tests/web_auth_accounts/e2e.py:193 and
  odin/webauth/local/service_darwin.odin:271–272, including 503 for
  unconfigured login/options with deviceID. No change to AUTH-04.

## Contract and ownership

Implement deferred.tsv:57–59, deferred.md:30, replacements.md:25–29,51,
parity-clients.md:121 and parity-authority.md:7–9,77 for one Darwin
loopback read. Apply D25. Keep both withdrawn POSTs denied before auth.
No pairing grant, forwarding, mesh, worker lease, provider, task takeover,
arbitrary query, remote write or local execution. No implicit selection
from HOME, environment, profile settings, last success or server state.
Ordinary serve, serve graphql and workflow serve retain exact help,
arguments and dispatch. Client restart reopens the selection. A replacement
listener requires explicit fresh approval even at the same address.

In odin/webcli/webcli_darwin.odin dispatch only leading literal client in
process_main after SIGPIPE setup and before host parsing. Preserve the
existing before-snapshot diagnostic. Add client_darwin.odin in webcli
for closed parsing, help, error mapping and output. No new root or fallback.
Use odin/serviceclient for fixed value types and pure selection decisions
(selection.odin), private storage (profile_darwin.odin), peer validation
(peer_darwin.odin), bounded wire exchange (wire_darwin.odin) and orchestration
(client_darwin.odin). This keeps client-only transport and credentials out
of localconfig, operator, cliargs and webhost. Import cliargs for
remote_name_check, core facilities and Darwin system interfaces only as
needed. No runhost, flowapi, command, provider or server-store dependency.
Reuse the descriptor walk pattern at odin/localconfig/fs_darwin.odin:207–231
and deadline pattern at odin/webhost/graphql_probe_darwin.odin:31–57.
Keep helpers private. No edits needed in those packages or main.

Each verb begins `noko serve client VERB --profile-dir P`. P is one
explicit existing owner-private profile directory. Define D as the entire
ordered direct suffix below. Brackets here denote alternatives only.

```text
D = --endpoint U --instance I --generation G --ref R --run-id N
enroll  D --pid PID --auth-origin A --auth-pid APID --user USER
save    NAME D
list
show    NAME
use     NAME
remove  NAME
status  D | --remote NAME | --selected
```

Require exactly one form. NAME follows cliargs, case sensitive. U is
exactly http://127.0.0.1:PORT/graphql and A exactly http://127.0.0.1:PORT
on a separate port. Canonical positive decimals within target ranges,
including u64 G and N, port 1–65535, positive Darwin pids. I and R are
nonzero 32 lowercase hex characters. No path-valued references. Reject
extra, mixed, duplicate, wildcard, all-remotes, terminator, attached or
unknown options, flag operands, unsafe names, invalid identities and
overflow before I/O. Exact family and individual -h or --help work without
HOME or stdin. Exit 2 for usage, 1 for failed operations, 0 for success.
Use stable generic errors and empty stdout on refusal. Distinguish malformed
reference, missing credential, unenrolled, stale selection, missing name,
no selection, denied, unsafe state and unavailable transport. Never print
offending input or remote error bodies. One bounded canonical JSON line on
success. Management reports only public name, selected flag, endpoint,
instance, generation, run ID and view revision as applicable. List sorts
by name. No token, verifier, user, device material or private path.

### Trust and enrollment

The profile owner is the authority for the association of I, G, N, URL,
listener process and separately delivered R. Take these from the trusted
launch of the managed runtime and key issue, never from a response or
a name. The wire has no authenticated instance echo. Require a live
process pin **before** disclosing any credential. For both listeners
capture same effective uid, PID and kernel process start identity at
enrollment. On Darwin use libproc process info and bounded LISTFDS plus
PROC_PIDFDSOCKETINFO to match the connected socket's exact reversed IPv4
four-tuple on an established accepted descriptor of that process. Check
process identity on both sides of inspection. Wait for accept only within
the deadline. Fail closed on unsupported introspection, truncation,
mismatch or disappearance. Send on that same socket only. Repeat for every
connection. Verify this first with a focused real Darwin fixture including
wrong PID and port reuse. A listening port alone is insufficient. Trust
the operator's original pairing of trusted processes and inputs, and
private OS account integrity. No claim of TLS, hostile same-user protection
or general Internet identity. No probing arbitrary origins for a match.

1. Owner already has a managed session.status delivery file, exactly
   nk1_ plus 64 lowercase hex digits and LF, mode 0600 under P/credentials/R.
   Require a fresh reference per binding. Validate before polling. The
   separate mounted web account and device service uses the existing
   device/start, auth devices, auth approve-device flow. Feed enroll
   exactly one deviceID LF deviceSecret LF frame (two 43-byte base64url
   fields) through bounded private stdin, never argv or environment.
   Pin the owner-supplied auth process. POST /api/v1/auth/device/poll with
   those two fields only. Require 200 authorized, exact USER, valid token
   and signed-in matching user via GET /api/v1/auth/status with only
   noko_session cookie as in tests/device_approve/journey.py:119–123.
   Never relax the account origin to match the numeric device origin.
   Pending, expired, wrong, revoked, replayed, anonymous and malformed
   responses install nothing. No session token goes to the runtime.
2. Require a successful fixed managed status for D on the pinned runtime
   before installing the binding. No device token can replace a service
   key or vice versa. Keep the human session separately in a private
   credential slot for R, check it at use and before publication. Keep
   only opaque references and public binding facts in selection metadata.
   Never create grants or read the service key database. Concurrent
   enrollments use the real single-use poll transaction. Only the winner
   may install under lock after rechecking initial profile revision, pins
   and credential identity. Lost collection, uncertain commit or conflict
   never triggers another poll or automatic issue. Require new explicit
   enrollment after loss. Clean unreferenced private staging safely.
3. Direct status matches D exactly against the enrolled binding without
   needing a name. Save associates a unique name to one previously
   unnamed enrolled binding, without selecting. Use explicitly sets the
   selected name. Named status reads exactly that name without changing
   the selected pointer. Selected status requires an active pointer.
   Remove atomically invalidates the name and its binding including
   direct use, clears the pointer if selected and leaves others intact.
   Retire session material after invalidation. Leave the operator's
   delivery file alone. Local removal does not revoke a server grant.
   Re-adding requires fresh enrollment. Refuse duplicate names, aliases
   and silent overwrites. Allow inspection and removal of broken entries
   without opening credentials or dialing.

### Publication invariant

Use a dedicated versioned bounded snapshot below P, up to 32 bindings,
a fresh random profile incarnation, profile directory identity, monotone
u64 view revision, selected name or none and unique enrollment nonces.
Bind each reference to its approved tuple, both process pins and private
file identities. Protect against valid-looking substitutions by sealing
the canonical snapshot including those identities and credential contents
with a fresh separate private profile MAC key via an established library.
Keep MAC material private. For offline listing/removal authenticate the
index independently, keeping per-binding credential checks inside the
authenticated index. Never display checksums. Reject copied profiles,
unknown versions, duplicates, truncation, trailing bytes, invalid pointers,
changed credentials or absent integrity state. No auto-reset on corruption.
Assume no adversarial rollback of the whole private account.

Use owner-only directories 0700 and regular single-link 0600 files,
descriptor-relative no-follow walks, no aliases or traversal, checked
owner, inode, mode and path revalidation. Serialize cooperative processes
on one stable separate lock inode across atomic index replacement. Only
enroll initializes absent state. Under lock stage complete private files,
sync, close, rename and sync parent, publish index last. Fail closed on
uncertainty, never report success after a failed sync or close. Increment
revision on every successful mutation including same-name use. Refuse
overflow. Never hold the lock across network waits.

For each read capture ticket T under lock comprising profile identity,
incarnation, revision, selector and resolved name, enrollment nonce,
D, peer pins and exact credential identities. Resolve once. Check T before
sending and again under the same lock after consuming all responses.
Publication implies all of the following.

* T still equals a fresh resolution in every component. Both credentials
  are unchanged, both endpoints remain pinned, and the response identifies
  exactly N. Neither ID equality nor A→B→A can satisfy a stale ticket.
* Use the fixed query
  `{ sessionStatus { sessionId revision terminal { cause } } }`
  via POST /graphql, exact Host, Content-Type application/json, single
  Authorization Bearer and X-Noko-Generation G per managed request.
  Require exact 200 envelope, no errors, canonical decimal sessionId
  and revision, terminal null or one known cause. Reject duplicate or
  unknown members, invalid UTF-8, framing ambiguity, trailing data,
  redirects, short reads and bodies over 64 KiB. Use bounded headers,
  monotone deadline (5 s per exchange), checked writes, no DNS, proxy,
  redirect, retry or cached reply. Decode to values, never echo raw bytes.
* After buffering the candidate, recheck the human session and perform
  a fresh identical authorized managed read on the same binding. Require
  matching decoded facts. This second dispatch is the service authorization
  point for publication. It detects server revoke, expiry or generation
  fencing during a held first reply even without a profile edit. No
  retries on change. The service offers no distributed commit with stdout.
  Revocations ordered after the respective final server checks cannot
  recall an already authorized publication. Local switches/removals
  linearize under the profile lock through the final bounded stdout write.
  Never start a write for a failed comparison. Report output failure even
  on a partial pipe write. Emit instance, generation, view revision,
  resolved name or null and typed sessionStatus together.

Use a single synchronous owner for descriptors and bounded buffers.
Check allocation before use, EINTR, lengths, close and cleanup on every
path. Wipe secret, wire and staging buffers on every return. No borrowing
across buffer reset. Return empty results on failure. Exercise allocation
and I/O faults. No new daemon or callback lifetime.

## Regression obligations

Call tests/local_web/selection.py unconditionally inside the existing
tests/local_web/cli.py client case at :644–722 for each supplied binary.
Keep every prior assertion and the exact case completion record at
:975–987 required by odin/localweb/check.py:107,349,541–551. Fail the case
on any missing subcase. Extend tests/local_web/harness_controls.py with
independent wrong-result controls. Extend tests/web_auth_device/check.py
at the authorized poll and restart cases with concurrent poll and replay
checks. Use bounded event barriers, child timeouts and finally reap every
process. No sleeps for ordering. No GUI, real HOME, live accounts or
providers. Keep synthetic secrets out of logs even on failure.

* saved_service_selection starts two isolated real managed runtimes using
  tests/service_keys/check.py:641–677 as a recipe. Both own run 7 with
  distinct confirmed revisions (one vs multiple literal steps). Assert
  different independent session status oracles before testing. Use distinct
  key stores, instances, pins, credentials and profiles for isolation
  controls. Enroll both into one client profile. With the real mounted
  account/device flow from tests/device_approve/journey.py:41–123,137–170,
  race two enroll processes on the same approved pair. Require one success,
  one refusal, one binding, used device, replay 410, and separate expired,
  cancelled, revoked and wrong-user cases. Check pending and wrong-secret
  leave no binding. Confirm neither credential alone or swapped can read.
* Exercise the five baseline tails, show, --selected, B, deletion and
  fresh-process reopen. Compare complete output, including distinct
  revisions, selected flags, exact exit and stderr. Verify no implicit
  switch on direct/named reads. Restart the client after selection and
  removal. Restart the managed service with higher generation, prove old
  pin fails even on reused port, then re-enroll explicitly with fresh key.
* revoked_generation_late_reply uses a test-owned pinned loopback relay
  in front of A for timing only. Forward to real A with exact upstream
  Host, hold its complete successful first reply before delivery, signal
  readiness, commit use B, revoke A via service key revoke, read B, then
  release A. Assert stale process exit 1, empty stdout, no A bytes in
  either stream or persisted view, B unchanged on reopen. Repeat isolated
  switch-only, ABA, remove/recreate, credential replacement, human revoke,
  service revoke alone and newer mount alone. Count requests to prove
  reauthorization in unchanged-profile cases. Include successful held
  control. Relay must never log secrets or become product forwarding.
* Probe absent and malformed references separately, same-shaped substituted
  key, wrong profile, copied index, unsafe links/modes, corruption, revision
  exhaustion, concurrent saves, interruption around rename, disconnect,
  timeout, redirect, wrong run and malformed/denied replies. Require no
  credentials sent to a replacement or wrong peer. Install a valid local
  probe trap and local run sentinel, count zero fallback requests and
  unchanged execution/store effects. Check ordinary local probe separately
  as positive control. Scan streams, index, temporary artifacts and errors
  for synthetic secrets excluding only designated credential stores.
  Inject wrong endpoint, stale stdout, fallback traffic, replay success
  and missing final authorization into the independent oracle and require
  rejection. Keep minimized real trace regressions under tests.

## Discovery after behavioral evidence

Only after the built cases pass, append seven Managed JSON operations in
odin/operator/operator.odin:204,1350–1356. Keep 0–151 exactly. Use IDs
noko.serve.client.VERB in grammar order at 152–158. List/show read profile
with None, save/use/remove read and write profile with Profile_Write.
Enroll reads/writes profile and uses Network with Profile_Write, status
reads profile and uses Network with Loopback. Describe explicit pins,
collection, scope, bounded exchanges, limits and grant conditions in
help. Clarify Network's comment at :256 for bounded exchanges, preserve
the AI single-request contract. No Listens or Launches. No workflow
catalog clispec or matrix change is justified by this route.

Independently append literal expectations in operator/tests/check.py
after :1052. At :1794–1802 assert the original six Managed IDs as
a prefix and the seven new IDs in order. The existing verb extractor
stops only at --keys or N and would exhaust the new rows. Also stop at
--profile-dir for these seven and require the full literal registry
syntax after lowercase usage in each help output. Assert zero effects
on help and malformed calls with stdin held open. Extend operator_test.odin
(:320,771–772,1118,1510,1564), rerun_test.odin and
tests/operator_consumer/main.odin:136,245,342ff. Preserve old prefix,
distinct IDs, exact rendered bytes, all public fields, short-buffer
failures and deletion/duplication controls. Require 159 entries, a hit at index 158
and a miss at 159. Preserve 151 explicitly. Extend operator/discovery.qnt,
replay/main.odin:28,171,221 and tests/quint_check.py:194ff with exact
new row effects, grants, limits, lookup/select and miss witnesses.
Keep every prior witness and mutant. Add a dropped Network replay mutant
and require divergence. Compare production outputs after each action.
Apply operator/proofs/Operator.lean:155–215 fresh append lemmas seven
times for unique IDs, stable indices and preserved misses. Retain
key_list_at_151 and all old proofs. These prove registry properties only.
The native process tests carry the storage, attribution and timing claims.

### Required guide and registry updates from design review

Include the following three additional implementation paths in the slice
scope. The initial scope list omits them. Both findings concern omissions
in the proposed change. The existing checks are correct. These are expected
failures if the seven operations are appended alone, not baseline test results.

1. **Serve guide.** Every registered command and action must be discoverable
   in its embedded guide. odin/cmd/noko/help_main_test.odin:50–71 extracts
   `serve` and `client` from each new syntax. With odin/guides/text/serve.md:1–27
   unchanged, main.guides_name_every_registered_operation would report
   `guide serve lacks client`. Document `noko serve client`, its seven verbs,
   explicit profile, direct and saved status forms, loopback limits and
   `noko serve client --help` there. Retain every existing probe. In
   tests/help_guides/check.py:79 extend WORDS["serve"] to
   `status health overview graphql client`. Require verify:help-guides
   to pass the source word check (:135–137), native registration check
   (mise.toml:379–388) and byte equality of the updated built
   `noko help serve` and `noko serve --skill` outputs (:207–214).
2. **Production registry join.** Every ordinal from JOIN_FIRST through
   the end must have one independently written ID/group pair in order.
   In odin/cmd/noko/production_registry_join_test.odin:26–47 keep
   JOIN_FIRST = 119 and all 33 rows through key list. Append seven literal
   `{"noko.serve.client.<verb>", .Managed}` rows with verbs enroll, save,
   list, show, use, remove, status respectively at 152–158. Without them
   main.production_join_places_every_added_operation (:50–65) compares
   159 to 152 and scripts/migration/audit_ledger.py:686–695 rejects
   `registry join test omits an added ordinal`. Require 119 + 40 = 159,
   exact at/lookup round trips, past-end refusal and root buffer fit.
   Require verify:migration-ledger to pass the structural join before
   diagnosing any report differences. A missing or swapped row must
   still fail. Keep the auditor and central report unchanged.

## Verification

During implementation use a focused private fixture against build:noko-check
through the same runner with --jobs 1. Use odin check alone for type/vet
probes, project check modes and fatal bad-memory tests. Keep checks,
proofs and mutation controls intact. After independent review the verify
step runs this batch once on the sealed revision in the inherited recovery
environment with ODIN_CHECK_RELEASE unset.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report .raven/completion/selection-verify.json \
  verify:safety verify:packages verify:check-modes verify:migration-ledger \
  verify:discovery verify:cli-matrix verify:localconfig verify:web-bootstrap \
  verify:web-auth-device verify:web-auth-accounts verify:device-approve \
  verify:service-keys verify:serve-selection verify:operation-check \
  verify:help-guides test:cliargs
```

Require finished report, final exits and complete logs for every build
and task. No duplicate full precommit suite. Integration owns --all.
If ledger fails, keep it failed and inspect other results independently.
Follow reconcile-dispatch-inputs.md. Compare audit_ledger.py:1832–1852
baseline groups and full path/hash input maps against this base on the
same offline sources, record old and new digests, additions and changed
bytes, and distinguish new dispatch or witness differences from pure
input drift. Preserve mutation results. Leave the central report and
its expectations to independent reconciliation. No post-change results
are claimed here.
