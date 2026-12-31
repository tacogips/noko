# Discover subscription usage

On a build with native subscription queries, these commands show the query
listing, its CLI arguments and the isolated service options.

```sh
noko ai --help --queries
noko ai subscription-usage --help
noko serve --help --quota
```

The listing contains one query, `noko.ai.subscription-usage`. Its block is
identical to the leaf help. You can also use `noko ai subscription-usage -h`.
Enter these help forms on their own. Extra operands, duplicate flags, and
launch or grant options on a help invocation produce a usage error. Help
reads neither stdin nor a grant pipe and opens no profile or listener.

The subscription query has its own listing. `noko --help` and the connector
operation listings describe their existing catalogs. `noko help ai` and
`noko ai --skill` open the AI guide. To inspect a response you already have
on stdin, use `noko ai quota --help`.

## Run a query with local authorization

Supply an absolute private profile catalog root, a profile name, an explicit
vendor and source, and an inherited private pipe on descriptor 3–2147483647.
A trusted local launcher must issue a fresh grant for that exact catalog,
profile, vendor and source. The descriptor is the read end of that pipe.
The listing and generic AI launch options confer no authority.
`--executable EXE` asserts the absolute bridge path already authorized in
the grant. Protocol version defaults to `1.0`.

With a prepared catalog in `$ROOT` and a matching grant inherited as fd 3,
the listing's example requests the Muse allowance for `blue`.

```sh
noko ai subscription-usage --profile-dir "$ROOT" --profile blue --vendor muse-acp --source allowance --quota-grant-fd 3
```

Exit 0 delivers help text or one complete JSON line. Exit 2 means invalid
arguments or an unknown vendor. Exit 1 reports a failure, including a known
vendor, source pair or protocol version that is unsupported. Use a result
only after exit 0 and receipt of the complete line. A stale result describes
an earlier measurement. To poll again, invoke the leaf with fresh authority.

The isolated service mode uses its own inherited grant and an explicit
`SERVICE` partition. The authenticated `subscriptionUsage` query names a
profile expressly delegated to that partition. The web bearer authenticates
the request. The inherited grant authorizes the quota read. See
`noko serve --help --quota` for the startup syntax and excluded grants.
