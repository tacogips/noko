# Native typed decision exchange

Use `noko ai decide-public --help` for the standalone command syntax. Each
invocation requires explicit public consent, an independently configured
destination and request commitment, and an inherited private credential
pipe. Supply a credential for the authorized provider, operation, model,
workspace and generation. The pipe must end after one token of 1 to 4096
visible ASCII bytes. A colon, space or newline makes the token invalid.

| Provider | Route | Exact base | POST path |
| --- | --- | --- | --- |
| `openrouter` | `decisions` | `https://openrouter.ai/api` | `/api/alpha/decisions` |
| `openrouter` | `extractions` | `https://openrouter.ai/api` | `/api/alpha/extractions` |
| `typesafe` | `decisions` | `https://api.typesafe.ai/v1` | `/v1/systemone` |

The exchange validates the committed UTF-8 input and exact model before it
asks the host to consume the credential. Decisions take a nonblank string
state and keyed questions. OpenRouter extractions take a nonblank string
state and keyed text or list-of-text fields. Locations are zero-based Unicode
scalar offsets with an exclusive end. List items may have null locations.
The request input and the serialized POST are independently limited to
65,536 bytes. The response is limited to 1 MiB and the output line,
including its final LF, to 65,536 bytes.

A successful exchange requires one HTTP 200 frame, a graceful end to the TLS
stream, successful cleanup and a valid result. The output contains the exact
model and sorted answers. OpenRouter supplies usage on success. System One
can omit usage. If the command returns a nonzero exit status, discard stdout.
An interrupted invocation can leave the provider outcome unresolved if any
request bytes may have reached it. The transport sends at most one POST per
invocation.

The original `noko ai decide` remains the credential-free synthetic loopback
command. Its grants, public chat grants and workflow grants cannot authorize
these typed HTTPS destinations.
