# Subscription quota query core

The core imports `agentquota` and the Odin standard library. It does not
open or interpret a local grant pipe, receive a remote request, or choose
a provider executable. Only the local issuer supplies a binding. The CLI
and isolated service adapters handle syntax, authentication and output.

The integration surface is:

- `selector(profile, route, source)` validates an exact profile and pair.
  `vendor_route`, `vendor_name`, `source_of` and `profile_name` map the
  request operands. Adapters validate the protocol and recognize unsupported
  historical vendors.
- `init(owner, unique_epoch, clock)` initializes fresh stable storage.
  `select_poll(owner, selector, binding, remaining_ms)` issues a one-shot
  poll. The binding must be locally validated. Path strings need to remain
  valid through selection. The absolute monotonic lease is never renewed.
- `acquire(owner, poll)` is synchronous. `supervise(owner, poll, observe,
  allocator)` runs the same Reader acquisition in a joined worker. The
  thread-safe allocator must outlive the join. The supervisor calls the
  host observer before dispatch, during bounded completion waits and after
  join. The observer checks binding and host liveness on the host thread.
- `cancel(owner, poll)` stops only that poll, including after acquisition.
  `revoke(owner)` deselects on trusted authority loss. `stop(owner)`
  closes admission and revokes. `drain(owner)` waits for acquisitions to
  return after stop. The host joins all entered callers before freeing
  owner, clock and table storage.
- `prepare(owner, poll, outcome)` returns a private candidate.
  `view(result)` checks the values that will be encoded. The CLI formats
  the sample with the offline quota renderer. The isolated service
  encodes the same checked values as a typed ordered JSON object.
- `publish(owner, poll, outcome, fence)` consumes the selected poll at
  the catalog observation point. The host supplies the exact authority
  epoch, catalog and attempt liveness, deadline and stop facts. Only an
  identical successful result releases the already staged bytes to their
  original sink.

Do not perform I/O or invoke hosts under the owner or Reader lock. The host
may hold the catalog observation lock while publishing. The clock must
be bounded and must never acquire a catalog or host lock. On an invalid
request do not revoke another selection. A trusted observation that the
selected authority has been replaced invalidates that selection.
