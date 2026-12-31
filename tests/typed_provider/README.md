# Offline public typed CLI fixture

Run on Darwin after merging the admission, exchange, composition and trust changes.

```sh
python3 -B tests/typed_provider/check.py --check
python3 -B tests/typed_provider/check.py
```

The first command only type-checks. The second command builds the importing
consumer and runs it with private fixture homes, synthetic credential pipes
and a process sandbox that denies network operations. It uses the repository
check mode. Supply `--scratch DIR` to select the parent of the private run directory.
All subprocesses have a timeout and the script removes its own run directory.

The fixture copies the production publicturns package and substitutes its
native Ops initializer with an in-memory peer. The fixture requires the
production `publicturns.enter` to install the typed adapter, then calls
`aicli.process_main` with the exact CLI arguments. It verifies the public
destination and TLS authority at dial, the POST start line, all headers,
the exact encoded bytes, exchange and cleanup counts, and the published line
and exit status. The peer splits reads, including Unicode response bytes,
and can return a late read after cancellation or fail to produce EOF. A
summary records counts and booleans without logging request bytes or headers.

A failure to locate the native Ops initializer stops staging. If composition
moves or changes the initializer, reconcile the splice against the reviewed
composition and keep the actual installer and typed perform path in use.
The frozen TLS and trust fixtures, direct exchange receipt cases, safety
checks, and existing loopback tests remain separate coordinator checks.
