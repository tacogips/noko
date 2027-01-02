# Destinations and trust for public typed decisions

The standalone `noko ai decide-public --help` describes the authorization
and private credential pipe required to send a public typed request. For each
provider and route, pass the exact base below to both `--endpoint` and
`--grant-endpoint`. The service grant must also match the request model and
the other invocation controls.

| Provider | Route | Base | POST path |
| --- | --- | --- | --- |
| `openrouter` | `decisions` | `https://openrouter.ai/api` | `/api/alpha/decisions` |
| `openrouter` | `extractions` | `https://openrouter.ai/api` | `/api/alpha/extractions` |
| `typesafe` | `decisions` | `https://api.typesafe.ai/v1` | `/v1/systemone` |

Use lowercase hosts and implicit HTTPS port 443. An explicit port, trailing
slash, query, fragment, userinfo, escaped path or alternate host causes
rejection. Each operation has its own transport destination and trust reply
identity. OpenRouter chat uses its established `/api/v1/chat/completions` row.
The separate `noko ai decide` command retains the explicit loopback test path.

The Darwin transport validates the entire bounded DNS answer and pins the
first address only when all records are public. The private trust helper
checks the certificate chain against system anchors and verifies the exact
TLS server name with external trust fetching disabled. A refused destination
or handshake sends no HTTP bytes. Another public decision requires a fresh
invocation and authorization.

## Native transport integration

Select `providertransport.Destination.OpenRouter_Decisions`,
`OpenRouter_Extractions` or `TypeSafe_SystemOne` from the independently
authorized provider and operation. Call `typed_uri_allowed(dest, req.uri)`
on the raw URI before the HTTP parser or reservation. At the parsed dial
boundary call `target_check(dest, target, "")`. The provider transport dialer
checks this target again before claiming the trust reservation or resolving.
These checks validate the destination. The caller must obtain authority and
bind the credential separately.

Use the existing session owner, borrowed dialer and release and supervision
sequence. The trust wire keeps the original byte width and existing values.
The three new tag bytes are 6, 7 and 8 in table order. The helper must echo the
exact tag, generation and attempt.
