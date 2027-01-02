# noko cache

Store, read and prune cached workflow data below one cache root. It is independent of memory and
knowledge and never starts an agent or uses the network.

## Commands

```text
noko cache configure ID [--cache-root DIR] [--ttl-seconds N] [--max-bytes N]
noko cache put ID --scope S (--key K --fetched-at T --payload-file FILE | --entries-file FILE)
noko cache get ID --scope S (--key K | --keys-file FILE) [--max-output-bytes N]
noko cache keys ID --scope S
noko cache protect ID --scope S (--key K --expected-revision R | --entries-file FILE)
noko cache reconcile ID --scope S --references-file FILE
noko cache maintain --cache-ids-file FILE [--max-duration-seconds N]
noko cache delete ID --scope S (--key K --expected-revision R | --entries-file FILE)
noko cache prune ID
```

## Examples

```sh
noko cache configure "$CACHE_ID" --cache-root "$ROOT" --ttl-seconds 3600
noko cache get "$CACHE_ID" --cache-root "$ROOT" --scope "$SCOPE" --key "$KEY"
```

## Notes

Each action also takes `--cache-root DIR` and `--output json`, which is the only output format.
`delete`, `maintain` and `prune` remove data. `noko cache --help` lists the actions.
Exit 0 success, 1 failure, 2 usage.
