# Threads connector

Use `noko connector thread --help --operations` for the installed operation list
and `noko connector thread OP --help --operation` for one operation. Select an
account explicitly. The value of `--grant` is the exact operation name.

```sh
noko connector thread me --account tr-reader --grant me --fields id,username
noko connector thread keyword-search --account tr-reader --grant keyword-search --query 'a + b' --limit 20
noko connector thread intent-post --account tr-local --grant intent-post --text 'a + b' --tag bird
```

A collection command selects one page. Pass its validated `before` or `after`
cursor explicitly to move to the next requested page. The connector removes
provider-supplied pagination URLs and credential fields. Intent commands return
encoded links. Opening the links is a separate user action. The local
`health`, `schema`, `scopes`, `catalog`, `capabilities` and `version` commands
report installed metadata. Use `me` with a reader policy for a remote check.

## Account and protected inputs

Keep separate aliases for reader, writer, application and webhook roles.
Provision a canonical version 1 Threads policy for each alias under the
private credentials root. The local policy owner is the effective UID,
private application directory device and inode joined by colons. Use the
`connectors/socialauth` policy codec with the family `catalog` adapter. Include
the exact allowed operations, target IDs, file roots and limits. Explicitly
include an empty target or root only for operations that use it.

`auth login --account ALIAS --role ROLE` takes a JSON object on redirected stdin.
Use string fields `policy` (canonical policy bytes), `access-token` and
`expires-at` (Unix seconds). Include `app-account` for bearer roles. Provision
that application alias with the exact `token-debug` operation on the same
client. For a webhook alias the protected login uses `hook-body` and
`hook-signature` to verify a signed registration sample. Supply `0` for an
application or webhook credential with no expiry. Credentials are verified and
saved using the shared observed-generation account store. Status and logout
take the same explicit role and alias. Bearer refresh takes the independent
application alias in the private stdin object.

The OAuth redirect is pinned independently in a mode-0600
`thread-input/ALIAS.redirect` file under the private application directory.
The file contains the client ID and the exact redirect URI on separate lines.
The `auth-url` operation takes the reader or writer `role` and RFC 7636
`code-verifier` from protected stdin. It returns the S256 authorize URL.
The `oauth-exchange` private input contains `code`, `code-verifier`,
`client-secret` and `app-account`. `token-long-lived` takes `short-lived-token`,
`client-secret` and `app-account`. `token-refresh` takes `app-account` and uses
the bound writer token. `app-token` takes `client-secret`. These credential
operations require their own exact policy rights. The returned tokens are
stored privately under the selected login. `token-debug` takes `input-token`
from protected stdin and returns selected non-secret metadata.

Webhook subscription verification takes `verify-token` from protected stdin
and compares it with the selected webhook credential. For signed events, use
`webhook-parse --account ALIAS --grant webhook-parse --input PATH --read-grant PATH --signature SIGNATURE`.
`PATH` is relative to the private `thread-input` directory and must match its
exact read grant. The owner-approved webhook policy must include that
directory. The connector validates the HMAC over the exact bytes before
parsing. `webhook-inspect --input LEAF --read-grant LEAF` only reports whether
the private file contains valid JSON. Its output is untrusted.

## Effects and recovery

Preview a mutation with `--plan`. Use the exact reader alias and grant in the
operation help. Apply with the same operands and rights plus `--apply INTENT
--confirm DIGEST --confirm-id TARGET`. The assertion is the creation ID for
publish, user ID for create and media or reply ID for the other mutations.
Auto-publication or cross-sharing needs `--related-grant publish@WRITER`.

Create returns a durable receipt with `container_id` or, for auto-publication,
a terminal `post_id`. Publish can use a confirmed owned container, or verify
the provenance of a container with `--creation-receipt INTENT
--related-grant create@WRITER`. The receipt must show a successful
non-auto-publishing creation under the same Threads subject. Inspect the
receipt after a lost acknowledgement with the same target and operation
rights and `--status INTENT`. A publish status can reconcile a confirmed
`PUBLISHED` provider observation. An absent response does not clear a claim
or authorize another submission.

## Saved steps

A saved `noko-plan-2` native node can use the executable read, intent or
mutation operations. Use the exact `thread.OP` name, version `1`, literal
account alias and typed lower camel case operands.

```json
{"op":"thread.me","version":1,"account":"tr-reader","operands":{"fields":"id,username"}}
```

Preview the selected registered node with `--plan --snapshot TOKEN --step STEP`
and the operation's account and grants. Its operands come from the registered
snapshot. Launch or resume with `--authorize-launch --connector-grant
thread.OP@ALIAS`. Effects also require the connector-prefixed reader,
related, apply, confirm and target assertion flags shown by the native host.
A family receipt is separate from a committed workflow result.
