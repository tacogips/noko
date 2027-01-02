# Local routine registry integration notes

The registry design is in [noko-routine-graphql.md](noko-routine-graphql.md).
The ownership and GraphQL payload contract is in
[noko-routine-owner-payload.md](noko-routine-owner-payload.md). The gate is
`mise run --jobs 1 verify:routines`.

## Merge order

* `odin/operator/operator.odin` gains group `Routine` and nine entries after
  `Drone`. They are ordinals 115 to 123 in this checkout. At merge
  keep the block contiguous after the integrated tail. Then update
  `ROUTINE_BASE` in the operator tests, `ROUTINE_ORDINAL` in
  `tests/operator_consumer` and the routine rows in
  `odin/operator/tests/check.py`. Do not renumber any earlier entry.
* This change does not resize the root help buffer. If sibling entries push the
  index past `ROOT_BUF_CAP` the operator tests fail. That needs a reviewed
  decision.
* `odin/cmd/noko/main.odin` has one `routine` branch before the fallback.
* `routine` is added to the reserved service command words.
* `mise.toml` has one new task and one new name in the test aggregate.

## Not wired

* No scheduler, tick loop, background service or delivery exists. Active means
  eligible for simulation only.
* No workflow is launched, cancelled or queued. Overlap results are proposals
  over counts the caller supplies.
* No run accounting and no workflow policy inheritance.
* Schedules are UTC minute steps that divide 60. Other cron expressions and time
  zones are rejected.
* Instruction, time zone and bot ID are stored only. No bot or instruction
  routing exists.
* Deactivation, remote stores and working directory overrides are rejected.
* Reactivating a completed routine is refused. The old registry allowed it.

## Coverage limits

The acceptance script does not replace the store directory during a request and
does not count descriptors. The CLI always acts as the local owner. A list whose
projection passes the response limit is refused, so large registries need a
smaller `limit` or fewer selected fields. Lean and Quint do not cover HTTP
authentication or SQLite durability.
