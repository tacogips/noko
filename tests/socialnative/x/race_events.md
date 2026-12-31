# Native X race observation ABI v1

The Darwin arm64 journey binary compiles with `-define:NOKO_X_RACE_AUDIT=true`.
Ordinary builds omit the mappings and taps. Integers are little endian.
Offsets below are in bytes. The parent makes two distinct, zero-filled
regular event files of 327872 bytes and a separate zero-filled eight-byte
shared ticket file. The driver maps its event file and the ticket file
read/write shared before the invocation. The parent retains independent
copies of the expected header bindings and validates them after reap.
Only the ticket is shared between writers.

| Event file offset | Type | Meaning |
| --- | --- | --- |
| 0 | 8 bytes | ASCII `NXRAUD01` |
| 8 | u32 | Version 1 |
| 12 | u32 | Role, 1 or 2, assigned in submission order |
| 16 | 32 bytes | Per-fixture nonce shared by both writers |
| 48 | 32 bytes | Parent-assigned invocation identifier, distinct per process |
| 80 | 32 bytes | SHA-256 of the executed binary |
| 112 | u64 | Device of pinned private intent directory, zero-extended Darwin dev_t |
| 120 | u64 | Inode of pinned private intent directory |
| 128 | u64 atomic | Number of reservation attempts |
| 136 | u64 atomic | Invalid stream flag |
| 144 | u64 atomic | Seal, 1 only after execution, cleanup, and callback join |
| 152 | 40 bytes | Zero |
| 192 | 2048 slots | 160 bytes each |

Each one-phase process has at most six journal reads and four creates,
two held journal locks, one clock read, and one exchange. Allow up to 48
slots per file operation, 512 further slots for authorization, account
access, transport callbacks and dispatch, and reserve the balance for
short I/O and interrupts. Retries of read/write after EINTR are unbounded
by the product. Exhaustion invalidates the evidence and leaves execution
alone. Only the first 2048 reservation attempts can publish slots.

| Slot offset | Type | Meaning |
| --- | --- | --- |
| 0 | u64 atomic | Publication word, equal to one-based reservation index |
| 8 | u64 | Shared ticket, one-based atomic increment before publication |
| 16 | u64 | Operation ID, the index of its begin slot |
| 24 | u64 | Enclosing scope operation ID or zero |
| 32 | u64 | Descriptor lifetime ID for tracked descriptors, zero otherwise |
| 40 | u32 | Event code |
| 44 | u32 | 1 begin, 2 end, 3 point |
| 48 | i64 | Raw return or check result |
| 56 | i64 | Darwin errno when relevant, 0 otherwise |
| 64 | 6 × i64 | Event-specific values, unused entries zero |
| 112 | 32 bytes | Optional commitment, zero if unused |
| 144 | 16 bytes | Zero |

A point has its own operation ID. A successful open uses its operation ID
as the descriptor lifetime ID. The parent resolves fd reuse by this ID
and uses descriptor numbers only as supplemental evidence. A begin slot
has result and errno zero. Slot reservations and tickets may interleave
across threads. Tickets order tap boundaries and do not order overlapping
syscalls by their returns. Sequential operations within a synchronous
scope retain their observed order. File operations nest under the nearest
open scope on the same thread. Transport callback points may have no
enclosing scope. Readers acquire the seal and slot words, then check
physical exit, bindings, uniqueness, slot completeness, paired operations,
descriptor releases and the complete causal constraints. A missing event
never stands for a taken check. A short-circuited step is either marked
skipped by its containing check event or absent under an earlier recorded
failure, as specified below.

Numeric codes and payloads are fixed below. Boolean results are 0 or 1.
Unless specified, arguments are on the begin or point and result is on
the end or point. File operands are never exported as text.

