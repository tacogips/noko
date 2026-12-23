# Live console bootstrap

Design against candidate 8560d038, approved by Neon. The implementation
follows it. The workflow verification step runs its checks.

## What the browser can rely on

Every successful GET `/api/v1/bootstrap` describes one admitted request,
one running listener, its mounted operations and one coherent configuration
snapshot. Both revision fields identify that same snapshot. Restart is
required exactly when the desired listener differs from the live listener.
Reading this document grants no access and changes no state.

At Rust a5e62e1a, `crates/services/noko-server/src/application.rs` takes
metadata from `BootstrapSource`, falls back to the connection port when
configuration is absent and compares the ports. The integration test in
`tests/integration/csrf.rs` checks the entire response at revision 7 and
uses its token on a mutation. Production `src/composition/serve/lifecycle.rs`
replaces port zero with the socket port before `application.rs` supplies
`workflows` and revision zero. The separate server configuration provider
in `src/configuration/provider.rs` compares the actual endpoint with the
enabled target and rejects a persisted zero port.

Keep the [local host](noko-local-web-and-health.md) default wire bytes.
Extend its fixed values and the [reads](noko-web-console-reads.md) revision
zero rule only where the host has additional authority.

## Sources and decision

* Keep `serve` defaults, including 8787. Retain the requested u16 separately
  from the verified nonzero loopback socket port. Only the latter controls
  Host, Origin, discovery, readiness and probes. A fixed bind mismatch fails
  startup. With no configuration grant, use the fixed request or, for zero,
  the assigned port as the effective configured port. Report enabled,
  running and no restart. Represent absent revision explicitly inside Odin.
  Encode that case as the historical numeric zero in both fields.
* Propose one optional serve-only `--profile-dir ROOT` read grant for the
  [shared configuration owner](noko-configuration-atomic-owner.md). No
  implicit HOME search, instance store inference, revision flag or new
  writer. Reject duplicate, missing, relative or misplaced grants before
  I/O. Require an existing adopted private root and matching active launch
  profile. Pin the root identity for the launch. Refuse replacement.
* Follow `config_unified_serve_darwin.odin`. Use `localconfig.owner_begin`
  and defer `owner_end` on success. Copy only checked scalar facts from one
  transaction. Require an adopted image and a valid shared revision within
  the owner's range before converting. Use `Shared.revision` twice, including
  after non-HTTP commits. Neither observation publication, API envelope 2,
  session, plan, time nor request count supplies this number. Never commit,
  migrate or repair. Bound contention and keep owner waits off the listener
  loop. Release the lock before network writes.
* In this mode `Shared.enabled == .True` gives `isEnabled`. False and unset
  mean disabled. Use the stored nonzero port or `configadmin.DEFAULT_PORT`
  for unset, as on the unified mount. Keep the configured number visible
  even when disabled. Explicit `serve` still controls the actual bind.
  The grant reports desired settings only. It never starts, moves or stops
  a listener. State remains `running`. The desired endpoint is absent when
  disabled. Thus restart is true when disabled or when the ports differ.
  An ephemeral bind alone creates no mismatch in the unconfigured mode.
* Validate at startup before publication and read afresh after full bootstrap
  admission. Reject invalid startup with a bounded diagnostic and exit 1.
  Busy, corrupt, missing, unsafe or mismatched granted state on a live read
  returns 503 `{"error":"unavailable"}` without token or stale values.
  Never downgrade a failed grant to the unconfigured mode. No bound socket
  means no live bootstrap. Preserve stopped configuration and independent
  observation semantics on their existing surfaces.

## Capability contract

Project a typed set from the same successful mounts and grants used by
`webhost.select_operation`. Emit each supported label once in table order.
Only `workflows` comes from Rust. The additional labels proposed here name
existing local operations. They indicate host support, never caller rights,
record existence or guaranteed success.

| Label | Required production fact |
| --- | --- |
| `workflows` | Console read dispatch is installed, including empty source inventory |
| `instance-actions` | The instance write handler is installed |
| `workflow-editor` | The editor mount opened |
| `workflow-editor-write` | That mount has its write grant |
| `workers` | Worker routes are enabled with a live pool |
| `workers-write` | That worker mount has its write grant |

