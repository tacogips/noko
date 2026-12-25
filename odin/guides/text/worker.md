# noko worker

Classify documents in isolated local processes and keep the batch resumable.

## Commands

```text
noko worker classify --root DIR --allow-native
noko worker resume --root DIR --allow-native
noko worker cancel --root DIR
noko worker inspect --root DIR
```

## Examples

```sh
noko worker classify --root "$DIR" --allow-native < "$HEADERS"
noko worker inspect --root "$DIR"
```

## Notes

`classify` reads a JSON array of 1 to 16 document headers from stdin. `--allow-native` consents to
start the local child processes. `inspect` never writes. See `noko worker --help`.
Exit 0 success, 1 failure, 2 usage.
