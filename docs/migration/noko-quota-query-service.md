# Serve subscription quota on loopback

```sh
noko serve --help --quota
noko serve --profile SERVICE --profile-dir ROOT --graphql-quota-fd N --port 0
```

Launch from a trusted local process that owns a private profile catalog and
supplies a dedicated inherited read pipe on descriptor 3 through 2147483647. The
launcher writes one bounded [quota grant frame](quotaquery.md#local-authority-and-profile-changes)
and closes the writer. Each row delegates one catalog member, vendor and
source to SERVICE until the row's monotonic expiry. The frame carries the
member generation and catalog revision. A service partition can differ from
the catalog's active member. An active member still needs its own delegated row.

Supply each launch option once. The quota mount defaults to `127.0.0.1:8787`.
The optional `--host` accepts only `127.0.0.1`. Use `--port 0` as shown to
let the operating system select a free port.
Other resource flags and the instance writer, worker, settings and device
authorization environment grants cause a usage error, including when those
environment variables are empty. The process exits before readiness if the
grant cannot be opened. Discovery and the readiness line use the ordinary
loopback serve protocol.

Send JSON to canonical `POST /graphql` with the bearer from this instance's
private discovery record and the local Host header. Any supplied profile
header identifies SERVICE. The query's `profile` identifies the subject in
the grant.

```graphql
query {
  subscriptionUsage(profile: "blue", vendor: "muse-acp", source: "allowance")
}
```

`profile`, `vendor`, and `source` are required strings. `protocolVersion`
defaults to `"1.0"`. The supported pairs are `claude-code/oauth`,
`codex/wham`, `codex/session`, `muse-acp/allowance`, `kiro-acp/text`,
`gemini/status`, and `antigravity/status`. The schema exposes only this
GraphQL root and accepts one included, unaliased selection of it. Paths,
accounts, grant identifiers and process settings come from local launch
authority. They have no request arguments.

A successful reply contains the JSON object at `data.subscriptionUsage`.
It includes the vendor, status, measured sample, and optional headroom.
The sample gives its source, observation and receipt times, freshness,
measurement windows and optional credits. Absent measurements are null.
A stale sample retains its recorded values. A credit-only result has null
headroom. The times and scaled measures are exact JSON integers.
An admitted quota error returns `data: null` with a fixed
`errors[0].extensions.reason` matching the subscription-usage CLI code.
Admission and framing errors use the existing loopback HTTP responses.

Each admitted poll can start one acquisition. Request validation and sizing
start none. The service supervises acquisition through the request deadline,
transport failure, or shutdown and joins the worker before completing the
attempt. Finish sending a request normally and keep the connection open for
the response. Poll again for a new sample. After grant expiry or catalog
replacement, relaunch with fresh local authority. A restart requires a new
pipe and issues new discovery authority.
