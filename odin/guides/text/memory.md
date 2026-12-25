# noko memory

Keep versioned records and raw values in one private store. Each scope is its own namespace and
values are opaque bytes. No network and no agent.

## Commands

```text
noko memory get --store DIR --scope S --key K [--version V]
noko memory put --store DIR --scope S --key K --expected N --delivery D
noko memory update --store DIR --scope S --key K --expected N --delivery D
noko memory delete --store DIR --scope S --key K --expected N --delivery D
noko memory history --store DIR --scope S --key K [--before V] [--limit N]
noko memory diff --store DIR --scope S --key K --from V --to V
noko memory restore --store DIR --scope S --id I --expected E --delivery D
noko memory snapshot --store DIR --scope S --id I
noko memory snapshot capture --store DIR --scope S --id I --expected E --delivery D --expires-at T
noko memory snapshot list --store DIR --scope S [--after I] [--limit N]
noko memory snapshot inspect --store DIR --scope S --id I
noko memory snapshot-get --store DIR --scope S --id I --key K
noko memory pin|unpin|stage|release --store DIR --scope S --id I
noko memory rebuild --store DIR
noko memory query --store DIR --scope S --limit N [--after K]
noko memory gc --store DIR (--dry-run | --apply TOKEN) --limit N [--after HEX]
noko memory save ID [--memory-root DIR] --workflow-id W (--payload-json JSON | --payload-file FILE) [--node-id N] [--tag T] [--related-id R] [--file F]
noko memory load ID [--memory-root DIR] --workflow-id W [--record-id R] [--limit N] [--max-payload-bytes N] [--match TEXT] [--tag T] [--related-id R]
noko memory search ID [--memory-root DIR] --workflow-id W [--record-id R] [--limit N] [--max-payload-bytes N] [--match TEXT] [--tag T] [--related-id R]
noko memory update ID [--memory-root DIR] --workflow-id W --record-id R (--payload-json JSON | --payload-file FILE) [--tag T] [--related-id R] [--file F | --clear-files]
noko memory tags ID [--memory-root DIR] --workflow-id W [--record-id R] [--limit N]
noko memory related-ids ID [--memory-root DIR] --workflow-id W [--record-id R] [--limit N]
noko memory metadata ID [--memory-root DIR]
noko memory history ID [--memory-root DIR] --record-id R [--before-version B] [--limit L] [--output json]
noko memory show-version ID [--memory-root DIR] --record-id R --version V [--output json]
noko memory restore-version ID [--memory-root DIR] --record-id R --version V --expected-head-version H [--output json]
noko memory undo ID [--memory-root DIR] --record-id R --expected-head-version H [--output json]
noko memory redo ID [--memory-root DIR] --record-id R --expected-head-version H [--output json]
noko memory retire-history ID --memory-root DIR --record-id R --workflow-id W --node-id N --tag T --expected-head-version H --through-version K [--dry-run]
```

## Examples

```sh
noko memory put --store "$DIR" --scope notes --key "$KEY" --expected 0 --delivery "$DELIVERY" < "$FILE"
noko memory get --store "$DIR" --scope notes --key "$KEY"
```

## Notes

`put`, `update` and `stage` of the raw form read the value, at most 65536 bytes, from stdin. N is the
current version, so a stale write is refused, and D repeats an exact retry. `update` and `history`
have two grammars: raw, with `--store`, and record, with an ID. The record actions keep records
under an ID, and each prints its own help, for example `noko memory save --help` and
`noko memory show-version --help`. `noko memory --help` lists the raw actions.
Exit 0 success, 1 failure, 2 usage.
