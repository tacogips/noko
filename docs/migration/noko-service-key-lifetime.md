# Managed loopback grants

First design only. Implementation requires explicit approval from independent
read-only design review. Acceptance remains open.

## Scope and baseline

Extend the local entry in [service](service.md) on Darwin. At Rust
`a5e62e1`, `noko-server/src/api_keys` issues a client token once, stores
a digest, checks purpose and activation, excludes the expiry instant and
rejects repeat revocation. Its tests cover concurrent issuance, another
writer revoking, unsafe replacements after warming and foreign token
namespaces. Carry those cases forward. Require finite expiry. Omit JSON
import, caches, usage touches, pairing, workers and remote principals.

Keep **ephemeral bearer** as the existing stdin mode including runtime
`--once`. Preserve catalog options, file routing, [generation control](noko-service-generation.md),
their limits and all existing IDs. **Managed grant** is a separate opt-in.
Only workflow catalog and runtime session status participate. No service
manifest, events, diff, control, work or other host gains this mode.

## Local operator contract

Use these exact ordered forms. Repeat the scope pair for additional rights.

```text
noko service key issue --keys DIR --instance I --generation G --scope S ... --ttl T --out FILE
noko service key inspect --keys DIR --id ID
noko service key revoke --keys DIR --id ID
noko workflow serve --managed catalog --keys DIR --instance I --generation G --scope S ...
noko workflow serve --managed runtime N --store ROOT --keys DIR --instance I --generation G --scope session.status
```

Use a private absolute key directory per service instance. I is a public
32 digit lowercase hex instance ID chosen by the local owner. ID is an
independently random 32 digit lowercase hex grant ID. G and N are canonical
positive u64 decimals. T is 1 through 86400 whole seconds. Check all sums.
Use existing runtime root syntax. Preserve the catalog host's explicit
config, store and optional project authority. Freeze the launch selection
and dependency ceiling, empty for managed catalog. The trusted launcher
owns these resources and assigns a new generation for each mount or change.

Allow one host family per grant. Catalog scopes are `catalog.read`,
`catalog.source`, `catalog.author` and `catalog.delete`. Source requires
read in each supplied set. Runtime accepts only `session.status`.
Reject empty, duplicate, unknown or mixed scopes. No implicit rights.

Route leading `--managed` before the catalog scan. Use literal host names.
Reject misplaced managed switches, mixed selectors, legacy grant flags,
`--once`, missing operands, unsupported hosts and extras with exit 2 before
stdin, file access, entropy, bind or dispatch. Respect existing literal
file operands. Never fall back to another credential or agent routing.
Support exact `--help` after `service key`, each verb, `workflow serve --managed`
and each managed host name. Help exits 0 offline. Append operator IDs
`noko.service.key.issue`, `noko.service.key.inspect`, `noko.service.key.revoke`,
`noko.workflow.serve.managed.catalog` and `noko.workflow.serve.managed.runtime`.
Show syntax, examples, prerequisites, limits and delivery behavior.
The installed indices are 108 to 112, as recorded in
[the integration design](noko-operator-115.md).

## Owners and durable transitions

* `odin/servicekeys` owns fixed-width value transitions for issue, time,
  generation claim, revoke and admission. Keep it allocation free and
  independent of clocks, crypto, SQLite, transport, CLI and providers.
* `odin/servicekeys/local` owns private Hako SQLite handles, checked paths,
  clocks, token verification and delivery. Expose domain operations only.
  Use a fixed versioned database below DIR. Require owner-only directories
  and regular single-link files including journals and sidecars. Check
  owner, modes, ACLs and identity through no-follow directory walks and
  pinned handles. Revalidate on each transaction. Reject aliases, swaps,
  unsafe parents and unsupported filesystems. Never repair or loosen access.
* `odin/cmd/noko` owns parsing, shared managed admission and composition
  with the existing executors. Keep `odin/operator` descriptive. Borrow
  argv through shutdown and request data through synchronous return only.
  Copy retained values with the caller allocator. Close statements, roll
  back incomplete transactions, release responses and arenas with their
  owners and unwind handles in reverse order on every exit.

