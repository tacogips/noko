# X Reader

The Reader lowers four historical query roots to checked X operations. Their
grants are `account_me`, `posts`, `search_posts` and `following_timeline`.
The stream grants are `stream.sample` and `stream.filtered`. The account and
grant must match the bound policy for the intended audience, signer and
target. The Reader uses the existing X profile and signer.

## Command examples

```sh
noko connector x graphql query '{ me: accountMe { id handle: username } }' \
  --account xr --grant account_me --pretty

printf '%s\n' '{"version":"1","operation":"posts","arguments":{"ids":["42"]},"selection":["posts.id","posts.author.username","pageInfo.resultCount"]}' |
  noko connector x sdk-query --account xr --grant posts

noko connector x stream filtered --account xr --grant stream.filtered \
  --max-events 10 --duration 30s --select id,text
```

These spellings use the Reader entry points below. The CLI registration and
stdin driver join them in the integration checkout. The canonical flat
`--arguments` and `--select` forms continue through the existing parser.

SDK input permits a literal `queryTemplate` or `operation` with optional
`arguments` and a `select` tree or `selection` paths. A tree uses `true`
leaves, for example `{"posts":{"id":true,"author":{"username":true}}}`.
Tree and path forms both validate against the same selection schema.
An omitted selection chooses a bounded default. GraphQL accepts one literal
query with optional root and child aliases. The trusted saved resolver can
supply already resolved typed operands. CLI input does not accept
`variablesTemplate` or `nowVariables`.

The SDK accepts up to 8 MiB and enforces a 30-second execution cap. Legacy
GraphQL flags for tracing, retry timing and media root are consumed as
compatibility input. Read retry count is zero. Neither the query document nor
the SDK options supply a URL, credential or file grant. Flat output retains
its existing shape. Nested output includes only selected keys under `data`.
The opt-in SDK `providerFailure:"output"` produces a redacted envelope for a
checked provider error response. Usage and retry figures in that envelope
come from the exchange and its bounded headers.

## Foreground API

- Call `reader_parse(argv, stdin, arena)` after the host bounds and reads SDK
  stdin. Use `READER_HELP` for reader help. Call `reader_execute_invocation`
  for finite reads and `stream` for live stream commands. Use the parsed
  command's origin and credential when creating the existing X account
  environment. The arena and raw input stay alive until invocation returns.
- `lower_read(document, arena)` and `lower_sdk_read(input, arena)` return
  typed operands with an ordered, checked projection. The root alias and all
  nested aliases are response keys only. `reader_build_wire(operands, host,
  arena)` builds one GET for account identity, post lookup or recent search.
  The wire borrows the arena and contains no credential. Following timeline
  resolves the owner and following list, then merges bounded per-user reads
  in stable descending time order before promotion filtering.
- `reader_read(env, command, &budget, arena)` binds and leases its own exact
  reader right for one logical GET. `read_one(op, &budget, arena)` is the
  package-level path for an already bound operation. Use a `Reader_Budget`
  with the remaining request and byte ceilings from the enclosing collection
  turn. Each call consumes the same mutable budget. For checkpoint history
  use `reader_collection_page(env, command, cursor, &budget, arena)`.
  It accepts the dedicated 8192-byte continuation, subject to the fixed
  request-target cap. Leave the ordinary `nextToken` operand empty there.
  Collection verifies the checkpoint, matching account, local approval when
  required, and every ordered related binding before the first read. Pass a
  network-only environment view with the same checked policy, cancellation
  and deadline. Supply the exact primary reader grant from the related
  binding and leave invocation-local capabilities on the enclosing turn.
- `Read_Report` owns no network data or credential. Its validated rows,
  raw checked includes, page metadata, errors and deferred author data are
  held in the caller arena. The report preserves numeric JSON spelling and
  the presence of raw fields. Use checked projection before public output.
  The continuation is returned to the caller for cycle and coverage checks.
  Usage is maintained separately from accepted content.
