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