Use one shared mount decision for dispatch and reporting. A store alone
enables no writes. Missing data retains the six read outcomes. Omit absent
features and emit an empty array for an empty set. Never advertise catalog
stubs, passkeys, a GraphQL service or a provider. Preserve disabled writes
403, unmounted route 404, auth unavailability and all existing profile,
peer, Host, Origin, CSRF, intent, media and framing checks. Refusals precede
configuration reads. Keep non-GET behavior, v1 envelope, host kind, launch
profile, live token, sorted compact JSON, hardening, no-store and exact
byte lengths. Fail closed on invalid facts or insufficient output space.

Keep the pure decision and bounded encoder in `localweb`. Replace the two
port arguments at the live call with typed facts. Preserve public callers
through a delegating wrapper where needed. `webcli` validates and composes
the grant. `webhost` owns listener facts, mount lifetimes and request storage.
Keep owner I/O behind a narrow Darwin adapter outside the pure package.
Borrow launch inputs through serve, join pending reads before teardown and
free host allocations on cancellation and failure. Copy the response before
scratch expires. Keep package guards, SQLite and both vendor pins unchanged.

## Acceptance after approval

1. Prove in Lean beside the existing localweb proof that for every valid
   input a successful decision preserves bound port and both revisions,
   exposes exactly the supported set and reports restart iff the optional
   desired endpoint differs from the actual one. Cover absent configuration,
   ephemeral selection, disabled and equal or unequal fixed targets.
   Prove refused facts yield no document. Use no holes or added axioms.
   Compare boundary vectors through Odin. The theorem assumes validated
   facts and does not prove I/O, dispatch or JSON.
2. Add deterministic seeded Quint witnesses for launch, read, change,
   disable, restore, refusal and rebind. Record operation and inputs from
   init onward. Check an independent invariant and replay every state via
   the production Odin decision from a separate consumer. Compare all fields
   and refusal effects using only decoded inputs to compute actual results.
   Require exact witness names and step coverage. Compile isolated mutants
   that duplicate bound port, freeze revision or advertise disabled writes.
   Each must diverge on its designated field and step with the original
   passing. A build failure or crash cannot satisfy the control.
3. Exercise real `noko serve` on private IPv4 loopback. Check exact default
   ephemeral bytes against discovery and the socket. Repeat with a fixed
   port and an adopted synthetic owner. Commit through the real owner at
   that port, change to another port, disable at equal ports, then restore.
   Observe false, true, true, false on the same listener. Compare both
   revisions to each commit, repeat unchanged reads, reject a stale update,
   and restart on the desired port. Exercise unset port and a configured
   ephemeral launch. Verify old tokens fail after relaunch.
4. Vary read-only and writable mounts independently. Assert exact arrays
   from fixture expectations and use the returned token on actual allowed
   and refused operations. Keep exact worker fixture checks with explicit
   expected grants. Recheck all six reads with empty and populated grants
   in both configuration modes, plus health, overview, actions and observation.
   Cover malformed ports, unsafe roots, contention, corruption, wrong
   profile, bad Host, Origin, CSRF and framing. Check zero owner calls on
   denied requests, recovery, no leaked secrets and no partial publication.
5. Extend `verify:web-bootstrap` through the existing mise test aggregate.
   Preserve all tasks, test identities, counts except genuine additions,
   proof vectors, models, mutants and dependency and visibility checks.
   Run checked and optimized native tests with bad memory fatal and both
   real binaries. Use pinned mise tools, isolated synthetic roots and
   `.raven` for traces, binaries and complete logs. The verification node
   owns diff and scope checks and the serial bootstrap, console reads,
   instance actions and console observation gates. Record each final exit
   and complete log path. The coordinator owns full integration.

Neon should check the proposed grant and capability vocabulary, hardcoding,
readability, actual consumer behavior and proof and test integrity. Report
remaining gaps separately. Keep the stage open without explicit approval.
