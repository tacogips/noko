# Local quota launcher

The Darwin local package is the launch-side authority for subscription quota.
CLI and quota-only serve use the same API. The CLI owns argument parsing and
stdout. The service owns authentication, typed GraphQL output and connection
liveness. Neither hands request bytes to the launch-frame parser.

## Adapter interface

Use stable zero-initialized `Table` storage. `Attempt` carries an optional
synchronous stop/liveness callback and an optional absolute deadline from
`monotonic_ms()`. The callback runs on the supervising caller thread with no
catalog or owner lock held. Keep its context alive through the call. Use the
same attempt from admission through publication.

```odin
open(table: ^Table, options: Open_Options, allocator := context.allocator) -> q.Code
resolve(table: ^Table, selector: qq.Selector, executable_assertion: string = "", attempt: Attempt = {}) -> (qq.Binding, q.Code)
begin(table: ^Table, selector: qq.Selector, executable_assertion: string = "", attempt: Attempt = {}) -> (qq.Poll, q.Code)
supervise(table: ^Table, poll: qq.Poll, attempt: Attempt = {}, allocator := context.allocator) -> q.Outcome
prepare(table: ^Table, poll: qq.Poll, outcome: q.Outcome) -> qq.Result
publish(table: ^Table, poll: qq.Poll, outcome: q.Outcome, attempt: Attempt = {}) -> qq.Result
validate(table: ^Table, poll: qq.Poll, attempt: Attempt = {}) -> q.Code
cancel(table: ^Table, poll: qq.Poll) -> bool
stop(table: ^Table)
close(table: ^Table) -> q.Code
```

`open` consumes the dedicated descriptor on entry. Pass any other reserved
descriptor roles in `Open_Options.reserved_fds` for alias checks. In CLI mode
the audience is `local`. In serve mode it is the explicit service partition.
`resolve` borrows the table's immutable path storage through close.
`begin` combines revalidation and selection at the locked catalog observation.
`supervise` runs one acquisition and returns after the worker joins. Its allocator
must be thread-safe. Stage output with `prepare` and release it only for the
identical successful `publish` result. Use `validate` for a fresh authority
and liveness check before service transport handoff. Any staging or sink
failure ends that attempt. Call `cancel` to invalidate its ticket when staging
fails. On shutdown stop admission, call `stop`, join entered callers, then
`close`. The return from `close` reports descriptor cleanup independently.

## Launch frame

Pass an anonymous read pipe owned by the effective user at descriptor 3 or
higher. The launcher starts Noko with the read descriptor inherited and
delivers one frame followed by EOF through the write end. Give each process
a fresh pipe. Keep the
descriptor distinct from the standard streams and any other launch grants,
including duplicates of those descriptors. Noko accepts at most 65,536 bytes
through EOF within one second. A truncated frame, a second frame or a writer
that stays open refuses startup. If the exact descriptor number belongs to
another reserved role, that role retains custody.

Fields are UTF-8, separated by one literal tab, with one LF at the end of each
line. Use canonical unsigned decimal numbers. The first line has six fields.

```text
noko-quota-1    MODE    AUDIENCE    PROFILE_ROOT    CATALOG_REVISION    ROW_COUNT
```

Each following line has nine fields.

```text
PROFILE    MEMBER_GENERATION    VENDOR    SOURCE    ACCOUNT    EXPIRY_MS    BRIDGE    CWD    HOME
```

For `cli` use audience `local` and one row. For `serve` use the explicit
service partition as audience and supply 1–16 distinct profile/vendor/source
rows. The delegated member can be active or inactive. Use the current catalog
revision and that member's generation, including generation zero for the
original default member. An account is an opaque nonzero integer. Use one
private HOME per account and a different HOME for each different account.
Keep bridged data and authorizations private to the launcher.

Compute the exclusive expiry in milliseconds from the local Darwin
`CLOCK_MONOTONIC`, for example using
`time.clock_gettime_ns(time.CLOCK_MONOTONIC) // 1_000_000` in a Python
launcher. A row already expired at startup refuses the frame. A row that
expires later refuses new polls and loses pending publication. Each poll uses
at most ten seconds and a fresh grant capped by the row expiry. A new
invocation or service restart with a fresh pipe is required to renew a lease
or recover after a catalog or path replacement.

Use canonical absolute paths of at most 1,023 bytes with no symlink, empty
or dot components. The
profile root, CWD and HOME must be owned by the effective user, mode 0700 and
free of extended ACLs. The regular bridge must be owned and executable by the
effective user, with no group or world write permission, set-ID bits or
extended ACL. Ancestors must belong to root or the effective user, have no
group or world write permission, and carry only deny ACL entries if any.
Choose an isolated directory under trusted ancestors. A bridge fixture can
return a synthetic document without credentials.

The inherited descriptor is closed before a poll can start. Noko invokes
the bridge as `BRIDGE quota-read ROUTE SOURCE`, with the granted CWD,
`HOME` and `PATH=/usr/bin:/bin`, EOF on stdin and discarded stderr. Send
one bounded stdout document and exit cleanly for success. An optional
CLI `--executable` must exactly match BRIDGE. The issuer is responsible for
the account-to-HOME mapping and preserving the bridge and directory contents.
Noko checks path identities around selection and publication and launches by
ordinary path. The issuer must prevent concurrent trusted edits during
spawn.

With an isolated test catalog and a launcher that supplies fd 3, use
these command shapes.

```sh
noko ai subscription-usage --profile-dir "$ROOT" --profile blue --vendor muse-acp --source allowance --quota-grant-fd 3
noko serve --profile local --profile-dir "$ROOT" --graphql-quota-fd 3 --port 0
```

The first frame delegates `blue` in `cli` mode. The second delegates
`blue` to the service audience `local` in `serve` mode. Consult the
[subscription quota query design](../../../docs/migration/quotaquery.md)
for the seven supported vendor/source pairs and the authenticated query.

If a poll reports uncertain child cleanup, stop that owner and check that
its child and process group are gone before supplying fresh authority.
A failed reply never triggers an automatic retry.
