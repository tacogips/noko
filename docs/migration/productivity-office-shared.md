# Shared saved productivity connector

Docs, Sheets and Drive pass a typed `googledocs/spec.Selection` to
`googledocs.prepare_saved(selection, inputs, allocator)`. Use the closed
`spec.ID` and `spec.Option` values and supply account explicitly. Encode a
switch as `flag=true` with empty value. Supply the exact lowercase input
digest and matching authorized file bytes and identities when the selected
row uses a local input. For media with a sink, supply its exact granted path,
checked parent identity and the checked replacement identity if applicable.
Family owners retain schema, grant, host dispatch, registry and operation help.

The connector reuses the direct office URL and body builders. Prepared owns
its storage until `prepared_destroy`. `execute_saved(env, &prepared, &guard,
&out)` borrows all four arguments synchronously. Guard supplies the bound
login, lease acquisition, generation and root validation, active ticket,
deadline, cancellation, pre-effect durable claim and checked sink commit.
The caller owns Env's Google OAuth and API clients and composes them on
Darwin. The private review surface may inspect a prepared request but must
never print upload session URLs, credentials, or private frozen body bytes.

The shared `productivityreview` package takes a checked family subject and
request commitment alongside frozen body and upload bytes. Compose subjects
from the validated row and rights, actual bound account identity and verified
catalog preview. Send eligibility is an exclusive durable claim tied to the
physical run, policy and ticket. Status and authenticated reopen use private
evidence and make no provider request.
