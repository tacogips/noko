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

## Production composition

`cmd/noko/gmail_workflow_darwin.odin:gmail_workflow_adapter` binds
the following package-level procedures when compiled into `cmd/noko`:

```odin
gmail_workflow_collect :: proc(ctx: rawptr, work: ^rh.Native_Gmail_Work) -> (rh.Native_Gmail_Collection, rh.Native_Result)
gmail_workflow_draft_approval :: proc(ctx: rawptr, view: fp.Gmail_View, binding: rh.Native_Gmail_Binding, preview: rh.Native_Connector_Preview,
                                      apply, confirm: string, fresh: bool) -> ([32]u8, bool)
gmail_workflow_draft :: proc(ctx: rawptr, work: ^rh.Native_Gmail_Work) -> (rh.Native_Gmail_Draft, rh.Native_Result)
```

D supplies the collection procedure. E supplies both draft procedures.
The callbacks receive a nil context in the CLI and acquire their own
synchronous owners. The CLI
installs registry acceptance and the nonsecret binding callbacks for
both catalog launch and saved-run reopen. These callbacks identify the
private app, credential root and Google subdirectory by device and
inode. They never lease or refresh during admission.

E's preview uses `gmail_workflow_binding(nil, op, view)` after checking
the typed draft step and local authority, and authenticates the exact
review with the independently loaded binding. Use the host's
`gmail_workflow_lease(work, oauth_client, rejected)` to pin the first
lease and refresh to that same login and exact scope set. The caller
destroys the returned lease. Its access token is borrowed only for the
request. `gmail_workflow_lease_live(work, &lease)` checks scope, login,
generation, expiry margin, private roots and current worker authority
at use. Use it for send admission and again before committing effects.
The refresh client must be configured for the fixed Google OAuth token
endpoint.

D constructs a `gmail.Request` from the typed view with `.Collect` or
`.Resume`, `account`, `q`, `first`, and `has_q = true`. The helpers
`gmail.required_grants`, `gmail.authority_of`, `gmail.execute` and the
existing collection store own mailbox behavior. Keep the adapter's
deadline within the work deadline and `runhost.GMAIL_READ_LIMIT` for
each read. Construct expiring grants under principal `google`. Preserve
the existing page projections and checkpoints.

C's offline driver substitutes only the catalog-selected bytes at the
runhost boundary and typed effect callbacks. It exercises the production
public catalog start, saved-run reopen, consumed ticket, bounded receipt
and crash recovery. The stock CLI covers real catalog registration,
export, stale head, help and local refusals. The driver does not stand
in for D's mailbox protocol or E's authenticated durable intent tests.
### Collection composition

`gmail_workflow_effects()` installs `gmail_workflow_collect` for both stored
launch and workflow resume. Keep its `collect` field when adding E's
`approval` and `draft` callbacks. The callback calls
`gmail.collect(^gmail.Env, gmail.Request) -> (gmail.Collection_Report, gmail.Status)`.
The caller supplies the private directory and synchronous job and lease
fences. The report is copied by value. All borrowed data ends at return.
The adapter uses the frozen Gmail binding from admission for the first lease,
refresh, transport and the local checkpoint. There is no origin or preparation
change for D.

## Reviewed draft adapter

The Darwin composition installs `gmail_workflow_draft_approval` and
`gmail_workflow_draft` in `gmail_workflow_effects()`. Preserve these fields
when merging the collection callback. The Gmail connector family uses the
shared `connector_cli_add` table. Its exact verbs are listed above.

`connectors/gmailwrite.prepare_reviewed` takes at most 64 KiB of exact mail
bytes. It returns one frozen JSON request owned by the supplied allocator.
Wipe and free the original slice after use. The Darwin
`gmailwrite.send_reviewed` borrows those bytes, the bearer and the admission
callback for one synchronous POST. Call it from the physical worker after
durable exclusive consumption. The caller retains the cancellation, live
authority and receipt obligations. Its outcome carries a bounded, copied
draft ID only for a checked response.

The typed records in `connectors/gmailwrite/intent` bind the version, exact
request digest and length, role scopes, saved catalog identity, step,
account, login and private directory identities. The dispatch marker binds
the policy seal and physical ticket, including run directory device and
inode. The receipt authenticates the result against that exact marker.
An expired or consumed preview can still authenticate a saved run, while
fresh admission requires the current time and the intact, unused request.

The transport fixture sits in the command test file and supplies only
loopback TLS clients. `tests/catalogparity/gmail_workflow.py` drives the
installed CLI and that test fixture. The external Odin consumer in
`tests/catalogparity/gmail_native` exercises the public draft preparation
and authenticated storage APIs. The coordinator runs these tests and the
existing direct Gmail, Google Service and workflow gates.
