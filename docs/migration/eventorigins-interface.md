# Native event source owner interfaces

The serve owner in `odin/cmd/noko` owns admission, control epochs, worker
lifetime, and cursor promotion. The provider-facing types in
`odin/eventsserve/remote.odin` have no host or transport dependency. This
guide freezes the interfaces for the remaining slices. It does not record
acceptance.

| Interface | Call site and lifetime |
| --- | --- |
| `evs.Remote_Descriptor` | Bound by the owner from the strict second parse and the version 2 grant. Configuration and grant strings remain immutable until close. |
| `evs.Remote_Request` | Issued by the owner to a single provider exchange. The request carries a binding, environment generation, nonzero attempt and settled predecessor. Check `cancelled(cancel_user)` at the transport admission and write boundaries. |
| `evs.Remote_Observation` | Return the exact request ticket. Allocate the returned events, envelopes, route strings and token in the request allocator. `Page` is a complete candidate. `Continue` asks the owner for another separately checked exchange without publishing a cursor. `Idle` has no candidate. `Transient` may request a bounded delay. Zero, denied, invalid and unknown grant no effect. |
| `Ees_Remote_Driver` | B and C supply an exchange per operation. Optional open and close own per-reader state. Optional current rechecks private provider authority. Optional recover returns the durable relay handoff before the first exchange. Optional settled releases the matching durable handoff after cursor publication. Only exchange runs on the worker. Provider state must permit current to run during an exchange. |
| `Ees_Remote_Origin` | E reads the trusted current pending head through `ees_remote_origin(run)` inside dispatch. The value borrows source admission and pending data for the current offer. E must still check its own independent reply grant and D's session witness. The owner only accepts settlement after the dispatch path has returned successfully. |
| `Ees_Remote_Drivers` | The production composition in `events_remote_darwin.odin` supplies operation slots. The tests pass an explicit table at the same serve entry. B wires the chat and Matrix connectors there at integration. C wires the relay driver there. Absent operations refuse admission for execution. |

The owner holds one exchange per reader. An exchange performs one cancellable
unit of I/O. Pagination, reconnect and retry yield to the owner between units.
The worker must return bounded output and must never own the source lock,
checkpoint or catalog. The owner joins it before wiping immutable credentials
and releasing driver state.

A page can contain zero events when advancing a baseline or passing filtered
upstream data. A nonempty page carries exact normalized envelopes. Each chat
event carries its original channel and message ID separately from the envelope.
Other operations carry an empty reply route. The owner checks and persists
both before dispatch. Connectors must filter ungranted channels and reject
contradictory channel assertions before returning an observation.

D's durable reply session and E's worker lifecycle remain separate. An
observation, cursor, remote receipt witness or successful dispatch alone
confers no authority to send a reply. The E dispatch seam must hold the head
when session custody or an exact effect attempt remains unresolved.
