# Noko command ownership

First design against `8560d038`. Independent Neon approval is pending.

## Contract

Every shipped top-level command word must occur exactly once in the host's
`SERVICE_RESERVED`. This covers both operator registry syntax alternatives
and direct routes in `main.odin`. A plugin cannot claim such a word as a
workflow, operation name or alias.

The registry lists `worker classify`, `resume`, `cancel` and `inspect` under
one root, and main dispatches `worker` to `workerhost.process_main`. The static
list omits that root. In `odin/cmd/noko/service_serve.odin`, insert only
`worker` between `work` and `workflow`. Preserve every prior entry, including
`quota`. No subcommands, flags or prospective names enter the list.

The host continues to lend the read-only slice to `servicemanifest.open_service`.
Keep routing, imports, lifetimes, plugin rules and process behavior unchanged
apart from rejecting the new collisions. The Lean eligibility theorem and
Quint replay remain unchanged. Neither establishes completeness of host data.

The registry test cannot discover a route absent from the registry. Ship any
future direct-only word together with its reservation, an explicit assertion
in the coverage test and independent process cases in the same change.

## Acceptance after approval

1. In `mise.toml` change only `verify:service-manifest`. Append
   `main.service_reserved_covers_every_shipped_top_level_command` to
   `cmd_names`. Require eight host cases in both `none` and `speed`, retaining
   all seven including the duplicate check. The existing test needs no edit.
2. In `tests/service_manifest/process_check.py` add literal `worker` to each
   existing reserved tuple independently. Expect `source` for the workflow
   and `compile` for the operation and alias. Reuse the existing runner for
   local discover and serve --once in both builds. Require the same exit and
   output frames and unchanged fixture trees. Keep every probe and add no loops.
3. Riela runs the supplied diff and scope checks, the focused coverage and
   uniqueness pair (exactly two), then `mise run --jobs 1 verify:service-manifest`
   once. Preserve dependency checks, proof audit, replay, native suites,
   consumer and CLI builds, and parity checks. Record final exits and complete
   log paths. Missing evidence leaves acceptance open for independent review.
