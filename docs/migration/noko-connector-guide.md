# Writing a service connector

Read `docs/migration/noko-connector-base.md` for the invariants. This page is what a connector slice needs.

## The four packages

- `odin/connectors/secret`: a `Secret` that does not print and is zeroed on destroy.
- `odin/connectors/transport`: the one HTTPS client. Do not call `vendor/odin-http-client` or TLS from a connector.
- `odin/connectors/auth`: the one private credential store, with one refresh per account across processes.
- `odin/connectors/registry`: one `family_<name>.odin` per connector family.

Add your family file and your package `odin/connectors/<name>/`. Do not edit another family's file. The one shared edit is a line per new command word in `odin/cmd/noko/main.odin`.

## A family file

`odin/connectors/registry/family_notion.odin`:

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

**On 401:** call `acquire` once more with `rejected = lease.generation`, send once more, then stop.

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
a trace collector (`noko-otlp-traces.md`). Make it with
`transport.endpoint_of(url)`. The client reaches that authority and nothing
else: private addresses and any port are allowed, plain `http` only to a
loopback literal, and a redirect to another authority is refused. It takes no
credential and excludes `hosts` and `any_host`. The zero `Endpoint` reaches
nothing. Never fill it from anything but the user's own input: a service or a
page must not choose the address.

## Checklist

- No secret in a URL, argument, environment variable, log line or error.
- `Send`, `Write` and `Delete` need their own permission; a read grant never writes.
- No model name is hardcoded (`noko-model-discovery.md`, `noko-custom-models.md`). Agent steps keep full access as the default (`noko-full-access.md`).
- Tests fill `Options.test` (`Test_Setup`) and talk to `127.0.0.1` only; see `tests/connector_base`. No command fills it.
- Add your own gate and leave `verify:connector-base` as it is.

## Google accounts

A Gmail, Docs or Calendar connector does not sign in and does not refresh. It
asks `odin/connectors/google` for a lease (`noko-google-auth.md`):

```odin
env := google.Env{store = &store, client = &google_client, cancel = &cancel, now = now_seconds, ctx = &state}
lease, st := google.lease(&env, account, {.Gmail, .Reader})
if st != .Ok {
	// google.message(&text, st, account, needs) names the command to run.
}
defer auth.lease_destroy(&lease)
```

`google_client` is opened with the hosts of `registry.find("google")`; the
connector's own client keeps its own family's hosts. On 401 call `google.lease`
once more with `rejected = lease.generation`. The store is
`HOME/.noko/nokoapp/credentials`, the accounts are those of
`noko google auth accounts`.

## Not there yet

Only Google has a sign-in and commands to list and revoke accounts. `noko gmail`
reads and collects mail with it on macOS (N34, `noko-gmail-read.md`); its gate
`verify:gmail-read` has not been run yet and nothing was checked against Google.
It also creates drafts and, with `--allow-send`, sends (N35,
`noko-gmail-write.md`); that code is type checked only, and its gate
`verify:gmail-write` has not been run.
There is no Docs or Calendar connector (N36, N38). Linux and Windows report
Only Google has a sign-in and commands to list and revoke accounts. The shipped
`noko gmail` still refuses every read: it does not call `google.lease` yet (N34),
and there is no Docs connector (N36). `noko calendar`
([noko-calendar.md](noko-calendar.md)) reads and changes Google Calendar; it is
not yet built, tested or used with a real account. Linux and Windows report
`Unsupported`.
Only Google has a sign-in and commands to list and revoke accounts. The shipped
`noko gmail` still refuses every read because it does not call `google.lease`
yet (N34). `noko gdocs` reads Docs, Sheets and Drive (N36,
`noko-gdocs-read.md`) and changes them (N37, `noko-gdocs-write.md`), but is not
yet built or tried with a real account. There is no Calendar connector (N38).
Linux and Windows report `Unsupported`.


S3 (`noko storage s3`) has its own `login` and no registry family: a family
needs fixed hosts, and the S3 host belongs to the account. The client is given
exactly that host, the store service is `s3`, and the record holds a secret
access key that only signs and is never sent
(`docs/migration/noko-s3-live.md`).


GitHub is anonymous: `connectors/github` sends no credential, so `noko package`
reaches public repositories only.
