# Native Gmail workflow integration

The compiler exposes `flowplan.Gmail_View` for `Gmail_Collect`,
`Gmail_Resume` and `Gmail_Draft_Create`. Its strings belong to the
compiled plan. Read operands are account, query and normalized first
(default 25). The draft carries account and lowercase mail SHA-256.
`runhost.native_gmail_preview` returns the typed view and pinned
snapshot, source, instance and step for an admitted catalog plan.
The preview borrows the plan and snapshot coordinate.

The local host installs `runhost.Native_Gmail_Adapter` in
`Native_Adapter.gmail`. Its synchronous callbacks borrow their inputs
until return. The owner and cancellation object live through physical
join. Each supported operation requires `accepts` and `binding`. The
selected read requires `collect`. Draft requires both `approval` and
`draft`. An uninstalled effect has no provider or storage effects.

- **D** implements `collect(ctx, ^Native_Gmail_Work)`. Select collect
  or resume from the typed operation. Return invocation page count,
  durable unique message count and completion as `Native_Gmail_Collection`.
  Reuse Gmail's native collection code and bounds. Use the private app
  identity, local owner, account and stable login for storage isolation.
  Check the existing collection head before acquiring a usable bearer on
  resume. Check deadline, cancel and live authority before lease,
  reservation, profile, each request, page commit and completion.
- **E** implements `approval(ctx, view, binding, preview, apply, confirm,
  fresh)` and `draft(ctx, ^Native_Gmail_Work)`. Approval is local and
  returns the authenticated commitment of the exact frozen intent. Fresh
  admission requires a current unused approval. Recovery verifies the same
  commitment even after expiry or consumption. The draft callback receives
  the physical ticket, run directory device and inode, policy seal, pinned
  preview, binding, and approval commitment. Recheck the tuple and durable
  exclusive marker before dispatch. Publish `Native_Gmail_Draft` only
  after persisting the checked receipt. Report uncertain consumption or
  delivery as `.Lost`. The result contains only a copied provider ID.
- Both effects use the host's pinned login for the first lease and any
  renewal. The full `live` callback rechecks local authority and identity.
  Use `active` while holding the credential lock and revalidate the
  bound record and exact scopes under that lock. A checked refresh may
  advance generation under the same login. Check the current generation
  again before sending or committing. Treat deadline equality as expired.
  Deadline and cancellation also apply to OAuth refresh.

Stored launches use one of `--connector-grant gmail.collect@ACCOUNT`,
`--connector-grant gmail.resume@ACCOUNT` or
`--connector-grant gmail.draft_create@ACCOUNT` with `--authorize-launch`.
Only draft takes `--connector-apply ID --connector-confirm DIGEST`.
Run takes `--catalog-snapshot TOKEN`. Workflow resume uses the saved
snapshot and the original authorization tail.

E owns the local preview commands and their registration:

```text
noko connector gmail draft_create --account A --grant draft_create --plan --snapshot TOKEN --step STEP --mail -
noko connector gmail draft_create --account A --grant draft_create --status ID
```

Keep the callback and outcome contracts in C. D and E supply the mailbox
and intent implementations under the limits in catalogparity.md.