- For saved streams, call `reader_stream_saved(env, command, launch, arena)`
  only after the saved host verifies the exact private sink and launch.
  Supply the sink in `env.invocation.sink` and implement
  `effects.authorize` over the launch and current ticket. The lane writes an
  exclusive start marker before leasing. A repeated launch stops before
  network or sink calls. The sink receives a borrowed JSON object for each
  complete frame and returns false on a failed write. The host publishes the
  final count and stop reason through its committed result, and resume
  reopens that result or reports lost execution.

## Offline memory and cache

Local APIs never open an OAuth account. The host provides `Reader_Local_File`
with an anchored private directory and exact leaf, a verified owner digest,
and explicit policy capabilities. `Reader_Local_Gate.current` must verify
the full capability, including generation, account, limits, root descriptor
identity, exact leaf and active ticket. It receives the allowed byte count
before I/O and again at publication. A supplied capability record alone
carries no authority. Local cache paths are one safe basename beneath the
provided descriptor.

Call `reader_memory(files, matching_read_rights, gate, arena)` with
`memory.read` for each ordered part. It reads private JSON arrays of records
under the per-part, aggregate and row limits. The returned rows borrow the
arena. Every file descriptor is closed before return.

For a collection that enables a cache, take `reader_cache_open` before
network and keep its namespace and version unchanged. After acceptance,
call `commit_cache(&author, &usage, prior_author, prior_usage, reports,
accepted_ordinals, now, arena)`. Pass nil for a disabled cache. The statuses
are independent. Author uses only accepted report ordinals. Usage uses every
attempted report. Cache updates require the exact cache read/write pair and
an approved, current write callback. For each cache the lane acquires the
private lock, reopens the current record, compares versions and replaces
through a synced private staging file. Stale or uncertain commits do not
trigger a provider retry. Author entries expire after 30 days and usage
entries after 35 days. The five-minute skew bound applies to persisted
timestamps. An author record stores only public identity fields.

## Coordinator joins and checks

- Register Reader CLI help, bounded SDK stdin and dispatch using the API
  above. Route expanded finite saved reads through the Reader after checking
  the saved selectors and commitments. Apply the saved stream launch and
  exact sink checks before entering the start fence. Keep the current flat
  dispatch and original seals for unchanged forms.
- The shared `soceffects.read_pages` currently passes only successful HTTP
  responses to its decoder. Complete non-2xx provider classification needs
  a shared observation with final HTTP status, bounded problem body,
  attempt count, retry header and received bytes, published only under the
  same live access. Until then, an error that the shared exchange does not
  expose stays a failed read. Usage counts logical attempts and bytes known
  to the decoder. It does not infer physical sends from denials or failures.
- The shared `soceffects.read_frames` needs to surface bytes for every
  connection and whether successful headers arrived before deadline. The
  lane currently reserves a 16 MiB connection allowance against the
  cumulative bound and resets the failure streak on `Ended` or `Dropped`.
  It cannot return unused reserved bytes or observe a header-only success
  reported as cancellation. Keep the frame decoder and no-cross-connection
  invariant when adding those observations.
- Run `odin test odin/connectors/x -o:none -vet -vet-nil-deref -vet-uninitialized
  -vet-atomic-access -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
  -define:ODIN_TEST_NAMES=x_reader_query_and_sdk_inputs,x_reader_checked_projection_and_partial_lookup,x_reader_stream_reconnect_streaks,x_reader_cache_real_storage_and_stale_commit,x_reader_private_memory_and_saved_fence,x_reader_denies_unbound_execution_and_stream_flags,x_reader_empty_result_on_lowering_allocation_failure
  -out:.raven/xreader-tests`.
- Build the external fixture with `odin build odin/connectors/x/reader_probe
  -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
  -out:.raven/xreader-probe` and run
  `python3 -B odin/connectors/x/reader_probe/probe.py --driver .raven/xreader-probe`.
  It uses one isolated private profile and a fixed loopback TLS peer. Also
  retain the existing independent CLI and workflow probes, frame and cache
  replay, safety checks and final integration suite.
