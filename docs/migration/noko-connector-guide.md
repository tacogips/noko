# Writing a service connector

Read `docs/migration/noko-connector-base.md` for the invariants. This page is what a connector slice needs.
See [Connectors](../connectors.md) for user-facing terminology, commands and account setup.

## The four packages

- `odin/connectors/secret`: a `Secret` that does not print and is zeroed on destroy.
- `odin/connectors/transport`: the one HTTPS client. Do not call `vendor/odin-http-client` or TLS from a connector.
- `odin/connectors/auth`: the one private credential store, with one refresh per account across processes.
- `odin/connectors/registry`: one `family_<name>.odin` per connector family.

Add your family file and your package `odin/connectors/<name>/`. Do not edit another family's file.
For a new CLI command word, wire the route in `odin/cmd/noko/main.odin`.
Before advertising a surface, verify its route, handler and authorization with a consumer test.
Family registration describes operations and their requirements.

## A family file

This abbreviated example shows the family shape. The
[shipped Notion family](../../odin/connectors/registry/family_notion.odin) also
allows two file hosts for transport and restricts credentials to `api.notion.com`.

```odin
package connector_registry

@(private = "file")
notion_hosts := [?]string{"api.notion.com"}

@(private = "file")
notion_operations := [?]Operation{{"page_get", .Read, "read_content"}, {"page_update", .Write, "update_content"}}

@(private = "file")
notion := Family {
	id                = "notion", // also the store's service name
	title             = "Notion",
	hosts             = notion_hosts[:],
	credential_hosts  = notion_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations        = notion_operations[:],
}

@(init, private = "file")
register_notion :: proc "contextless" () {
	add(&notion)
}
```

`registry.find` returns nothing while `registry.validate()` fails, so a mistake in any family file disables all of them. `registry_test.odin` checks the shipped table. A row is data: it grants nothing.

## One fetch

```odin
family, found := registry.find("notion")
store, st := auth.open(store_root, false) // an absolute path without links
defer auth.close(&store)

lease, ast := auth.acquire(&store, {
	service = family.id, account = account,
	now = now_seconds, refresh = refresh_notion, cancelled = was_cancelled, ctx = &state,
})
if ast != .Ok {return report(auth.status_text(ast))}
defer auth.lease_destroy(&lease)

client: transport.Client
if code := transport.client_open(&client, {hosts = family.hosts}); code != .None {return report(transport.code_text(code))}
defer transport.client_close(&client) // after every response is destroyed

limits := transport.default_limits()
limits.body = 1 << 20
limits.attempts = 3
resp, f := transport.perform(&client, {
	method = .GET,
	url = url, // never a secret in it
	limits = limits,
	cancel = &cancel,
	credential = transport.Credential{
		host = family.credential_hosts[0], header = family.credential_header,
		prefix = family.credential_prefix, value = lease.access,
	},
})
defer transport.response_destroy(&resp)
```

`perform` answers in two parts:

- `f.code != .None`: no usable response. `f.delivery` says whether a write may have happened (`.Unknown`); do not repeat such a write without an idempotency key. `Rate_Limited` carries `f.retry_after` in seconds.
- `f.code == .None`: `resp.status` is the HTTP status, including 3xx (with `redirects = 0`), 4xx and 5xx. Check it.

The refresh callback gets the stored `Grant`, posts to the token endpoint through `transport` and fills `Refreshed` with new secrets, which the store takes over. Return `.Rejected` when the service refuses the grant (the account then needs a new sign-in), `.Failed` for anything temporary.

A service that says with 429 that it did not carry a request out: set `repeat_refused` on a write and give it `attempts`. It is then sent again after 429 only, whatever the method, never after a lost connection or a 5xx.

**On 401:** if the operation allows replay, acquire another lease for the same
sign-in. Pass the rejected lease's generation as `rejected` and its login as
`bound`, and preserve the original scope checks. Retry once after acquiring a
usable lease. For Google connectors, use `google.lease` as described below.

## Paging, downloading, sending

- **Pages:** `pager_open(&p, max_pages, max_bytes)`, then after each page `pager_advance(&p, next_cursor, u64(len(resp.body)))`. Go on only for `.More`. `.Cycle` and `.Limit` are errors, not the end.
- **Download:** `transport.download(&client, request, path)` streams into a new `0600` file and renames it into place. The target must not exist, unless the last argument `replace` is true and the target is a regular file, which then stays whole until the new body is complete. Success is `f.code == .None && status == 200`; any other status leaves no file.
- **Idempotent send:** set `Request.idempotency_key` to a value you stored before the first attempt, and `limits.attempts` above 1. Without a key, a POST is sent once.
- **Redirects** are off by default. Turn them on only for reads that need them. The credential never follows to another authority.

## Configured hosts

A family with `configured_host = true` (`matrix`, [noko-matrix.md](noko-matrix.md)) lists no host: the caller takes it
from the operator's configuration, checks it with `registry.valid_host` and opens the client for that host only.

## Public pages

