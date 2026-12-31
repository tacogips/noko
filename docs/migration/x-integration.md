# Native X CLI and saved workflows

Run `noko connector x --help --operations` for the 65 public operation names.
For an individual operation, use
`noko connector x OP --help --operation`. Grants use the canonical name.
The GraphQL root and response alias do not change the grant.

## CLI calls

Use an independently attested account with the exact origin, role, scopes
and operation rights. [Account custody and import](../../odin/connectors/x/account_HANDOFF.md)
describes the owner-private verifier key and packet accepted on redirected
input. Use `auth status` to inspect an alias. Preview and apply use the same
origin, signer and alias. Application credentials are available for stream
rules with the explicit application selector.

```sh
noko connector x graphql query '{ me: accountMe { id username } }' \
  --account xr --grant account_me --pretty
printf '%s\n' '{"operation":"posts","arguments":{"ids":["42"]},"selection":["posts.id"]}' |
  noko connector x sdk-query --account xr --grant posts
noko connector x stream sample --account xr --grant stream.sample \
  --max-events 10 --duration 30s --select id,text
```

Use `rules.validate` for a validation-only POST.

```sh
noko connector x update_stream_rules --account xw --grant rules.validate \
  --arguments '{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true}' --select summary
```

With `dryRun` absent or false, use `update_stream_rules` with `--plan`,
then repeat the inputs with `--apply INTENT --confirm DIGEST`. The same
approval sequence applies to ordinary writes. Output includes private
receipt evidence and the selected public result. OpenAPI and multipart
`payload` selection needs `--output PATH --create-grant PATH` and an
owner-authorized parent directory. The host publishes to an unused owner-private
leaf. An encrypted chat command uses
`--input PATH --read-grant PATH` with the JSON argument object in a private
file. For a private GraphQL mutation or query envelope on the encrypted-chat
route, use `graphql query @PATH` with `--grant send_encrypted_chat_message` and
the same exact read grant. The account policy binds the input's exact path and parent as well as
the application conversation and message coordinates.

For attachments or multipart requests, supply the exact ordered read grants.
The client describes private files under those grants and pins their
identities for the plan. Attachments also require the documented phase
grants and a separate STATUS reader. See the
[media guide](../../odin/connectors/x/media_HANDOFF.md) for the operations
and grant examples. Every apply has one submission. After a disputed
FINALIZE, use `--status INTENT` to inspect the journal or repeat the media
inputs and grants with `--reconcile INTENT` for a read-only processing check.
A reconciled attached upload may remain partial with an unsent publication.
For a supported single-request effect, `--previous INTENT` names the predecessor
on a new preview and apply. The journal requires verified no-effect evidence
before allowing that successor.

## Local permission records

The owner provisions `x-local-ALIAS.json` in the private Noko app directory.
Use a 0600 regular file with one link in the anchored 0700 directory. Use
a known alias and explicit rights. For example, this record permits an
offline digest transform and an empty collection.

```json
{
  "version": "1",
  "rights": ["digest", "digest.no-digest-output", "collect"],
  "inputBytes": 8000000,
  "outputBytes": 8000000,
  "seconds": 30
}
```

```sh
noko connector x digest --account offline --grant digest \
  --related-grant digest.no-digest-output@offline --select payload \
  --arguments '{"input":{"operation":"no-digest-output","upstream":[{"output":{"payload":{"maxFetchedPostId":"42"}}}]}}'
```

A state capability includes `root`, `fileBytes`, the exact action right,
and the backing settings such as `stateFile` for the file backend or
`stateBackend`, `kvRoot`, `stateStoreId`, `stateScope` and `stateKey` for KV.
Use an exact absolute `--read-grant` for the selected backing. Persistence
also uses the same `--create-grant` and the normal approval cycle. A
protected input file is listed as `inputPath` in the local record and
supplied as `{"input":{"path":"…","length":97,"sha256":"…"},"inputMode":"…"}`
in `--arguments`. Include the input file read grant first.

Collection takes input on stdin or through the same JSON wrapper. A nonempty
lookup needs `account_me@ALIAS` and `posts@ALIAS`. An author scan uses
`search_posts@ALIAS` for the pages. Optional cache writes require their exact
read/write right pairs, ordered file read and create grants, and an approval
over the prior versions. Keep author then usage order when enabling both.
The [collection guide](../../odin/connectors/x/collect_HANDOFF.md) has examples.

For reader memory, list the ordered absolute files in `memoryParts` and
admit `memory.read` under the local record. Use one ordered `--read-grant`
per file and `--related-grant memory.read@ALIAS` on posts, search or timeline.
Each private file holds an array of author identities with `id`, `username`
and optional `name`. Keep the file, aggregate, row and policy byte limits.

## Saved inputs

A native saved step uses literal `op`, `version`, `account` and `operands`.
For example, the registered step can contain

```json
{
  "op": "x.hide_reply",
  "version": 1,
  "account": "xw",
  "operands": {"postId": "42", "hidden": false, "select": "ok"}
}
```

Preview the registered snapshot and step with `--plan --snapshot TOKEN --step STEP`.
Use the returned approval on run and resume with `--connector-grant x.hide_reply@xw`,
`--connector-apply INTENT` and `--connector-confirm DIGEST`. Literal
`operands.origin` and `operands.credential` must be repeated with the
matching preview and launch selectors. A default supplied explicitly is
distinct from omission. For saved validation, grant `x.rules.validate@xw`
and leave the step operation as `x.update_stream_rules`.

Use `select` as a comma-delimited string for flat results or an object with
`true` leaves for nested projections. File operands use an exact absolute
`path`, byte `length`, and lowercase SHA-256 digest. Collections and digest
take a literal `input` object or a file reference with an explicit
`inputMode`. A saved stream takes an exact `operands.output` and matching
`--connector-create-grant` for its private event sink. The stream records a
start fence before its first lease. Only the host's committed publication
restores success on resume.
