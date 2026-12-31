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