First issue alone may initialize an empty private directory. Bind it to I.
Serialize writers with bounded immediate transactions and durable commits.
Persist schema, instance, highest claimed G, clock floor and immutable
grant ID, unique digest, instance, G, scopes, issue and expiry times plus
activation and sticky revocation. Bound to 4096 records including tombstones.
Reject collisions, invalid rows, incompatible schema and capacity overflow.
Never reuse IDs or recreate missing state while serving.

Issue for a future G or the current matching mount. Claim strictly increasing
G atomically before readiness and record the host kind. Each launch freezes
I, G, host, resource selection and configured ceiling. A newer claim fences
old listeners at their next check. Never roll back a claim after startup
failure. Restart with a higher G and fresh grants. No in-place reload.

Generate 32 fresh bytes with OS secure randomness. Encode as `nk1_` and
64 lowercase hex digits. Store only library SHA-256 of the canonical token
as verifier. Use an established constant-time library equality routine on
the full digest. No custom crypto or fallback. Reserve a pending row first.
Create FILE exclusively outside the stores in a private absolute directory
with no links, no overwrite and mode 0600. Verify the opened file and name.
Write the token and LF once, sync file and directory, then activate in a
second transaction after rechecking validity. Pending never admits. A crash
can leave an inert file or a delivered active grant. Never redisplay it.
Clean up only proven owned incomplete output. Wipe mutable secret buffers
on all paths. No token in argv, environment, URL, logs, metadata or errors.

On success return public ID for issue and revoke. Inspect returns only ID,
instance, generation, scopes, issue and expiry times and state as JSON.
Never return digest or sink path. Revoke commits a terminal flag by ID.
Unknown IDs and repeat revokes fail. Report success only after commit.
Use exit 1 and fixed redacted failures for unavailable or refused operations.
An uncertain commit requires inspection. Never retry delivery automatically.

Use checked UTC seconds. Advance the durable floor by maximum with each
valid sample, including denials. During service also include launch UTC
plus elapsed monotonic whole seconds. Deny clock errors, overflow or wall
rollback below the committed floor. Commit observed time before granting
or reporting expiry. Fence the listener on persistence failure. For one
immutable grant, expiry means floor at least expiry time. Revocation is
logical OR with the previous flag. Neither can clear across reopen.
This covers committed observations. It assumes trusted local ownership,
intact durable storage and no restoration of older database images.

## Request invariant

Use pinned odin-graphql `transport.listen(0)` and `serve_one_with_executor`.
Verify IPv4 loopback and actual port. Announce only the existing endpoint
line. Serve serially for at most 64 attempts or 60 seconds with existing
transport budgets and hard stop. No stdin bearer. Require one exact bound
Host, one canonical Bearer and one canonical `X-Noko-Generation` matching G.
Reject duplicate headers and foreign origins. Accept absent Origin or the
exact bound HTTP origin. Keep the existing JSON POST and schema limits.

Identify afresh on every request. Require a unique matching active digest,
matching instance, host family and current frozen generation, valid time
in the half-open issue to expiry interval and no revocation. Derive identity
from the row. Return only this call's host-owned caller or runtime principal.
Check exact nonnil pointer identity again at execution. Reject cross-host,
stale and caller-supplied principals. Never reuse an authenticated decision.

Use the intersection of row and launch scopes. Require all rights for the
validated operation before any resolver, domain open or mutation. Use
`flowapi.CATALOG_FIELDS` and existing catalog admission for the selected
root, including source prerequisites and dependency checks. Preserve
validation through aliases and fragments. Runtime allows only the mounted
`sessionStatus` query for N with a fresh runtimesession per attempt.
Recheck the same grant and current authority transactionally at the final
dispatch boundary after validation. This commit orders dispatch against
revoke. Already admitted work may finish. No later admission may succeed.

Legacy `catalog_serve_run` opens `catalog_read_root` at startup. Managed
mode must defer that open until the final gate. Likewise guard
`runhost.session_read`. Keep existing domain checks and mutation semantics.
Fail identification through transport 401. Return a fixed GraphQL refusal
with no data for later denial. Treat key store faults as unavailable and
stop serving. Never expose whether a domain resource exists on denial.

