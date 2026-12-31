# Threads native contract

The reviewed Threads row in the social-native design defines this package's scope.
The pure package supplies `ID`, `Operands`, `Row`, `lookup`, `row`, `saved` and
`target`. The operation spelling is literal `thread`. Saved literals use the
lower camel case keys in `LITERALS` and borrow the checked input. Account setup,
secret-bearing requests and webhook file inspection use standalone private paths.

A publish uses the writer alias and the exact container as its primary policy
target. It requires separately authorized container inspection and a matching
owner. All attempts to publish the same container for the same provider subject
use the same action identity, including after loss of acknowledgement or
presentation of another approval. Creation including auto-publication and
the moderation mutations use the existing shared durable effect executor.

Registry and the saved compiler import this spec only. The family host composes
socialauth and soceffects. The integrator owns the closed compiler, dispatcher,
selector and catalog switches referenced in SOCIAL-WORKFLOW.md. The coordinator
owns verification and the thread_container_once acceptance gate.

The command adapter exports the package-local `thread_workflow_preview`,
`thread_workflow_bind` and `thread_workflow_run` hooks. Wire the family
`.Thread` discriminant to `Thread_View` and `Thread_Grant` in the shared
switches and install those hooks in the service adapter.
`thread_workflow_rights` checks all surplus rights and assertions.
`creationReceipt` is optional for publish and requires `create@ALIAS`.
For auto-publication and cross-sharing, create requires `publish@ALIAS`.
Ordinary mutations require the exact standalone reader right lowered to
`Social_Rights.reader_account` and `reader_grant`.

The family-side approval coordinates carry the original issue and expiry
values. These values confer no trust and must match the shared sealed preview.
The stored saved-launch coordinate is checked against the authenticated
consumption record before reusing a consumed approval's identity. The result
of that check is used for binding only. The host remains responsible for
nonlaunching recovery and result publication.

The family package exposes `Host`, `catalog`, `build_wire`, `invoke`,
`bind_read`, `bind_approval`, `credentials`, `authorization_url`,
`verify_challenge`, `verify_file` and account provider callbacks. A wire
borrows an operation arena through its synchronous exchange. The host owns
the account store, journal directory and key, deadlines, cancellation and
private credential sinks. The fixture overrides transport only through the
scope of its host callbacks.