| Code | Event | Scalar arguments and result |
| --- | --- | --- |
| 1 | Journal read | expected record kind and size; result Missing=0, Invalid=1, Verified=2 |
| 2 | Journal create | record kind, ordinal, size; result Uncertain=0, Exists=1, Durable=2 |
| 3 | Private read | payload size; boolean result |
| 4 | Create once | payload size; publication result as in 2 |
| 5 | Private lock | lock class; raw fd result |
| 6 | Private directory | fd; boolean result |
| 7 | Private regular | fd, expected size; boolean result |
| 8 | Openat | directory fd, flags, mode; raw fd and immediate errno on failure |
| 9 | Fstat | fd; raw result and on success dev, inode, mode, uid, links, size on end |
| 10 | Metadata check | check ID, actual, expected; boolean result |
| 11 | ACL lookup | fd, ACL type; result 1 for present, 0 for null with immediate errno |
| 12 | ACL free | raw result |
| 13 | Flock | fd, operation; raw result and immediate errno on failure |
| 14 | Fchmod | fd, mode; raw result |
| 15 | Write | fd, requested count, offset; raw count and immediate errno on failure |
| 16 | Read | fd, requested count, offset; raw count and immediate errno on failure |
| 17 | Full sync | fd, fcntl command; raw result and immediate errno on failure |
| 18 | Close | fd; raw result |
| 19 | Directory sync | dir fd; raw result |
| 20 | Record check | check ID, expected record kind; boolean result or −1 skipped |
| 21 | Record commitment | domain; no scalar result |
| 22 | X admission | verb, operation; on end the raw category |
| 23 | Account bind | requested right, grant, origin, credential; raw auth status |
| 24 | X clock | on end issued, expires; boolean result |
| 25 | Shared authorization | point, purpose, phase, family, operation, method; boolean result |
| 26 | X authorization | same arguments as 25; boolean result |
| 27 | Liveness | layer 1 shared / 2 X; boolean result |
| 28 | Freshness | on end now, tick, issued, expires, issued tick, wall clock present; boolean result |
| 29 | Anchor | point, record kind, ordinal; boolean result |
| 30 | Predicate | site ID and optional ordinal; boolean result |
| 31 | Cut | fault point and ordinal; actual callback result, true if absent |
| 32 | Exchange | phase on begin; on end entered, HTTP status; transport failure code as result |
| 33 | Show | phase, confirmed, acknowledged, durable; raw category as result |
| 34 | Driver dialed | endpoint port; point before connect |
| 35 | Driver first write admitted | point after admission |
| 36 | Account revalidation | role 1 main / 2 actor; raw auth status |

Lock classes are 0 other, 1 submission, 2 resource, 3 account. The
account backend lies outside this instrumentation slice. A class-3 lock
would require direct evidence from its owner if a fixture uses one.
Metadata checks are 1 uid, 2 links, 3 size, 4 exact mode. Mode includes
file type. Existing checks determine the observed order. Record checks
are 1 magic or accepted processing chain, 2 kind, 3 nonzero id, 4
nonzero plan, 5 correlation length, 6 safe correlation shape, 7 MAC,
8 read_open, 9 payload sync, 10 close, 11 directory sync.
An invalid record produces no commitments to its bytes.

Predicate sites are 1 launch parity, 2 plan digest validity, 3 apply
preview id, 4 preview plan, 5 confirmation, 6 issued time, 7 expiration,
8 consumed relation, 9 consumed parent, 10 consumed launch, 11 status
preview id, 12 status preview belongs, 13 reopened consumed relation,
14 reopened consumed parent, 15 reopened action relation, 16 action
parent, 17 action launch, 18 phase count, 19 claim relation, 20 claim
launch, 21 claim ordinal, 22 claim parent, 23 claim wire nonzero, 24
receipt matches claim, 25 response match validity, 26 files ready,
27 first write wire match, 28 X clock shape, 29 X projection eligibility,
30 X plan preparation, 31 current main grant, 32 send gate entry.

A commitment is HMAC-SHA256 keyed by the fixture nonce over one domain
byte followed by the exact input bytes. Domain IDs are 1 leaf (without
NUL), 2 intent (16 bytes), 3 plan, 4 tag, 5 parent tag, 6 generation, 7
wire, 8 evidence, 9 launch, 10 owner, 11 rights, 12 previous intent.
Domains 3 through 11 use 32 bytes and 12 uses 16. Domain 4 covers both
confirmation and stored tag for independent equality. Leaf commitments
are on the begin slot of codes 1–5 and 8, with the scope defining the
role of the leaf. All other commitments use code 21 within the operation
scope. No key, raw tag, confirmation, credential, path, payload or
response buffer enters the stream. The fixture must use synthetic inputs.
