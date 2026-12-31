# X collection, local state and streams

These obligations implement the [reviewed formal boundary](../../../docs/migration/xcompletion.md#formal-boundary-and-gates).
The Quint states describe public results and physical effects, using small
fixture populations. The Lean statements use full arithmetic bounds. The
coordinator owns checking, trace retention and native replay.

| Model | Transition inputs | Independent observations |
| --- | --- | --- |
| `x_collect_lookup` | Original string IDs (represented by integers), cap, admission vector, fresh self response, ordered posts response, cancellation | Exact GETs, requested/deferred/returned/pending order, provider row order, skipped count, completion and accepted author delta |
| `x_collect_author` | Invocation and checkpoint identity, provider page and response cursor, fresh-head receipt, sampled response, budget/deadline/cancel | Search requests with their actual cursors and windows, checkpoint identity and segment, `since_id`, pending scan, fresh-head receipt, coverage, first-ID deduplication and separate usage |
| `x_collect_cache` | Cache switches, exact rights and approval shape, actual read outcomes, current store identity and generation, persistence and cancellation | Private store opens and committed deltas, independent usage and author cache status, terminal uncertainty and provider call counts |
| `x_digest_local` | File/KV selection, two persist-state intents, fresh checks under lock, atomic replacement cuts, observed image, sync and publication | Private file/row bytes, exact approval fencing, stored cursor, authenticated receipt, reopened status and original host publication |
| `x_stream_frames` | Route, limits, saved sink, HTTP and clock events, byte chunks, stream stop, durable start cut and resume | GET path/count, delays and failure streak, emitted IDs and exact line bytes, connection-local tail, terminal reason, private sink and durable saved start |

Replay uses only `input` to arrange synthetic arguments and independent
fixture effects. Compare actual results to `s` after each observation.
For compound calls, stage the input events on the controlled peer and read
the intermediate observations from the peer, clock, sink and durable records.
A synthetic model label such as `head`, `replace` or `launch` identifies a
stage of the public call. It is never an extra connector command.

## Production entry points

- Collection uses `noko connector x collect --account xr --grant collect --select payload`,
  with `--related-grant account_me@xr` and `posts@xr` for lookup or
  `search_posts@xr` for author search. Send bounded JSON on stdin. Drive
  lookup fixtures with account ID 9 and handle `owner`. Use the approved
  author probe and the historical suffix/prefix timestamps with a frozen UTC
  clock. Cursor symbols 0, 1 and 2 mean absent, `cursor-A` and `cursor-B`.
  Feed real checkpoint bytes back via `previous`. Compare owner GETs separately
  from search attempts. A failed page can require usage persistence.
- Cache fixtures use the same collect entry point with `userCache` and
  `usageCache` and their exact read/write rights. Preview/apply via the same
  entry point. Independently inspect private cache records and write counts.
  Count acknowledged usage records for all attempted authorized reads,
  including self verification, and author deltas only for admitted rows.
  Treat a sync cut as uncertain until durable evidence is reopened.
- Digest uses `noko connector x digest --account xr --grant digest
  --related-grant digest.persist-state@xr --select payload`. Send writer 1
  cursor `42` and writer 2 cursor `43` in the last upstream payload, preview
  both at the same prior, and apply each with its actual approval. Use the
  corresponding status authority for `--status`. Reopen stored content
  independently with `digest.read-state@xr`. Check the file contents or
  the selected KV namespace and an untouched sentinel row. Verify no
  provider or messaging calls. `publish` refers to durable result
  delivery. The saved host recovery contract still requires a committed
  host result before restoring success.
- Foreground streams use `noko connector x stream.sample` and `stream.filtered`
  with exact account/grant and event/duration limits. Verify GET
  `/2/tweets/sample/stream` and `/2/tweets/search/stream`. For saved streams,
  drive a registered literal native node and the public run/resume entry
  points with the same snapshot, run, grants and private sink. A cut after
  the saved start fence may precede the first GET. A later resume must
  leave both the physical dial count and the sink unchanged.
- Decode the stream symbols literally. Symbol 1 is the ASCII prefix
  `{"data":{"id":"42","text":"`, 2 and 3 are `c3` and `a9` in hex, and 4 is
  `"}}`. Symbols 10 and 13 are LF and CR. Symbol 5 is
  `{"data":{"id":"43"}}`. Symbols 6 and 7 are ID 44 events with enough
  ASCII `a` bytes inside `text` to attain the specified payload length,
  excluding CR/LF. Symbol 8 is byte `ff` and 9 is ASCII `!`.
  The bounded peer uses at most three chunks per connection in seeded
  search, with a nine-dial policy fixture. Include every byte split,
  real sink backpressure and deadline equality in production probes.

## Exact arithmetic vectors

`XExact.lean` covers size accounting at 8,000,000/6,000,000 bytes, the
64/4096/512-byte reservations, the 131072 minimum lookup body, shard
division and sampled page capacity, ordered query-group capacity, covered
interval subtraction and UTC billing clipping, signed time rounding,
the lag boundary, snowflake projection, checked decimal accumulation,
an eight-byte big-endian draw numerator and digest max before filters or
truncation. Use the normalized 9/42/43 digest payload with 43 outside the
window. The selected order is 42 then 9 and the fetched maximum is 43.
Exercise signed-64 overflow, direct u128 limits, numeric ties, raw
leading-zero ties, inclusive digest dates and exclusive numeric since.

Check real floating-point draw and timezone behavior separately. Retain
the historical `fixture_amber` and `fixture_cobalt` prefix vectors,
uppercase and offset time equivalence, zero/one probabilities, explicit
override, midnight rollover, seven local days, through markers and
pending tally resumption. The integer theorem starts with the supplied
eight bytes. Keep existing B/P/R comparators and PS-X1–5 evidence
independent. No generated traces belong in this directory.
