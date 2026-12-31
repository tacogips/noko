# Meta plan review and Instagram upload evidence

These bounded models use finite intent IDs, independently supplied fixture events
and exact equality classes for authenticated coordinates. They specify admission
and crash behavior. Byte encodings, MACs, signatures, peer identities, file
custody and clock samples are checked by the production endpoints during replay.
Each trace records the operation and inputs in `inp`. `cur` and the observation
fields are expectations and must never drive actual fixture results.

| Model | Bounds and property |
| --- | --- |
| `meta_reconcile.qnt` | One original Plan_Apply, two competing reviewers, two successor intents, two nonzero audit identities and four pending-head cuts. `safe` checks at-most-once wire entry, zero sends with a pending, anchored or committed direct `Unsent` receipt, immutable terminal resolution, provenance, read-only lookup and exclusive successor admission. The lookup count saturates at three for exhaustive search. Directed cases check exact smaller counts. |
| `instagram_upload.qnt` | One original upload, two competing tails and one later tail. The random file has eight bytes with independent peer boundaries at three, five and eight. Directed cases also exercise large sizes. `safe` checks strict progress, exact predecessor custody, per-intent wire entry, exclusive predecessor slots and full-receipt publication. |
| `InstagramRange.lean` | Exact subtraction for the entire admitted range, including (0 < remaining), (offset + remaining = length), a strict tail advance and the native 4 GiB file limit. The Google Docs proof covers acknowledgment order and part counts. The native Instagram suffix calculation uses `writer/execute_darwin.odin`'s upload region. |

Both `defined` properties are included in `safe`. Verify with automatic
Veil selection to retain the tool's definedness check. Verify `defined`
explicitly as well. Use separate refutations and collect the violating traces.

| Model | Alternate step | Violated property |
| --- | --- | --- |
| Meta | `stepWithoutClaimMatch` | `noUnmatchedClaim` |
| Meta | `stepWithoutPeerCheck` | `noUnpinnedPeer` |
| Instagram | `stepWithoutPredecessorBinding` | `noUnboundPredecessor` |

## Replay through public commands

**Meta.** Start with the PAUSED plan at `act_123/campaigns` in the reviewed
design. Map intent 1 to the actual `plan.apply --plan` approval and apply using
its confirmation. Map 2 and 3 to separate `--previous` approvals for that
intent. Keep the empty file-check target and the full three role-binding
targets distinct in the fixture. Map `action`, `claim`, `export`, `wire`,
`prepare_receipt`, and `receipt` to boundaries inside that apply call. Advance
the current journal operation via the real pending sync, first CAS, exclusive
record install, local head sync and final CAS. Fixtures may pause or terminate
the caller at those cuts. `restart` reopens the same private directories in a
fresh process. A request received by the peer is the independent POST
observation, including loss of the reply.

Force a refusal before transport entry for `pending_unsent_blocks_wire_run`
and `anchored_unsent_blocks_wire_run`. Count zero POSTs at each of the four
receipt cuts, after the anchor and after commit. Confirm the committed direct
`Unsent` has no resolution or broker lookup. For `wire_blocks_unsent_run`,
observe one POST at the peer and verify that the attempt cannot record a direct
`Unsent`. `pending_claim_blocks_dispatch_run` checks that a pending claim
cannot export, send or start a receipt, and that dispatch proceeds once the
claim is anchored and exported. `revoked_before_claim_run` and
`revoked_before_receipt_run` check authority before starting those writes.

Map `install` to `broker-install-decision` under the broker owner and `lookup`
to the framed `lookupDecision` RPC against the foreground broker. Independently
encode the exported Attempt A with the original family 8, operation 24 and
ordinal 1 and compare D. Use a separately prepared audit and compare U to its
bytes. Sign the exact T with the independent fixture key and compare the
returned E and the persisted resolution evidence with the independently
computed framed digest. Test each field replacement by changing only that
field or its wire framing. Measure both UIDs and the unchanged head across
pure lookup. On `review`, `publish_resolution` and `reopen`, drive
`plan.reconcile` with the exact writer, related and reader grants and pause the
call at the specified lock, lookup or publication cut when required. Reopen
the result to compare the six output fields and exit separately from the
anchor, receipt, resolution file and POST observations. In a reviewer race
the second process may wait for the first instead of returning at the pause.
Compare the settled result and independent lookup and file counts after join.
Retain the existing typed-delete GET proof and status probes as separate
regressions. The unbounded lookup count and real cryptographic and filesystem
checks remain part of native acceptance.

**Instagram.** Use the local host through `connector instagram upload`.
For attempt 1 use a complete `publish.create` predecessor from the same
fixture writer, the exact upload URI for container 456 and offset 0. Map
`preview` to `--plan` and `apply` to the returned approval and echo. Tails use
that invocation with the real prior upload intent, the `upload` reader grant
and the same pinned file and session. Model attempts 2 and 3 are distinct
approvals for the same prior. Pause the apply calls at consumption, exclusive
action slot, phase claim, anchor, post-claim sidecar and wire entry using the
production fault seams. Compare both MAC-checked sidecars against the actual
pinned file, the exported family 4, operation 41, ordinal 1 Attempt and the
actual wire seal. Observe zero leases and HTTP calls in tail preview. Peer
events `peer_bytes` and `peer_stop` come from the fixture service retaining
the matching contiguous bytes and independently stopping that attempt.
`sign` corresponds to a signed `progress/<D>` fixture bound to its audit and
M, with exclusive session custody. The first proven tail sends `defgh` with
`offset: 3`, `file_size: 8` and length 5. If that tail settles at five, only
its own proof can authorize sending `fgh`. Compare body, file size, offsets,
retained proof, exclusive slot, status and request counts. `publish` means
`publish.publish` using that upload's status grant, with its usual separate
approval. `identity_reopen` and `host_commit` map to saved status-only
binding and the real workflow host result publication. Exercise consumed
identity recovery after expiry without sending. Retain the existing injected
offset-proof case independently of the signed progress path.

Historical reference points are the parity journeys in
[`parity-integrations.md`](../../../docs/migration/parity-integrations.md),
the R Meta brokered and pipeline sources, the R Instagram upload and
workflow/webhook tests, and the R `MetaJournal.lean`, `MetaPolicy.lean` and
`Instagram.lean` obligations named in
[`metacompletion.md`](../../../docs/migration/metacompletion.md). The
coordinator runs formal verification and current production replay separately.
