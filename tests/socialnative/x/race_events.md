# Native X race observation ABI v1

The Darwin arm64 journey binary compiles with `-define:NOKO_X_RACE_AUDIT=true`.
Ordinary builds omit the mappings and taps. Integers are little endian.
Offsets below are in bytes. The parent makes two distinct, zero-filled
regular event files of 327872 bytes and a separate zero-filled eight-byte
shared ticket file. The parent fills the immutable header fields before launch.
The driver maps its event file and the ticket file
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

The one-phase paths have at most eight journal reads per process
(including the two apply reads before status delegation), four journal
creates, two held journal locks, one clock read, and one exchange.
Budget 64 slots for each of the 15 file operations and 512 further slots
for authorization, account access, transport callbacks and dispatch. Reserve the balance for
short I/O and interrupts. Retries of read/write after EINTR are unbounded
by the product. Exhaustion invalidates the evidence and leaves execution
alone. Only the first 2048 reservation attempts can publish slots. A full
area is invalid even if there is no further reservation.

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
| 37 | Record fields | authenticated or just sealed record kind, ordinal, phase count, issued, expires, acknowledged; raw stored category |
| 38 | Apply coordinates | issued, expires; followed by intent, confirmation, plan and launch commitments in that order under scope 40 |
| 39 | X plan preparation | raw category |
| 40 | Shared apply scope | no arguments, result zero |
| 41 | Shared status scope | no arguments, result zero |
| 42 | Shared reopen scope | no arguments, result zero; contains the preview tag commitment |
| 43 | Journal readiness scope | no arguments; boolean result |
| 44 | Create check | step 1 chmod, 2 write, 3 validation, 4 payload full sync, 5 close, 6 directory sync; boolean result or −1 skipped |
| 45 | Account lease | phase ordinal; raw auth status |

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
30 and 31 reserved, 32 send gate entry, 33 external authorization,
34 wire digest validity, 35 exact recipe wire equality. Predicate 1 at
root is X's launch parity check, and its occurrence in scope 40 is the
shared launch parity check.

A commitment is HMAC-SHA256 keyed by the fixture nonce over one domain
byte followed by the exact input bytes. Domain IDs are 1 leaf (without
NUL), 2 intent (16 bytes), 3 plan, 4 tag, 5 parent tag, 6 generation, 7
wire, 8 evidence, 9 launch, 10 owner, 11 rights, 12 previous intent, 13
correlation (exact validated length), 14 host preview (32 bytes).
Domains 3 through 11 use 32 bytes and 12 uses 16. Domain 4 covers both
confirmation and stored tag for independent equality. Leaf commitments
are on the begin slot of codes 1–5 and 8, with the scope defining the
role of the leaf. All other commitments use code 21 within the operation
scope. No key, raw tag, confirmation, credential, path, payload or
response buffer enters the stream. The fixture must use synthetic inputs.

## Additional numeric bindings

* Verbs are Invalid=0, Read=1, Plan=2, Apply=3, Status=4.
  Family X=1, create_post=18, X origin=1, Bearer=1, HTTP POST=3.
  Shared categories in numeric order from 0 are Invalid, Denied, Unsent,
  Rejected, Pending, Complete, Partial, Unknown. Record kinds in numeric
  order from 0 are Invalid, Preview, Consumed, Action, Claim, Receipt,
  Resolution, Submission_Lock, Processing_Poll. The packed record is 951
  bytes and the X clock is 16 bytes.
* Authorization points from 0 are Invalid, Preview, Apply, Read, Reconcile,
  Before_Send, Publish, Status. Anchor points from 0 are Claim, Recover,
  Receipt, Reconcile. Cut points from 0 are Before_Consume, After_Consume,
  After_Action_Claim, After_Phase_Claim, Before_Wire, After_Wire,
  Before_Receipt, After_Receipt, Before_Resolution, After_Resolution.
* Auth statuses from 0 are Ok, Unsupported, Invalid, Absent, Revoked,
  Login_Required, Busy, Cancelled, Refresh_Failed, Remote_Revoke_Failed,
  Conflict, Unsafe, Corrupt, Too_New, Too_Large, IO, Ambiguous, Memory.
  A bind Conflict alone cannot prove missing grant. Use the independent
  account fixture and the operation coordinates.
* Transport codes from 0 are None, Unsupported, Invalid_Request,
  Host_Refused, Address_Refused, Resolution, Connect, Tls_Validation,
  Tls_Protocol, Timeout, Cancelled, Io, Protocol, Too_Large, Redirect_Refused,
  Redirect_Limit, Encoding, Rate_Limited, Stopped, File, Memory.
* Darwin syscall failure is −1. Darwin ENOENT=2, EINTR=4, EEXIST=17,
  EWOULDBLOCK=35, ELOOP=62. Lock acquisition runs flock op 6. The openat
  masks are clock read 0x01000104, journal read 0x01000106, exclusive
  create 0x01000b01, and private lock 0x01000306. Creation mode is
  0600 octal. Full sync is fcntl command 51. ACL lookup type is 256.
  Close, fstat, chmod, ACL free, and directory sync include immediate
  errno on failure.
* Codes 1 and 2 include their leaf commitment on begin. Their
  authenticated record commitments and scalar fields occur inside the
  scope. Code 21 grouping comes from the enclosing scope. Scope 1 emits
  shape and MAC checks in order 8, 1 through 7, 9, 10, 11 after a
  successful open. A failed read or shape check marks unevaluated shape
  checks skipped. A failed open leaves these checks absent. Scope 4
  explicitly marks downstream skipped create checks. Check events after
  the relevant syscall return accompany the raw syscall evidence.
* The reader binds resource and submission locks from classes 2 and 1,
  their open commitment and lifetime IDs. A release carries the original
  open ID even when the release occurs after the private lock scope ends.
  Directory validation supplies dev/inode for the inherited directory fd.
  Record stat events bind the exclusive-created inode to that lifetime.
  Distinct raw fd values are unnecessary across processes.

## Driver lifecycle

Call `race_map` on the invocation thread with the two borrowed descriptors
and the pinned intent directory descriptor. Install `race_dialed` and
`race_first_write` on the existing transport fixture, passing the live
`Race_Mapping` as callback user data. Forward any pre-existing callbacks
with their original context. The current ordinary writer setup has no
dial or first-write callback and its resolver ignores the user argument.
Keep the mapping live through transport cleanup and callback join. Check
all descriptor closes, then call `race_unmap` on the invocation thread
and check its result. Physical process exit and parent validation are
still required. Scope IDs and descriptor lifetimes are local to a
process. For the foreground invocation, each scope is confined to the
invocation thread. A transport callback on a different thread publishes
a point with parent zero through the same atomic reservation mechanism.

The slots carry observations only. Scheduled holds after a Missing
read, an exclusive open, or a completed write require separate
fixture control. The parent must collect and check the barrier
acknowledgements independently of this stream.
