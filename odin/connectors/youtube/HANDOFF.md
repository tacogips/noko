# YouTube native handoff

The pure `spec` package owns the canonical operation vocabulary. IDs 1–6
use a reader binding and IDs 7–11 use a writer binding. The local `auth`
route selects a profile explicitly. Its commands never confer operation
rights. Ordered query pairs are equality-sensitive.

Saved query operands use an ordered object with the provider parameter
names. The historical `list` selector uses the canonical `subscriptions`
grant. Collect uses an `input` file reference. Writes use lower camel case
operand names (including `expectedChannel`) with `input` a checked file reference
for uploads. The explicit writer profile encodes force-ssl for saved
steps. Each writer additionally requires a separately authorized
`channels` reader grant and caption/privacy require a `videos` related
grant on that reader alias. File steps require exactly their input path.
Apply asserts the expected channel and, for privacy, the requested status.

An upload preview commits the private session creation and every bounded
range. The first receipt must identify the fixed-audience session, each
intermediate receipt must acknowledge the exact prefix, and the last
receipt must identify a private video belonging to the expected channel.
A lost final response cannot authorize another PUT. Status does not
publish a saved host result.
