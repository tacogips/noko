# X integration

Use [the X integration guide](../../../docs/migration/x-integration.md) for CLI
examples, private account and local policy configuration, and saved operands.

## Calling the connector

- `cli_input_limit(argv)` classifies input acquisition. `cli_parse(argv, bytes,
  arena)` returns the checked native command or historical reader invocation.
  Use `parse(argv, arena)` for canonical typed CLI syntax and
  `parse_input(argv, bytes, arena)` for a collect or digest configuration.
  The returned values borrow argv, input bytes, and the arena. Keep all three
  alive through foreground dispatch. The stdin reader accepts a bounded
  redirected file or pipe under the caller's monotonic deadline.
- Open the configured credential store with `account_catalog` and
  `account_scopes_allow`. Account login and refresh use `account_auth_at` and
  the independently installed verifier pin. Pass explicit origin and
  credential selectors into the environment. Digest and empty collection
  take an anchored owner directory with local permission records.
- `execute(&env, command, out, arena, preview, launch)` handles finite routes.
  Read exactly `out[:result.written]`. The result preserves its intent and
  durable category when publication fails. A writer payload requested through
  `--output` is written to the exact unused private file. Stream CLI uses
  `stream` with a borrowed frame callback. The saved host uses
  `stream_saved_file` with a private sink and an authenticated ticket. The
  committed host result contains its count and stop reason.
- `target_selector(command, arena)` returns the exact policy target. Use
  `collection_policy_target(lookup_prefix, author_handles, arena)` for
  collection and `collection_cache_target(absolute_path, scope, arena)` for
  each cache. Author cache scope is `author`. The default usage cache scope
  is `usage`. Account policy also needs the exact target for each underlying
  logical read. Related grant aliases must identify the primary reader for
  collection, a distinct matching reader for STATUS, and compatible writer
  phase aliases for attachments.
- `read_private_memory(&env, account, paths, arena)` reads the ordered private
  memory parts allowed by the local policy. Rows borrow the arena. The
  connector can use them as author fallback through the ordinary posts,
  search, and timeline entrances. Stored provider rows take precedence.
- Saved hosts call `rh.x_workflow_command` with a caller-owned arena and the
  checked view and grant. File grant slices borrow the grant. Related values
  use the arena. `rh.x_saved_preview_commitment` seals the catalog scope and
  extended operands. `x.bind_workflow` inspects saved admission or approval.
  `rh.x_workflow_dispatch` verifies the worker ticket and separates the
  returned host result from family receipts.

## Recovery evidence

Use operand-free status to inspect durable effects. Explicit
`--reconcile INTENT` with the original media operands and grants can send a
separately authorized STATUS read. A previewed attachment stores authenticated
phase and file coordinates so a disputed FINALIZE can be inspected after its
source file disappears. This recovery path has no suffix submission.

The shared read exchange currently withholds the final HTTP status and bounded
problem body on non-2xx responses. The required observation also includes the
physical attempts, received bytes, and Retry-After. The frame exchange needs
received bytes for each connection and a flag proving successful headers
arrived by the head deadline, even when the eventual result is cancellation
with zero events. Those observations must remain under the same live access.
The Reader uses the existing exchange APIs until the shared owner supplies
these fields.

## Coordinator

Run the new `x_integration_*`, `native_x_saved_local_and_media_keep_owned_literal_values`
and `x_saved_contract_pins_mode_and_selector_authority` tests with the existing
native X and registry gates. The X integration tests use the public parser and
executor with temporary stores, synthetic credentials and production before-wire
seams. Run the independent TLS fixtures for actual provider-success responses,
physical frame cuts, the cache and digest replacement controls, attachment
receipt recovery, and saved host publication. Review the lane reports for the
required proof, replay and final verification commands.
