// Pure decisions of local task attempts. No clock, filesystem, transport,
// environment or host import lives here. Callers pass every observation.
package taskattempt

TTL_MS :: u64(300000)
HEARTBEAT_MS :: u64(15000)
MAX_ID :: 128
MAX_LIST :: 8
MAX_ATTEMPTS :: 256

Digest :: [32]u8

// Inline identifier. Unused bytes stay zero so struct equality is exact.
Text :: struct {
	n: u8,
	b: [MAX_ID]u8,
}

List :: struct {
	n:  u8,
	at: [MAX_LIST]Text,
}

Phase :: enum u8 {
	Authorized,
	Settled,
}

// The sealed local source record that one claim consumes.
Source :: struct {
	topic:           Text,
	task:            u64,
	revision:        u64,
	edit_version:    u64,
	content:         Digest,
	device:          u64,
	inode:           u64,
	handover:        Text,
	source_attempt:  Text,
	source_session:  Text,
	generation:      u64,
	fence:           u64,
	superseded:      u64,
	workflow:        Text,
	resume_step:     Text,
	outcome:         Text,
	open_claim:      bool,
	live_lease:      bool,
	required:        List,
	deliverables:    List,
	prior:           List,
	digest:          Digest,
}

// Immutable settlement evidence kept for exact retry.
Receipt :: struct {
	verifier:    Digest,
	old_fence:   u64,
	expiry_ms:   u64,
	successor:   u64,
	revision:    u64,
	disposition: u8,
	payload:     Digest,
	settled_ms:  u64,
}

DISPOSITION_SUCCEEDED :: u8(1)

Record :: struct {
	source:        Source,
	attempt:       Text,
	session:       Text,
	decision:      Text,
	actor:         Text,
	host:          Text,
	hops:          u64,
	generation:    u64,
	fence:         u64,
	phase:         Phase,
	reserved_ms:   u64,
	authorized_ms: u64,
	expiry_ms:     u64,
	verifier:      Digest,
	receipt:       Receipt,
}

// Identity of one later call. fence is the original lease fence.
Binding :: struct {
	actor:      Text,
	host:       Text,
	attempt:    Text,
	session:    Text,
	generation: u64,
	fence:      u64,
}

// Identifiers are 1 to 128 visible ASCII bytes.
text_make :: proc(s: string) -> (t: Text, ok: bool) {
	if len(s) < 1 || len(s) > MAX_ID {return {}, false}
	for c in transmute([]u8)s {
		if c < 0x21 || c > 0x7e {return {}, false}
	}
	t.n = u8(len(s))
	copy(t.b[:], s)
	return t, true
}

text_of :: proc(t: ^Text) -> string {
	return string(t.b[:int(t.n)])
}

list_has :: proc(l: ^List, t: Text) -> bool {
	for i in 0 ..< int(l.n) {
		if l.at[i] == t {return true}
	}
	return false
}

list_unique :: proc(l: ^List) -> bool {
	if int(l.n) > MAX_LIST {return false}
	for i in 0 ..< int(l.n) {
		if l.at[i].n == 0 {return false}
		for j in 0 ..< i {
			if l.at[i] == l.at[j] {return false}
		}
	}
	return true
}

// Compare all bytes.
digest_equal :: proc(a, b: Digest) -> bool {
	x, y := a, b
	diff: u8
	for i in 0 ..< len(x) {diff |= x[i] ~ y[i]}
	return diff == 0
}
