# Native event source owner interfaces

The serve owner in `odin/cmd/noko` owns admission, control epochs, worker
lifetime, and cursor promotion. The provider-facing types in
`odin/eventsserve/remote.odin` have no host or transport dependency. This
guide defines the interfaces for the remaining slices. Integration owns
acceptance.

| Interface | Call site and lifetime |
| --- | --- |
| `evs.Remote_Descriptor` | Bound by the owner from the strict second parse and the version 2 grant. Configuration and grant strings remain immutable until close. |
| `evs.Remote_Request` | Issued by the owner to a single provider exchange. The request carries a binding, environment generation, nonzero attempt and settled predecessor. Check `cancelled(cancel_user)` at the transport admission and write boundaries. |
| `evs.Remote_Observation` | Return the exact request ticket. Allocate the returned events, envelopes, route strings and token in the request allocator. `Page` is a complete candidate. `Continue` asks the owner for another separately checked exchange without publishing a cursor. `Idle` has no candidate. `Transient` may request a bounded delay. Zero, denied, invalid and unknown grant no effect. |
| `Ees_Remote_Driver` | B and C supply an exchange per operation. Optional open and close own per-reader state. Optional current rechecks private provider authority. For signed relay, recover returns a durable handoff before the first exchange, admit persists the verified handoff under the owner lock, and settled releases it after cursor publication. Recover returns the exact same page when a pending checkpoint exists and handles a committed position whose handoff survived the publication cut. Only exchange runs on the worker. Provider state must permit current to run during an exchange. |
| `Ees_Remote_Origin` | E reads the trusted current pending head through `ees_remote_origin(run)` inside dispatch. The value borrows source admission and pending data for the current offer. E must still check its own independent reply grant and D's session witness. The owner only accepts settlement after the dispatch path has returned successfully. |
| `Ees_Remote_Drivers` | `events_emit_serve_main` passes the compiled registry in `events_remote_darwin.odin` to `ees_command`. The integration file for B calls `ees_remote_register` in an Odin initializer for Telegram, Discord, Slack and Matrix. C calls it for `Relay_Stream` and `Relay_Verify` from `events_relay_darwin.odin`. The owner rejects duplicates or an unavailable operation before readiness. Tests pass an explicit table to `ees_command`. |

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

D's durable reply session and E's worker lifecycle remain separate. The E dispatch path holds the
head while session custody or an exact effect attempt remains unresolved.
A durable witness is written after successful dispatch settlement.

## Integration details

- B uses `evs.normalize_chat` for checked chat message objects and
  `evs.normalize_matrix` for the joined-room timelines of a sync object.
  Both take the admitted descriptor for remote filtering. The owner verifies
  each returned envelope and route before publication. The reply route uses
  the original provider message ID, including Slack's original timestamp.
- C uses `ees_remote_registration_id` for the instance component and the
  filename below `BASE/registrations`. `ees_remote_registration` returns an
  owned `hookintake.Registration` value. C wipes it when finished and
  uses the admitted `frame_authority` and a 32,768-byte body limit for frame
  verification. The observation may carry up to 8 MiB of private handoff
  evidence to the owner-thread admit callback. Every callback must be
  idempotent for the exact durable handoff across contention and restart.
- E registers its closed reply-grant validator with
  `ees_remote_register_reply`. It receives the same descriptor-pinned
  file bytes that the owner binds into the pending digest, plus admitted
  readers and their pinned catalog identities. After E checks the exact
  grant and commits D's send fence, it uses `ees_remote_reply_current`
  and `ees_remote_reply_credentials` from the current source offer.
  Credentials borrow the reader's storage. Any copy for an asynchronous
  send has an independent owner and wipe operation. Join those workers
  before releasing the corresponding reply custody.
- `Remote_Request.cancelled` is the cancellation and authority predicate
  for the current exchange. Use it at DNS, dial, retry and the final write
  boundary. Keep mutable provider state private to its worker during I/O.
  A partial or revoked control frame can cancel the exchange before the
  owner next visits this reader. A callback completing after cancellation
  may only publish the exact request's result, which the owner discards.
- Source and reply grant bytes, the ordered catalog pin string, typed
  positions, the observation generation and attempt, unmodified envelopes,
  and route metadata are checked again on pending recovery. The provider
  must return `Idle` for a poll with no proposed advance. The owner accepts
  an unchanged candidate only when it is empty or contains exact durable
  duplicates.
