# odin/httpgrant

Bridge package of [workflow HTTP grants](../../docs/migration/noko-workflow-http-grants.md), Gate A. This note covers only the reusable package. Gate A stays open until independent review, proofs, replay, the host stages and the binary checks pass.

## Imports

`odin/adapter`, `odin/agentpolicy`, `odin/httpturns`, `odin/turnprofile` and `vendor/miko/agent`. It never imports `odin/agentpolicy/worker`, a host, a CLI or a driver. No other package imports it yet.

## API

* `ledger_init`, `ledger_adopt`, `ledger_fence`, `ledger_revoke`, `ledger_cancel`, `ledger_terminate`, `outcome_of`, `state_of`. One `Ledger` per run. It keeps entries in fixed storage, so grants, lifecycles and controls have stable addresses. A self pointer and a mutex make a copy detectable. Every entry point refuses a copy.
* `issue(ledger, offer, authority)` checks identity, broker lease, owner epoch, live probe and shared clock, clamps the deadline to the run and lease, resolves through `agentpolicy.resolve` and calls `grant_issue` once. A key that exists in any state is never issued again, whatever serial, slot or owner comes next.
* `dispatch(ledger, offer, authority, progress, allocator)` repeats the authority checks, resolves the actual request again, reserves through `controlled_begin`, begins the control with the issue start as the deadline origin, checks the public binding before charging, charges `lifecycle_dispatch` once, redeems the broker handle once, calls `httpturns.run` once and settles through `grant_finish` once.
* `Dispatch` returns a nonsecret `Outcome` copy. Text and one normalized usage sample exist only if the lifecycle published. The caller releases text with `release`.

## Rules kept

* Missing probe, broker, clock or lease issues, reserves and redeems nothing.
* Expiry equality with the run end, the lease end or the absolute end is expired.
* A stop before the charge spends the grant uncharged. A stop or failure after the charge stays unresolved and fenced, so no owner can launch the key again.
* Facts come from the actual adapter outcome. A turn is complete only with full evidence, a completed stop, one open, one prompt and a clean close. Nothing is synthesized from a status.
* Production binding uses public mode. `httpturns` keeps public transport closed, so a production dispatch settles uncharged with `Public_Unavailable`. The only seam is private to the package and is used by tests.

## Remaining prerequisites

1. `httpturns` and `adapter` must retain actual attempt count, primary and close kinds, stop class and uncertainty in their facts. This package derives them from `Step_Outcome` counts and reasons, which is conservative. Replace the derivation once the facts exist.
2. A reviewed public transport must set `httpturns.PUBLIC_TRANSPORT_READY`. Until then the positive path is only covered by the private seam. N07 (`docs/migration/noko-http-models.md`, not yet verified) instead installs a transport with `httpturns.install_public` and leaves the constant false.
3. `flowrun.run_with_turns` and `runhost.execute_with_turns` must supply the stable owner, the borrowed offer, the broker, the probe and the clock identity, and must call `issue` only after the durable Dispatch commit that yields `dispatch_revision`.
4. `runhost` owns `BINDING_MAGIC_V4`, the manifest hash and the commit through `st.append`. On reopen it must call `ledger_fence` for every Dispatch without conclusive settlement before any issue.
5. The worker receipt match, usage handoff through `flowrun.job_usage_copy` and the uncertain commit reconciliation stay in the hosts.
6. The trusted broker implementation and the inherited descriptors belong to Gate B. The broker `redeem` must wipe its scratch and call `use` once.
7. `odin/agentpolicy/check.py` and `mise.toml` still need `verify:workflow-http` entries for this package, its import closure, a public consumer probe and the Quint and Lean obligations.
8. A run ledger holds `MAX_ATTEMPTS` (64) keys. A larger plan needs a reviewed bound before use.
