# Google Marketing native handoff

The pure `googlemarketing/spec` package owns IDs 1–42, exact names, roles,
targets and operand shapes. IDs index the enum table, and zero is reserved.
Validation operations have distinct grants and cannot mint an apply approval.
The AdMob NATIVE plan is local and has no executable mutation or saved row.

Use the family adapters in registry, flowplan, runhost and cmd/noko with the
shared social contracts. Ads requires a matching bearer and independently
pinned developer-token credential. A link uses manager admin, manager reader
and client admin authority. Lookup and acceptance must match the same exact
invitation and numeric link ID. Treat a malformed or missing acknowledgement
as unknown and stop at that phase. Never restart the invitation on ambiguity.
Use the shared journal for immutable preview, claims, receipts and status.

Standalone integration uses `parse`, `preflight`, `run`, `auth_args` and
`open_host`/`close_host`. `Host` borrows a social account environment and
a scoped effect context for a synchronous call. `bind` constructs a saved
identity from the decoded view, exact rights and sealed approval.
The family stores private approval timing and original launch identity
beside the shared evidence. The shared journal authenticates both before a
saved reopen succeeds.

There is one indexed role per alias. A manager link passes the client admin,
admin developer and lookup reader developer related grants in that order.
The third grant names `google-ads.manager-links.lookup`. The separate reader
grant also names lookup. The lookup developer policy has the Ads reader role.

The shared compiler must provide `social_literal_each_field` to the
family decoder. It receives a checked `Social_Literal`, visitor context and
a synchronous visitor with `(rawptr, string, Social_Literal_Kind, string)`
arguments and a boolean result. The cursor refuses non-objects, duplicate
members or malformed ranges. It passes checked names, decoded text and
exact source slices for number and object values. The supplied storage
must outlive the returned operands. The family decoder rejects unknown
fields and invalid kinds and uses the same operand validator as the CLI.

The shared host must join the Google Marketing view and grant arms, invoke
`googlemarketing_workflow_rights` for typed admission, and install the
three family workflow callbacks. The shared `social_workflow_preview`
router should route its Google Marketing arm to the same preview callback.
