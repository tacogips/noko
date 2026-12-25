# noko specialist

Delegate tasks of a private work board to specialists and run specialist jobs.

## Commands

```text
noko specialist preview --store DIR --topics DIR --bot B --topic topic:SLUG --task T --name NAME --worker HEX --reviewer HEX --ttl S --input TEXT
noko specialist delegate|renew|run|handover|release|resume|retry --store DIR --topics DIR --bot B --topic topic:SLUG --task T --name NAME EDIT [--json]
noko specialist submit ID --workflow W --specialist-config FILE [--variables JSON] [--state-root PATH] [--catalog-root PATH]
noko specialist status|cancel ID [--state-root PATH]
noko specialist smoke [--state-root PATH]
noko specialist reconcile [--state-root PATH] [--working-dir PATH]
noko specialist reconcile --event-id ID --expected-generation N --remote-receipt-id ID
noko specialist reconcile --task-id T --request-id R --expected-version V --outcome O --evidence E
noko specialist execute ID [OPTIONS]
noko specialist serve [OPTIONS]
noko specialist catalog [--working-dir PATH] [--state-root PATH]
noko specialist catalog-refresh [--working-dir PATH] [--state-root PATH]
```

## Examples

```sh
noko specialist catalog
noko specialist --help
```

## Notes

EDIT is `--profile local --target local --operation noko.specialist.ACTION --write
--expected VERSION --request HEX --signature HEX`, signed offline; no private key is read.
`run` and `execute` may start an agent and need `--authorize-launch`. The designated reviewer
accepts or rejects with `noko work`. See `noko specialist --help`.
Each job leaf prints its options with `--help`: see `noko specialist execute --help` and
`noko specialist serve --help`.
Exit 0 success, 1 failure, 2 usage. See `noko help drone`.
