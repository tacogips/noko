# Native X collection

The Collection entry point handles lookup by exact ID and collection over
author time windows. Results preserve the input `context` JSON value. Leave
`userCache` and `usageCache` unset for read-only use.

Once operation 10 is registered, a bounded lookup uses:

```sh
noko connector x collect --account xr --grant collect --select payload \
  --related-grant account_me@xr --related-grant posts@xr <<'JSON'
{"version":"1","context":{"n":1},"options":{"mode":"lookup","expectedAccount":"9","expectedHandle":"owner","ids":["42","43"],"maxPosts":1}}
JSON
```

The lookup requests one prefix. `deferredIds` lists IDs outside the prefix.
`pendingIds` also includes requested IDs that were absent, rejected, or beyond
the post budget. `posts` keeps provider order, and ID lists keep input order.
An empty lookup has no provider-side account check or cache access.

For author windows, replace the `posts` grant with `search_posts` and omit
`options.mode`:

```json
{
  "options": {
    "expectedHandle": "owner",
    "authorHandles": ["a", "b"],
    "earliest": "2026-01-01T00:00:00Z",
    "start": "2026-01-02T00:00:00Z",
    "end": "2026-01-03T00:00:00Z",
    "maxPages": 1,
    "authorSampling": {"b": 0}
  }
}
```

Reuse the returned `checkpoint` as `options.previous`. Keep its
`collection_config`, owner, query, and pending fields intact. A checkpoint
without a matching native configuration fingerprint starts fresh unless it
carries the 24-hex historical `config_key` pinned in `signatureContext.config_key`. Use
`referenceDepth` from zero through two or a custom `select` tree. Provider
rows must include the internal admission fields even when a caller selects
fewer output fields. The view keeps requested fields and adds collection
metadata. Author coverage only advances after regular history finishes.
Use the returned `failures`, `coverage`, and `scan_stop_reason` to distinguish
a stalled scan from one that covers the whole window.

An enabled `userCache` requires `cache.author.read@xr` and
`cache.author.write@xr`. An enabled `usageCache` requires
`cache.usage.read@xr` and `cache.usage.write@xr`. Supply a scope when the
authorized usage target is scoped. For either cache, plan the exact input,
then apply the same input with its intent and confirmation. The payload
shows `cacheStatus.author` and `cacheStatus.usage` independently. Inspect an
uncertain intent by status instead of repeating the collection.

## Integration API

- `collect_input(raw, arena) -> (Collect_Input, bool)` performs semantic
  preflight without provider or storage access. Keep the raw string and arena
  alive while using the plan. The plan is not an authority token. Native
  timestamps use the repository’s RFC 3339 parser, and author option bounds
  use millisecond comparisons while preserving the original strings.
- `collect_run(command, raw, &adapter, out, backing) -> (exit_code, soc.Outcome)`
  is the foreground entry point. Take `command` from `parse_input` or from
  a checked saved view. Pass the exact prepared input; the runner checks the
  frozen mode, primary and related grant coordinates, and input bytes.
  Route before the v1 single-request preflight. Read `out[:outcome.written]`
  after return. `COLLECT_HELP` provides operation help.
- `Collect_Adapter` is host-owned. `user`, bound descriptors, and authority
  state live for the synchronous call. Callbacks must use the passed
  allocator for reports or return borrows valid through buffer staging and
  copying in that read. Collection releases per-read scratch before the
  next read; no cache callback receives a provider response pointer.
- `admit` verifies the actual rights from `Collect_Needs`, account,
  resource, origin, credential, generation, deadline and request limits.
  Validate any file grant, root and identity against the pinned input.
  For an empty lookup, check the local dispatcher and explicit grant
  coordinates without opening credentials or cache state. For `Plan`,
  render the keyed preview and return without a read. For nonempty
  `Apply`, return `.Complete` with the exact intent only after authenticating
  the preview and acquiring its durable claim. Bind account and cache
  storage to the same authorized owner and keep authority live across all
  callbacks. `max_reads` bounds logical reads, including the fresh owner. The
  adapter receives the exact lookup prefix or configured author handles
  up front and verifies the final provider target when binding each request.
- `read` maps `Collect_Read_Request` to Reader’s authorized one-read transport
  path. Discriminate by `kind`; the request can represent `account_me`,
  `posts` or `search_posts`. Use `/2/users/me`, `/2/tweets` or
  `/2/tweets/search/recent` respectively. The adapter owns URL encoding and
  expansion queries. Keep the collection-only 8,192-byte cursor ceiling.
  Forward the ordered IDs and the exact active window bounds, `since_id`
  alternative, page size and opaque cursor. For self return checked ID and
  handle. For pages return the unaliased projected rows and cursor; include
  checked internal ID, text and creation timestamp fields for admission,
  plus checked author username where sampling is configured. Return
  `.Complete` for a valid page even when some lookup IDs are absent.
  Populate actual attempts and diagnostic counters even on failure. Return
  normalized, bounded cache records from Reader’s cache decoder. Keep
  retries disabled for collection turns.
- `commit` receives only copied deltas belonging to accepted pages.
  Usage entries cover all attempted authorized reads, including self and
  rejected pages. `batch.author` and `batch.usage` indicate whether a store
  is off, eligible or refused at the batch-size boundary. Do not write a
  refused store or open either store for an empty delta batch. Under the
  private lock, re-read the selected root, owner, scope, version and
  generation. Apply Reader’s 512 KiB and 30-day author limits, 10 MiB and
  35-day usage limits, and five-minute skew. The host must use the durable
  local claim/compare/replacement/receipt path. Return independent cache
  statuses and the receipt for the same intent. Collection treats a
  persisted status without its matching durable receipt as uncertain.
  Release all store locks before returning. The adapter must not make a
  provider call in this callback.
- `now` and `wait` use the injected wall clock and live monotonic deadline.
  `wait` succeeds only at the requested instant and wakes on cancellation.
  `status` accepts an operand-free `.Status` command with the original
  intent and verifies its exact stored authority before reopening the local
  receipt. It does not re-enter admission, reads, or cache mutation.

## Offline replay

Use the public `collect_run` seam with synthetic account and transport
observations. Drive each model turn with the same adapter conventions as
`collect_darwin_test.odin`. Feed the previous output checkpoint back through
the real input decoder. Count the fresh owner separately, inspect the exact
active bounds, cursor and wait time of every search request, and compare
the original expected ID orders to the rendered result. In a cache replay,
inspect the records received by `commit` and use Reader’s real checked store
and local receipt path for lock, stale-generation and physical fault cases.
The SHA-256 draw hook is `collect_draw(handle, end, arena)`. The coordinator
owns registered CLI, saved workflow, TLS peer, physical storage and formal
replay verification.