## Acceptance after approval

1. Extend `verify:discovery` with independent ordered registry, root help,
   verb help, example and parser comparisons against real argv and dispatch.
   Preserve every old row and precedence test. Exercise invalid permutations
   with blocked stdin and zero open, entropy and bind counters.
2. Run actual debug and `-o:speed` binaries for all five routes. Use fresh
   synthetic instances and generated keys only. Check exclusive delivery,
   permissions, missing sinks, short writes, entropy failure, competing
   issuers, duplicate digests, busy and corrupt databases, unsafe links,
   replacement and deletion after success. Interrupt before and after
   activation and revoke commits. Reopen independently and check exact
   states. Scan captured output, errors, inspect, database and sidecars
   for secret bytes and verify public output excludes verifiers.
3. Exercise both real loopback mounts with the pinned transport. Seed a
   known catalog and confirmed receipt. Query `catalogList { bytes }`.
   Decode the ordered catalog entry ids from `bytes`, as `pages_json`
   produces them and as `catalog_server_darwin_test.odin` already checks.
   Do not read `id`, because the list resolver leaves it null. Legacy
   `catalog_server_resolve` semantics stay unchanged. Compare the decoded
   ids and the
   `sessionStatus { sessionId revision terminal { cause } }` values
   against fixture expectations. Check authorized catalog mutation once
   and denied mutation with unchanged state. Test both directions of scope
   narrowing, wrong instance, stale generation, newer claim, missing and
   duplicate headers, wrong Host, foreign Origin and ephemeral crossover.
   Revoke from a second CLI process between requests on one live listener.
   Also pause between identify and dispatch and revoke. Require denial.
   Repeat denials with nonexistent domain roots. Instrument production
   seams to assert zero resolver calls, open attempts and writes independently
   of filesystem absence. Include foreign pointer probes. Exercise live
   expiry and inject exact times just before, at and after expiry, backward
   jumps, forward jumps, reopen and maximum values through native tests.
4. Require exact named test counts and checked bad-memory and leak tests
   in both modes. Inject allocation, commit and disconnect failures.
   Use the package dependency helper and external import probes. Require
   both owners in the CLI and Hako in local. Forbid local, Hako, GraphQL,
   host and provider dependencies in pure replay. Reject private API access.
5. Run pinned Raven Lean beside the owner. Define a step over fixed expiry
   E, floor F and revoked bit R with `F' = max F sample` and `R' = R ∨ revoke`.
   Prove by induction over arbitrary finite continuations that
   `F ≥ E ∨ R` implies every later admission is false for that grant.
   Prove admission implies current identity, generation and full required
   scope coverage. Include a positive witness. Audit axioms and reject
   placeholders. This proves decision logic only.
6. Check bounded Quint with pinned Rust evaluation. Record init, operation
   and inputs. Require deterministic ITF witnesses for issue, activation,
   claim, allow, narrowed denial, equality expiry then rollback, revoke
   then reopen and generation replacement. Replay init and every step from
   decoded inputs alone through public production transitions in a separate
   Odin consumer. Compare floor, state, generation, effective rights, result
   and dispatch count. Require specific mismatches from built mutants for
   inclusive expiry, lost floor, cleared revoke, ignored identity or G and
   scope union. Build failures and crashes do not count. Retain seeds and
   minimize confirmed regressions under tests.

## Integration handoff

After approval add `verify:service-keys` to mise.toml and the test aggregate.
Follow `verify:service-generation` for Raven shell, pinned dependencies and
isolated checks. Keep independent gates and gitlinks intact. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Allocate
`mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP and
fixtures. Separate per-run build, trace and evidence paths under .raven.
Clean only owned scratch. Run bounded foreground processes through exit.
No live providers, user data, external services or UI. Missing prerequisites,
witnesses, final exits or complete log paths leave verification open.

The verification node owns the following commands once.

```sh
git diff --check HEAD
mise run --jobs 1 verify:service-keys ::: verify:discovery
```

The coordinator runs `mise run test` on integrated sources. No implementation,
proof execution, verification or approval is claimed here.
