# Social account handoff

Import `connectors/socialauth` in the family host. Supply a trusted `Catalog`
adapter over the family's closed spec table. It must check profile, origin, ID
and canonical name against an executable row, including the exact role. For
example, map a resolved X reader `account_me` into `Right` and return false
for that same ID paired with `posts`. Deny unknown rows, schema-only entries,
wrong roles and aliases supplied as grants.

The lifecycle signatures for the shared host are:

```odin
policy_encode(p: Policy, catalog: Catalog, allocator := context.allocator) -> (string, auth.Status)
policy_decode(text: string, owner: string, catalog: Catalog, allocator := context.allocator) -> (Policy, auth.Status)
policy_destroy(p: ^Policy, allocator := context.allocator)
observe(env: ^Env, profile: Profile, account: string) -> (auth.Summary, auth.Status)
login(env: ^Env, approved: Policy, supplied: auth.Grant, observed: auth.Observed) -> (u64, auth.Status)
logout(env: ^Env, profile: Profile, account: string, expected: auth.Policy_Binding, remote: auth.Revoke_Proc = nil) -> auth.Status
bind(env: ^Env, need: Need, allocator := context.allocator) -> (Binding, auth.Status)
binding_destroy(binding: ^Binding)
binding_snapshot(binding: ^Binding) -> auth.Policy_Binding
lease(env: ^Env, binding: ^Binding) -> (Lease, auth.Status)
lease_secret(lease: ^Lease) -> secret.Secret
lease_destroy(lease: ^Lease)
revalidate(env: ^Env, binding: ^Binding) -> auth.Status
refresh(env: ^Env, profile: Profile, account: string, expected: auth.Policy_Binding) -> auth.Status
```

Bind each separately authorized phase and each secondary account. Match the
declared and granted ID and name, account, target, origin, credential kind,
root and requested ceilings before opening a lease. An empty target or root
requires a literal empty entry in the corresponding list. Preview binds local
metadata and may use separately authorized preflight. Family owners check
provider targets, file handles, transport audience and transition evidence.
Before each send and publication revalidate every participating binding.

Use `binding_snapshot` to seal login, generation and canonical policy bytes
in the existing family approval. The returned strings borrow the Binding.
Release the lease after the synchronous request. Never expose its value in
output or retain it after destroy. A refreshed generation requires new
authorization before dispatch. Use a separately pinned alias and grant for
an application, signing or verification credential with a different audience.

Use `binding_identity` to borrow the approved issuer, provider subject,
client, and scopes. Confirm family-specific accounts and resources with the
corresponding typed provider check before use. Match the same provider
identity before using an independently pinned supplemental login.

Supply `Env.scopes_allow` for an operation with provider-specific scopes. The
adapter checks the exact role, origin, credential kind, operation and scope
set. Google bearer and the two Threads bearer tiers have fixed scope sets.
Signers and application or webhook secrets require the installed verifier for
that credential kind. A failed or ambiguous refresh that may have rotated a
secret must return `.Rejected`; a definite pre-send failure may return
`.Failed`. Run provider callbacks on the foreground with the same active
gate and deadline. They cannot recursively inspect the locked account.

Use `parse_auth` and `run_auth` after the family has selected its `auth`
subcommand. The installed `Private_Login` callback receives only the chosen
profile and alias. It obtains the independent owner policy and secret via the
private channel, then calls `login` or `google.social_sign_in`. For deliberate
Google access-token import and refresh use `google.social_provider` with the
same account gate. The pure help path accepts an empty auth command or
`--help`. Help and invalid grammar require no credential store.

Policy encoding returns one caller-owned string. Decoded policy fields borrow
the encoded bytes and `policy_destroy` frees the three decoded vectors.
An observed summary is owned by the caller and uses `auth.summary_destroy`.
A `Binding` and `Lease` are single-owner values. The gate context, store and
provider context belong to the host and outlive each synchronous call.

Examples of expected refusals:

- An X `account_me` need with the `posts` grant fails before credential I/O.
- A Google Ads writer cannot bind an Ads reader alias, even though the two
  OAuth scope sets are identical.
- An Instagram read alias for `graph.instagram.com` cannot lease a token for
  `graph.facebook.com` or a resumable upload. A separate upload audience
  requires an approved writer policy, matching identity and family-owned
  session evidence.
- A TikTok campaign grant for advertiser `123` refuses advertiser `456` unless
  the latter was explicitly included in the owner-approved policy.
- A callback using a binding sealed before refresh or logout cannot send or
  publish. Reopen the account and acquire new operation approval.
