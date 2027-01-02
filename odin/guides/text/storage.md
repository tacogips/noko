# noko storage

Move one object in a private directory, one operation per process, and compact local stores.
Live S3 is not reachable.

## Commands

```text
noko storage put --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
noko storage get --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
noko storage head --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
noko storage list --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --prefix P [--limit N] [--cursor C]
noko storage delete --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --key K
noko storage compact [--memory-root PATH] [--kv-root PATH] [--cache-root PATH] [--output json|text] [--apply] [--allow-live-vacuum]
noko storage container [--reclaim] [--keep-storage-mib N] [--working-dir PATH] [--output json|text]
```

## Examples

```sh
noko storage compact --output json
noko storage container
```

## Notes

The object actions need two inherited descriptors, a private directory and a grant, so they are for
a launcher that holds them. `put` reads the body from stdin. `compact` writes only with `--apply`,
and `container --reclaim` removes container storage. See `noko storage --help` and
`noko storage compact --help`. Exit 0 success, 1 failure, 2 usage.
