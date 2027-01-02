# X account management and shared processing

## Account host

Install `x.account_catalog` and `x.account_scopes_allow` on the X
`socialauth.Env`. The first extends the current X catalog only for the dedicated
legacy upload origin. The second checks the explicit base-scope matrix.
Keep the normal catalog's exact role, selector, right and routability checks
when adding routes. Product rights come from the attested policy even where
several operations share a base OAuth scope.

Parse account arguments before opening the store. For login or refresh, open the
owner's app directory and borrow the anchored private descriptor as `root`.
Call `x.account_auth_at(&env, args, root, input_fd, out, allocator)` with the
protected input descriptor. CLI may use redirected FD 0. Provide a buffer of at
least 64 bytes for status and `len(x.Account_Help)` for help. Return its exit
class and write exactly the returned output length. The host owns and closes
both descriptors and handles the credential store lifecycle. Status and logout
use the same entrance with both descriptors set to -1. Help uses
`x.Account_Help`. Keep this entrance outside saved workflows.

A verifier operated independently of the input producer must verify the issued
X credential, issuer, subject, role, client, audience, expiry, exact scopes and
each requested product right. Provision its raw 32-byte Ed25519 public key
separately as `x-attester.pub` in the anchored 0700 owner directory. The key
file must be a 0600 owner file with one link. Keep the signing key and the
provider-verification flow with the independent verifier.

The verifier signs `x.account_attestation_digest(verb, canonical_policy,
observed, access, refresh, proof)`. The digest is SHA-256 with an eight-byte
little-endian length before each field. Fields in order are the domain
`noko.x.private-account-attestation.v1`, `login` or `refresh`, exact
`sa.policy_encode` bytes, observed state and generation as little-endian u64,
the 16-byte observed login, expiry and attestation cutoff as little-endian u64,
access bytes and optional refresh bytes (empty when absent). The signature is
over the 32-byte digest. The verifier can obtain the private observation through
`sa.observe` in its trusted host, and destroys the returned summary. An
absent account has the zero observation. The host checks the observation again
under the store's account lock. A login changes login identity and generation.
A rotation keeps the login and advances the generation. Existing approvals stay
bound to the generation they used.

Send one JSON object through a pipe or an owner-private regular input file.
Fields are `policy`, `access-token`, optional `refresh-token`, `expires-at`,
`valid-until`, and lowercase hexadecimal `signature`, all strings. With an
independently attested packet already in a protected file, use

```sh
noko connector x auth login --role writer --account xw < "$private_packet"
noko connector x auth status --role writer --account xw
noko connector x auth refresh --role writer --account xw < "$private_rotation"
noko connector x auth logout --role writer --account xw
```

Bearer login requires a future expiry. A privately performed bearer rotation
uses the same policy and a new access token, with an optional rotated refresh
token. It can import the replacement after the old access token expires, if
the observed login has a refresh slot. A non-expiring OAuth1 bundle or
application credential uses expiry `"0"`; those kinds use a new attested login
when replaced. An OAuth1 access bundle contains four nonempty colon-delimited
components in consumer key, consumer secret, token and token secret order. The
consumer key must match the verified client. Application authority is limited
to the explicitly granted rules rights. The attestation cutoff is at most 300
seconds ahead of the host clock. Login and rotation issue no provider request
from Noko. Runtime leases remain generation-bound and require a current login.

For a host with a private broker API instead of descriptor input, use
`x.account_load_pin(root)` and `x.account_apply` with the same account command,
policy, protected secrets and proof. Input secrets remain owned by the caller.
The application verifies the pin and writes through `sa.login` or
`sa.refresh`. Failure leaves the old login usable only on its existing terms.

## Legacy OAuth1 upload

Use an independently granted alias for the `sa.X_Legacy_Upload` audience at
`upload.twitter.com`. It has only the exact INIT, APPEND, FINALIZE, metadata
and separately bound reader STATUS rights. The alias policy must use OAuth1
and the same verified issuer, subject and client as the final post binding.
This audience is an internal attachment coordinate. The ordinary origin
selectors, registry and `soc.host_allowed(.X, ...)` keep their existing hosts.

For each required phase call `x.account_bind_upload(env, need, final, a)`,
supplying an exact right and grant plus the original target, root and bounded
cost from policy. Destroy the returned binding with `sa.binding_destroy`.
Include its identity and generation, and the required upload right even where
an existing right has no separate wire, in the plan's checked commitments.

Set `Wire.x_upload` to `.Initialize`, `.Append`, `.Finalize`,
`.Status`, or `.Metadata`, with authority `soc.X_LEGACY_UPLOAD_HOST` and a
response limit up to 1 MiB. Preview can seal a credential placeholder with
header `Authorization` and prefix `OAuth `. For an actual wire, pass an empty
credential slot to `x.account_sign_upload(env, binding, &wire, a)`. It leases
and signs the exact request and installs the protected header. Keep the
returned secret alive until the exchange returns and then destroy it.
Revalidate all contributing bindings throughout host authorization, including
`Authorization.x_upload`, exact wire and the phase right. Keep the final
post on its API audience and sign it separately.

## Attaching processing to a shared plan

Set `Plan.materialize_prefix` in place of `Plan.materialize` and provide
`Plan.processing`, `Plan.build_check`, and `Plan.match_check`. The prefix
slice is read-only and borrowed synchronously. Each `Phase_Result` contains
the correlation, verified evidence and cumulative acknowledged bytes of one
Complete phase, in sealed phase order. Phase scratch and its wire storage
remain live only through that phase. Copy projected public output into
invocation-owned storage before returning from the matcher.

For example, with INIT, one APPEND, FINALIZE and publish, use one
`Processing_Step` at ordinal 3. Seal the status access as X operation 78,
with the exact separately bound right and the plan's aggregate generation,
the chosen upload host, at most ten polls and a 1–5 second post delay ceiling
(1–60 for DMs). The optional `check_delay` reads the initial pending reply's
delay. The ordinary configured initial delay is used for reopened reads.
The check builder receives the verified media ID and must return a
credentialed bounded GET with that ID as both correlation and query
coordinate. A pending matcher must return that exact correlation, nonzero
evidence, and its checked delay. The matcher reports Effect after positive
processing evidence and No_Effect for a verified terminal failure. Invalid
or ambiguous results leave the recorded Pending unresolved.

Processing records use an authenticated journal version. STATUS checks are
charged durably for the ordinal before they can dial. A Pending resolution
parents to the authenticated receipt. Live execution can continue only with
a durable Complete resolution and a fresh authorization check. Explicit
`soc.reconcile_processing(ctx, plan, id, out, a)` reconstructs the exact
plan digest, checks Reconcile authority and never sends a suffix. It can also
resolve an opted-in single-phase standalone FINALIZE (54). Ordinary
`soc.status` only reads the journal. A Complete resolution at an intermediate
ordinal gives Partial if the next claim is absent. Claims for missing,
Unknown or Unsent receipts keep the existing claim-parented terminal
resolution rule. Approvals and journal records from ordinary plans retain
their original format and commitments.

The integration owner wires the account host, X grant composition, CLI and
saved entry points. The media owner supplies typed request, result and
processing callbacks using the same plan builder for issue, bind and apply.
These paths still need the coordinated native and formal acceptance gates.
