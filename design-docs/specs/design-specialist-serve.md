# Specialist live serve transport

## Overview

This contract extends durable specialist supervision to Matrix and the Wrike writer tool. Live transport parity is a noko contract with an upstream-unverifiable difference; compare only the `--once` mock lane with Riela 0.3.13. External API tests use loopback mocks and synthetic data. No new third-party crates are needed. See [dispositions](design-p11-rest-dispositions.md).

## Config schema

The transport configuration is a JSON object with optional `matrix` and `wrike` objects. When `matrix` is present, it contains string fields `homeserver` (HTTPS URL with host), `roomId`, `accountId`, `localUserId`, and exactly one of `accessTokenEnvironment` or `fixtureAccessToken`; required identifiers and token values are nonempty. When `wrike` is present, it contains `folderId` and `statusByLifecycle`, a mapping from lifecycle names to status identifiers. Validate before starting the service. File read failures report `specialist transport configuration cannot be read`; decoding failures report `specialist transport configuration is malformed`; invalid homeservers report `Matrix homeserver must be an HTTPS URL`. Missing Matrix identity reports `Matrix transport requires accountId, localUserId, and roomId`. Fail closed and redact secrets from diagnostics.

## Secrets

Resolve `accessTokenEnvironment` only from Composition EnvMap or the approved noko-kinko secret provider; library code never reads `std::env`. An unavailable secret reports `Matrix access token is unavailable from approved secret provider`. `fixtureAccessToken` is permitted only with `--mock-scenario`; a mock scenario with an environment credential or a production tracker is rejected. Fixtures use injected mock tracker and transport only. Never log token values.

## Lanes

Acquire the service lease before work; contention reports the noko-defined message `specialist service lease is held`. Four supervised lanes run independently: continuation every 100 ms, intake every 250 ms, execution every 100 ms, delivery every 250 ms. Renew the lease every 250 ms. On Ctrl-C or SIGTERM cancel lanes, release the lease, and exit 0; lane errors fail with redacted `specialist serve failed: <redacted>`. Prepared dispatches for cancellation-requested tasks are cancelled; running dispatches without a live monitor are fenced to recovery_required, not rerun blindly.

`--once` runs one ordered pass: continuations, intake, execution, deliveries. JSON output has `mode` equal to `durable_supervised_lanes` and fields `continuations`, `acceptedInbound`, `executed`, and `deliveries`.

## Intake

GET `{homeserver}/_matrix/client/v3/sync?since=<cursor>` with bearer authentication. Process only `m.room.message` events in the configured room; skip sender equal to `localUserId`, drop empty bodies, and cap bodies at 32768 characters. The principal is `(accountId, sender, roomId, m.thread event_id)`. Set `requestId` to `matrix-` plus the first 48 lowercase hex characters of SHA-256 of the event ID. The first whitespace-delimited command `/status` routes to status, `/cancel` to cancel, and all other bodies to work. Save the next cursor under provider `matrix` only after the whole page is accepted; `unclaimed`, `needs_clarification`, and `capacity_wait` are accepted outcomes. Failure leaves the previous cursor available for replay.

## Delivery

PUT `{homeserver}/_matrix/client/v3/rooms/{room}/send/m.room.message/{outboxEventId}` with bearer authentication. The durable outbox ID is the transaction ID; percent-encode path segments after rejecting empty segments, segments longer than 512 bytes, and control characters. The content is `m.text` with an `m.thread` relation. A 2xx response is delivered only if `event_id` begins with `$` and contains no whitespace. HTTP 408, 425, 429, and 5xx are retryable; cap Retry-After at 60 seconds. Transport loss and malformed 2xx are uncertain; other responses are permanent failures.

Ownership creates a tracker task; lifecycle events update its status via the approved `noko-wrike-writer` binary. Resolve binaries through the approved plugin binary directory, use bounded subprocess execution with explicit Composition EnvMap and deadlines. Repair uncertain deliveries only by correlation-marker lookup through reader-tier `noko-wrike-reader`; never blindly rewrite.

## Reconcile

The existing [command specification](command.md) at line 254 misplaces reconcile flags under serve; the architect owns that correction. The corrected allocation is:

| Command | Flags |
| --- | --- |
| `specialist serve` | `--transport-config`, `--once`, `--mock-scenario`, `--state-root`, `--working-dir` |
| `specialist submit` | `--route`, `--body`, `--source-event-id`, `--origin-id`; also `--workflow`, `--variables`, `--specialist-config`, `--transport-config`, `--mock-scenario`, `--state-root`, `--working-dir` as applicable |
| `specialist catalog` | `--query`, `--cursor`, `--limit` (1–200), `--state-root`, `--working-dir` |
| `specialist reconcile` delivery | `--event-id`, `--expected-generation`, `--remote-receipt-id` |
| `specialist reconcile` dispatch | `--task-id`, `--request-id`, `--expected-version`, `--outcome`, `--evidence` |

The Matrix sync cursor is durable provider state, not a command-line flag. Allocation evidence: Riela `Sources/RielaCLI/SpecialistCommandConfiguration.swift:43-64` and `SpecialistCommands.swift:146-150,620-623`.

Dispatch outcomes include `confirmed_no_effect` and `terminal_failure` and other supported upstream outcomes. Incomplete delivery mode reports `delivery reconciliation requires --event-id, --expected-generation, and --remote-receipt-id`; incomplete dispatch mode reports `dispatch reconciliation requires --task-id, --request-id, --expected-version, --outcome, and --evidence`. With neither mode, run the existing fence pass. Serve rejects reconcile-only flags and points to `specialist reconcile`.

## References

Riela 0.3.13 at 1ef4e014, read-only: `Sources/RielaCLI/SpecialistTransport.swift`, `SpecialistCommandRunner+Service.swift`, `SpecialistCommandConfiguration.swift`, and `SpecialistCommands.swift:55-125,805-915`. See [reference index](../references/README.md).
