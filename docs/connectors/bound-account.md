# Bound connector accounts

For a connector that supports bound accounts, supply the account alias and a private `--policy FILE` for the role you intend to use. Keep separate aliases for Wrike reader, writer and admin, for distinct Resend roles, and for Google Document OCR reader, writer and deleter. Google Storage reader uses its own alias. OAuth scopes and an API key describe provider access. The saved policy also requires an exact Noko operation and limits its targets and inputs.

Use a regular owner-only file under the approved private root. The family checks the policy version, local owner, root identity, account, role, subject, exact HTTPS origin, allowed operations, targets and limits. It canonicalizes the policy before login. The file is login input. To change authority, sign in again with the updated policy. Plans from an earlier login or generation must be prepared again.

Use explicit account and operation grants for each command. A plan, a stored receipt or a wider provider scope conveys no extra rights. Inspect status using the family command and use the same profile for refresh and logout. Status output should show the role, state and expiry and omit the raw policy and credentials. If a login or refresh reports an uncertain store result, stop the current attempt and inspect the account afresh before trying any operation.

## Shared Odin API

Wrike uses service `"wrike"` and Resend uses `"resend"`. Both pass an empty `indexed_subject`. Google Document OCR and Google Storage use service `"google"` with indexed subjects `google-document-ocr:reader`, `google-document-ocr:writer`, `google-document-ocr:deleter` and `google-storage:reader`. The Google role owner registers those four subjects at codes 5–8 with their exact scopes. Codes 1–4 retain the existing Google Service contract.

The following example assumes the host owns the open `auth.Store`, provider callbacks and validated login facts. The family validates the policy bytes from inspection and returns the canonical bytes for the specific operation before calling `acquire_for_operation`. It also enforces the approved credential kind, client/host pins, exact provider scope, deadline and cancellation at every boundary.

```odin
package bound_account_example

import auth "noko:connectors/auth"

save_login :: proc(store: ^auth.Store, service, account, canonical: string,
                   grant: auth.Grant, before_exchange: auth.Observed) -> (u64, auth.Status) {
    if canonical == "" {return 0, .Invalid}
    approved := grant
    approved.policy = canonical
    return auth.put(store, service, account, approved, observed = before_exchange)
}

inspect_profile :: proc(store: ^auth.Store, service, account, indexed_subject: string,
                        allocator := context.allocator) -> (auth.Summary, auth.Status) {
    if indexed_subject != "" {
        return auth.inspect_indexed(store, service, account, indexed_subject, allocator)
    }
    return auth.inspect(store, service, account, allocator, include_policy = true)
}

acquire_for_operation :: proc(store: ^auth.Store, acquire: auth.Acquire,
                              expected: auth.Policy_Binding,
                              indexed_subject: string) -> (auth.Lease, auth.Status) {
    request := acquire
    request.policy_binding = expected
    request.indexed_subject = indexed_subject
    // request.cancelled can include both cancellation and deadline checks.
    lease, snapshot, st := auth.acquire_with_summary(store, request)
    defer auth.summary_destroy(&snapshot)
    if st != .Ok {return {}, st}
    if !auth.matches_policy_binding(expected, snapshot) ||
       lease.login != snapshot.login || lease.generation != snapshot.generation ||
       lease.expires_at != snapshot.expires_at {
        auth.lease_destroy(&lease)
        return {}, .Conflict
    }
    return lease, .Ok
}

refresh_profile :: proc(store: ^auth.Store, acquire: auth.Acquire,
                        expected: auth.Policy_Binding, indexed_subject: string) -> (u64, auth.Status) {
    if expected.generation == max(u64) {return 0, .Invalid}
    request := acquire
    request.policy_binding = expected
    request.indexed_subject = indexed_subject
    request.force = true
    lease, snapshot, st := auth.acquire_with_summary(store, request)
    defer auth.lease_destroy(&lease)
    defer auth.summary_destroy(&snapshot)
    if st != .Ok {return 0, st}
    next := expected
    next.generation += 1
    if !auth.matches_policy_binding(next, snapshot) ||
       lease.login != snapshot.login || lease.generation != snapshot.generation ||
       lease.expires_at != snapshot.expires_at {
        return 0, .Conflict
    }
    return snapshot.generation, .Ok
}

revoke_profile :: proc(store: ^auth.Store, service, account: string, seen: auth.Summary,
                       expected: auth.Policy_Binding, remote: auth.Revoke_Proc,
                       callback_context: rawptr) -> auth.Status {
    observed := auth.Observed{seen.state, seen.generation, seen.login}
    return auth.revoke(store, service, account, remote, callback_context,
                       keep_on_failure = true, observed = observed, policy_binding = expected)
}
```

- Before starting login, inspect the alias and capture `auth.Observed{state, generation, login}`. Use `auth.Observed{}` only on `.Absent`. For Google, use `inspect(..., include_policy = true)` to observe an alias without requiring an active role index. Check whether the existing alias belongs to the same family role before exchanging credentials. Pass the unchanged observation to `put`. On conflict, start a new observed login. Use the family codec to validate local policy before provider I/O and validate the provider's returned facts before saving. The subject comes from those validated facts or the explicit opaque-key tenant. For indexed Google it is the literal indexed role, and the family binds the provider account identity in its own policy.
- Before acquisition, inspect the role, check `.Active`, exact subject and provider scopes, authorize the target and limits in the returned policy, and create `auth.Policy_Binding{subject = expected_subject, policy = canonical, login = seen.login, generation = seen.generation}`. Check a previously frozen login and generation before building the request. Pass the exact account, subject, policy and expected generation. Set `Acquire.now` to the Unix clock. A static credential can leave `Acquire.refresh` nil. Use `Acquire.allows` for exact scope checks on the loaded record, including the locked reload. Use `Acquire.force` for explicit refresh and `Acquire.rejected` for the generation the peer rejected. The binding and callback state are borrowed until the acquisition returns.
- A successful refresh returns an owned lease and summary with the new generation. An explicit refresh command may report the resulting generation after verifying the subject, policy, login and paired lease. An operation prepared with the previous generation stops before dispatch. A later operation starts with a fresh inspection and approval as applicable. Before every request and result publication, recheck the binding, expiry, deadline and cancellation with the service's own authority checks.
- The caller destroys inspection summaries with `summary_destroy` using their original allocator and leases with `lease_destroy`. Treat `Summary.policy` as private. Ordinary `inspect` refuses policy-bound profiles with `.Conflict`. Refresh and revoke callbacks borrow the grant only during the call. Revocation may use a nil callback for local logout. For rejected or revoked Google profiles inspect with `include_policy = true` and validate the same bound subject and policy; active Google profiles also require their role index.
- Auth enforces single-line UTF-8 text and a 16 KiB bound on each field, including canonical policy, and 96 KiB for the framed record. Family codecs own the schema and canonicalization. The Wrike token record input has its separate 1 MiB outer limit before parsing. Auth stores the policy and credentials in the same synced private replacement. Existing v1 and v2 records continue through their existing acquisition path. Bound acquisition requires the bound format and the exact validated snapshot.
