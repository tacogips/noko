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
