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

## Desktop workflow jobs

For a reviewed workflow launch, use **Local workflow** in the macOS Settings
screen. It starts the installed companion for the exact approved workflow or
instance. Use **Stop** for the job you selected and wait for its committed
terminal result. **Serve workers** controls the independently running serve
pool. See [Noko on macOS](../../../docs/native-desktop.md).