A reader of the public web registers a family with `any_host = true` and no
hosts or credential, and opens the client with `any_host`. `Request.gzip` asks
for one gzip coding and returns the body compressed, so the caller bounds the
inflated size. `noko web` (`odin/connectors/web`,
[noko-web-fetch.md](noko-web-fetch.md)) is that reader; reuse it rather than
write a second one.

## Data on this Mac

A family that reads data on this Mac registers `local = true` and no host,
credential host or credential header; `local` and `any_host` together are
refused. It opens no client and stores no credential: macOS asks the user for
each permission. `noko apple` (`odin/connectors/apple`,
[noko-apple-read.md](noko-apple-read.md)) is the first such family. A failed
change of local data reports `write_outcome`, `not_dispatched` or `unknown`
([noko-apple-write.md](noko-apple-write.md)).

## An address the user typed

`Options.endpoint` opens a client for one authority that the user named, such as
a trace collector. Make it with `transport.endpoint_of(url)`. The client allows
private addresses and any port on that authority. Plain HTTP requires a loopback
literal, and the client refuses redirects to another authority. It takes no
credential and excludes `hosts` and `any_host`. The zero `Endpoint` reaches
nothing. Never fill it from anything but the user's own input: a service or a
page must not choose the address.

For [run traces](noko-otlp-traces.md), `OTEL_SDK_DISABLED=true` disables export.
When `NOKO_OTEL_ENDPOINT` is set, it supplies the base URL, and an empty value
disables export. When it is unset, `OTEL_EXPORTER_OTLP_ENDPOINT` supplies the
base URL if set. The exporter removes trailing slashes from the base path and
appends `/v1/traces`. It maps plain HTTP `localhost` to `127.0.0.1` before
opening the endpoint. Remote collectors require HTTPS.

## Checklist

- No secret in a URL, argument, environment variable, log line or error.
- `Send`, `Write` and `Delete` need their own permission; a read grant never writes.
- No model name is hardcoded (`noko-model-discovery.md`, `noko-custom-models.md`). Agent steps keep full access as the default (`noko-full-access.md`).
- Tests fill `Options.test` (`Test_Setup`) and talk to `127.0.0.1` only; see `tests/connector_base`. No command fills it.
- Add your own gate and leave `verify:connector-base` as it is.

## Google accounts

`noko google auth` manages sign-in and accounts for Gmail, Docs and Calendar.
These connectors ask `odin/connectors/google` for a lease. That package handles
refresh. See the [Google account guide](noko-google-auth.md).

```odin
env := google.Env{store = &store, client = &google_client, cancel = &cancel, now = now_seconds, ctx = &state}
lease, st := google.lease(&env, account, {.Gmail, .Reader})
if st != .Ok {
	// google.message(&text, st, account, needs) names the command to run.
}
defer auth.lease_destroy(&lease)
```

Open `google_client` with the hosts of `registry.find("google")`. Use the
connector family's hosts for its own client. To renew a rejected token, pass
the rejected lease's generation as `rejected` and the original lease's login as
`bound` to `google.lease`. Keep the same access requirement and pass any required
literal scope as `literal`. A replacement sign-in returns `.Replaced` before
its token is used or refreshed. Replay an operation only if its delivery rules
allow it.

The store is `HOME/.noko/nokoapp/credentials`. List the Google accounts with
`noko google auth accounts`.

## Google connector commands on macOS

- `noko gmail` reads mail with Gmail reader access. Draft commands require
  `gmail:draft`. Sending requires `gmail:sender` and `--allow-send`.
  See the [read guide](noko-gmail-read.md) and [write guide](noko-gmail-write.md).
- `noko gdocs` reads and changes Docs, Sheets and Drive. Each operation requires
  reader or writer access for its product. See the [read guide](noko-gdocs-read.md)
  and [write guide](noko-gdocs-write.md).
- `noko calendar` reads and changes Google Calendar with Calendar reader or
  writer access, according to the operation. See the [Calendar guide](noko-calendar.md).

### Google Service

The shared `odin/connectors/google` package manages Google accounts and
leases. `odin/connectors/googleservice` implements the Cloud operations in
`noko connector google-service --help`. Each request selects one account
and names its exact operation grant. Changes need a five-minute plan and
separate confirmation. Stored workflow previews also bind the snapshot
and step. See [Google Service](../connectors.md#google-service) for the
22 operations, role selection, examples and recovery after an interruption.

## S3 accounts

`noko storage s3 login` reads the key JSON from standard input. The saved
account sets the endpoint, region, bucket, key prefix, rights and object size
limit. Rights default to read. Put and delete each require their own right,
and object keys and listing prefixes must stay within the account prefix.

The S3 client passes a one-entry host list built directly from the saved
account to transport. The endpoint requires HTTPS and a lowercase dotted DNS
name without a port. An optional base path must pass validation. The store uses
service `s3`, and the secret access key signs requests locally. See the
[S3 guide](noko-s3-live.md).

## GitHub package sources

For a public GitHub repository or tree URL, `noko package` uses an anonymous
archive fetch restricted to `github.com` and `codeload.github.com`. The package
store also accepts local sources. See the [GitHub package guide](noko-package-github.md).
