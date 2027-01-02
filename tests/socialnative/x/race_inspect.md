# Native X race inspector wire v1

In a Darwin build with `NOKO_X_RACE_AUDIT=true`, call
`inspect-race-journal INTENT CONFIRM` after matching the inherited directory
pin. Supply the same nonzero 32-byte fixture nonce as the event headers in
`NOKO_X_RACE_NONCE` (64 lowercase hex digits). Supply the original Preview
confirmation, including in wrong-confirmation and other fault fixtures.
The runner computes per-role operand commitments independently. Set
`NOKO_X_RACE_PARTIAL` to `Consumed`, `Action`, `Claim` or `Receipt` only
while the corresponding exclusive-open barrier is held. The runner supplies
the barrier and inode proof. Leave it unset for preexisting short-file faults.

Exit 0 emits one newline-terminated JSON object with these fields.

- `version` is 1. `records` maps Preview, Consumed, Action, Claim, Receipt
  and Resolution to Missing, Partial, Invalid or Verified.
- `bindings` contains integer `uid`, `device`, `inode`, `issued`,
  `expires` and `issued_tick`. It contains `clock`, `submission`,
  `resource`, `resolution`, `fault_consumed` (the expected Consumed
  leaf), `intent` and `confirmation` commitments.
- `entries` has the same six kind keys plus Clock, Submission and Resource.
  Each entry has a domain-1 `leaf` commitment, a `state`, and optional
  `metadata` with integer `device`, `inode`, `mode`, `uid`, `links`,
  `size` and Boolean `extended_acl`. Metadata appears only after a
  descriptor stat and verification that no extended ACL is present.
  `fingerprint` is SHA-256 of the exact observed bytes for Verified entries. Clock times
  are checked against authenticated Preview; lock verification describes
  empty private files and does not acquire any lock.
- Each Verified record entry also contains `commitments` (in event domain
  order 2 through 12), `parent_as_tag` (domain 4), and `fields` with
  integer `kind`, `family`, `operation`, `ordinal`, `phases`, `issued`,
  `expires`, `issued_tick`, `category`, `acknowledged` and commitments
  `correlation` (domain 13), `resource` (domain 15), `action` (domain 16)
  and `prefix` (domain 17 over the 919 packed bytes before the tag).
  Domains 15 through 17 are local to this inspector. Compare the prefix
  commitment with one over the independently reconstructed expected prefix.
  Partial and Invalid never export record fields,
  a fingerprint or authenticated commitments.

All digests are 64 lowercase hex digits. Commitments use HMAC-SHA256
keyed by the fixture nonce over the domain byte and exact input.
The v1 packed record is 951 bytes. Invalid covers failed file checks or
authentication, unexpected record coordinates or a broken relation. Resolution
is outside this one-phase success fixture and must be Missing. The named
partial entry must be private and short with a Verified predecessor.
Missing means open returned ENOENT.
A nonzero exit rejects the inspection. Discard incomplete output.

Map Verified entries to the oracle's Record values and compare metadata and
fingerprints against the runner's independent initial/final inventories,
including unrelated leaves and fault entries. Compare the projected plan,
identity, rights, generation, resource, action, wire and evidence against the
fixture and peer. The runner supplies actor directory FD numbers, wall times,
operand commitments, peer and ticket observations, and durability evidence. It uses descriptor-relative
read-only opens and does not sync or create journal files.
