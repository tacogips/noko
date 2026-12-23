# Integrated console inventory

First design for the integrated candidate at `87cbcbec`. Independent Neon approval is pending. Neon owns revisions and a separate reviewer must approve before implementation.

## Diagnosis from source

At `a5e62e1a`, `src/composition/graphql_views/instances.rs` selects scope and redacts configuration. In `tests/integration/cli_instance.rs`, `instance_list_scope_all` explicitly requests both scopes. The server integration test `overview_callback_observes_changes_without_profile_revision` separates fresh observations from publication revision. The current [inventory](noko-graphql-console-inventory.md) and [authority](noko-instance-console-authority.md) contracts govern v2.

In `console_inventory_ignores_other_scopes_profiles_and_removed_rows`, both live keys claim `self`. The following decisions explain the failure even with successful IO.

1. `console_stage` requests all rows in one Hako SQLite image. In `instances/service_darwin.odin`, `listed` excludes deleted rows and other profiles and scopes. Both local user rows pass the grant in byte order.
2. `consolehost.load_decode` represents each self reference as zero. `console_fill` resolves both to the same reader address. `consoleview.candidate_valid` rejects equal owners before observation. The generic resolver error also passes a check for absent foreign names.
3. After removal the stale pair already fails the membership count. The original pair cannot isolate that cause. Alpha alone has a valid binding.

This is a deterministic fixture defect. Neither path length nor scheduling changes owner equality. The reported 412 of 413 result cannot identify every earlier failure. `inv_init` resolves TMPDIR before adding a private directory and store. `instances.path_ok` limits paths to 1023 bytes and components to 255. The harness fixes the generation clock, but the parent still uses bounded real polling and always replies even on a missed request. Check its saw flag separately. No runtime reproduction is claimed here.

## Contract and smallest repair

For one root, profile and instance scope, select exactly the live granted keys before paging. Each key must have exactly one matching member, metadata record and controller bound to that key. Resolved owners must be nonzero and pairwise distinct. At most one key can use the actual reader. Each external owner requires exactly one fresh matching sample and no extras. Absence cannot establish stopped status.

In `odin/cmd/noko/console_inventory_darwin_test.odin` reuse the first two typed rows of a local copy of `INV_THREE`. Factor the existing stopped beta record out of `INV_SAMPLES` as a named constant. Append just that record with `inv_records` for both two-row loads. Keep the final alpha-only load sample-free. Preserve all existing assertions.

Keep the pinned SQLite and odin-graphql paths, imports, public APIs and limits unchanged. No production change is indicated. The host copies allowed fields before wiping and releasing the list once. Only successful settlement swaps the staged slot. Failure returns no stale data, preserves the prior publication and leaves storage unchanged. Preserve ticket checks, reader lifetime, cleanup and masking.

## Acceptance

1. Exercise `inv_call` through the real parent pipe and GraphQL executor. Require successful data without errors, local profile, revision one, no more pages and exactly alpha then beta. Check alpha report running on generation three and beta broken stopped with null generation and zero counts. Check both user scopes and exclude Elsewhere and Foreign. After real removal require null data and the resolver error at `consoleInstances` for the stale pair, unchanged revision one, then successful revision two with exactly alpha and no excluded names. This retry must use the same revision the refusal attempted.
2. Add a focused control with two live rows. Send the original double self load, require refusal and no publication, then accept the corrected pair at the same revision. Separately omit the external sample from an otherwise valid fresh load and require refusal without replacement. Check the parent saw each request. Never accept an empty response as evidence of exclusion.
3. Use two independent private stores with overlapping keys and distinguishable names. Read each through its own host, remove beta in one and reload both. Verify the other still returns its own beta. Confirm the project and foreign rows remain readable through their own service targets. Compare ordinary and deeper resolved temporary paths with spaces, leaving room for all generated suffixes within existing path and component bounds. Check setup, service results and parent joins explicitly. Compare focused runs with the complete CLI run for deadline or resource failures. Keep any independent failure open without retries, larger buffers or longer timeouts.
4. Extend `odin/consoleview/proofs/ConsoleInventory.lean` under the existing proof gate. For arbitrary key and resolved owner lists model the binding check and prove acceptance implies distinct owners and hence at most one occurrence of the reader. Prove aliased replacement keeps the prior publication. Existing key distinctness alone cannot prove this. Exclude pointer resolution, IO and scheduling from the theorem.
5. Extend `tests/graphql_console_inventory` with deterministic Quint witnesses for valid distinct owners, alias rejection with prior state, stale membership and corrected refresh. Record inputs independently of expected state. Replay decoded bindings through production `candidate_valid` and publication decisions instead of always assigning unique owners by index. Compare acceptance, revision, keys and commits after every step. Exercise actual membership rejection in the native host. Require a built control that erases aliasing to fail replay with `STATE_MISMATCH` on the alias witness.
6. Register genuine new cases in `check.py` and retain exact counts, existing witnesses, mutants, simulations, dependency guards and end-to-end journeys. Use the pinned mise environment, isolated scratch per AGENTS and Raven artifacts under `.raven`. Run native checked and speed modes single-threaded with bad memory fatal. Keep all checks reachable through `mise run test`.

Workflow verification owns the scoped diff checks and complete counted CLI run. The coordinator owns the full aggregate including `verify:graphql-console-inventory`, `verify:console-observation` and `verify:instance-console`. Record final exit status and complete log path for each check. Incomplete evidence stays open. Independent Neon review checks hardcoding, readability, product behavior, proof and test integrity and reports remaining gaps separately.
