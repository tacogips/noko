# Saved Docs, Sheets and Drive

A saved step uses an exact qualified operation and an explicit Google account.
Use `noko connector docs --help --operations` to list Docs operations, or
`noko connector docs document_update --help --operation` for one operation's
role, effect and options. Sheets and Drive use the same help forms with their
family names. The existing standalone `noko gdocs` help and defaults still
apply to standalone commands.

For example, a `docs.document_update` step can name a document and insert
literal text with operands `{"document-id":"DOC","text":"Planning"}`. Sign in
to the matching Docs writer role under the step's account alias. Review the
saved change from its selected catalog snapshot and ordinary step.

```sh
noko connector docs document_update --account docs-writer --grant document_update \
  --plan --snapshot "$SNAPSHOT" --step "$STEP"
```

The private preview identifies the account, resource, request method, body
and upload digests, sizes, confirmation and expiry. It expires after five
minutes. Keep the apply ID and confirmation from this review together.

```sh
noko workflow run --store "$RUN_STORE" --run-id "$RUN_ID" \
  --catalog-snapshot "$SNAPSHOT" --authorize-launch \
  --connector-grant docs.document_update@docs-writer \
  --connector-apply "$APPLY_ID" --connector-confirm "$CONFIRM"
```

For resume, use the original store, run ID and authorization tail beginning
with `--authorize-launch`. The saved snapshot is already pinned.

```sh
noko connector docs document_update --account docs-writer --grant document_update \
  --status "$APPLY_ID"
```

Status checks the original bound login and local evidence. `Unknown` means
the evidence does not resolve the effect. `Accepted_Unread` means Google
accepted the change and its response could not yield a usable workflow
result. An interrupted or consumed approval cannot dispatch another request.

Sheets POST reads such as `sheets.spreadsheet_filter` use the Sheets reader
role. A local input named in operands carries its exact lowercase
`inputSha256` and requires the matching `--connector-read-grant` wherever
the step is authorized. Drive media output requires the exact
`--connector-create-grant`. To replace an existing regular file, also
declare `overwrite: true` and supply `--connector-overwrite-grant` for the
same path. Use a canonical absolute path in a private owner-controlled
directory. The saved worker checks the parent and target and serializes
saved replacements in that directory. A sink receipt reports bytes
written. A complete published file may exist even if directory sync or
receipt persistence failed. The original run never publishes it twice.

## Connector integration

Family workers pass `googledocs/spec.Selection` to
`googledocs.saved_paths` to validate shape before inspection and discover
the exact local path requirements. Use the closed `spec.ID` and
`spec.Option` values. Encode a switch as `flag=true` with empty value.
Compare paths against exact secondary grants at the host boundary.
`saved_input_open` and `saved_sink_open` take the paths and explicit
rights and verify pinned descriptors. Their close procedures report
failure. `saved_sink_parent` can identify a sink parent on reopen
without depending on the current target.

Pass the verified bytes, identities and sink description to
`prepare_saved(selection, inputs, allocator)`. `prepared_destroy`
releases the resulting owner. `saved_request` returns a borrowed
initial wire view with no authorization header.
`write_saved_preview` writes the private review after `review.save`
has succeeded. All inspection before acquisition is local.

The Darwin composer provides the verified app descriptor, a root-link
predicate safe under the credential lock, and fixed Google OAuth and
office HTTPS clients. `saved_account_open` pins its own credentials
and Google directory handles. `saved_principal` identifies the original
owner, product role and login for status. `saved_subject` takes the
host-framed preview and rights digests. The binding passed to the host
slot is `saved_binding(subject, approval)`, with zero approval for
reads. For mutations check the confirmation and use
`review.inspect(..., fresh=true, ...)` at execution admission.
`review.inspect_reopen` can compare the saved request commitment
using the original authenticated principal, preview and rights
without loading spent payloads. The host still checks its journal.

Use `execute_bound_saved` with the slot's binding, actual physical
ticket and current file and account handles. It checks the binding
before OAuth, pins acquisition and renewal to that login, revalidates
the lease on each request, consumes the approval before the first
mutation byte, and records effect evidence before returning success.
A worker maps the typed `Outcome`, including its `effect`, to its
host result. `execute_saved` is the lower-level hook for a composer
that provides the same checks through `Guard`. All operations borrow
the host storage and callbacks synchronously. The host must check
close results and its own final publication gate.

`connectors/productivityreview` is separate from existing Gmail and
Google Service intent stores. Office mutation identities are checked
against the typed office table. Calendar and Gmail supply their own
typed mutation validator at `open_at`. Store callers supply a
principal digest, exact policy and preview commitments, a typed
request commitment and the frozen body bytes. `save`, `inspect`,
`read_frozen`, `consume`, `dispatch_matches`, `finish`, `status`,
and `discard_body` retain only authenticated approval, dispatch and
receipt evidence after consumption or expiry. Status requires the
current principal and exact qualified operation. The consumed marker
is exclusive across processes and is never recycled.
