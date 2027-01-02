package servingadmission

// Generation-aware serving admission of `noko workflow serve --generation`
// (docs/migration/noko-service-generation.md). A pure value state machine.
//
// It holds the current generation, one close lease, and at most one slot that is
// either queued or running. It reads no clock, allocates nothing and imports no
// OS, HTTP, store or CLI package. The host supplies monotonic ticks in
// nanoseconds and canonical IDs. Every decision either changes the value and
// reports its effect, or leaves the whole value unchanged.
//
// Reference: crates/services/noko-server/src/serving_admission.rs. The lease
// and count rules are the Rust ones. Retirement is permanent here: a retired
// generation never ACKs, queues, starts or grants a read again.

NS_PER_SECOND :: u64(1_000_000_000)
DEFAULT_LEASE_SECONDS :: i64(120)
MIN_LEASE_SECONDS :: i64(1)
MAX_LEASE_SECONDS :: i64(600)
MAX_LINE :: 128 // bytes of one control or output line including its LF

Control_Kind :: enum u8 {
	Close,
	Confirm,
	Open,
	Retire,
}

// One parsed control line. seconds is meaningful only with has_seconds.
Control :: struct {
	kind:        Control_Kind,
	generation:  u64,
	request:     u64,
	seconds:     i64,
	has_seconds: bool,
}

Ack_State :: enum u8 {
	Closed,
	Expired,
	Open,
}

Outcome :: enum u8 {
	Ack,     // publish the ACK line
	Stale,   // well formed, foreign generation: no ACK, no change
	Retired, // the matching RETIRE: no ACK, the generation is gone
	Ignored, // already retired: nothing at all
}

Control_Effect :: struct {
	outcome: Outcome,
	state:   Ack_State, // meaningful with .Ack
	request: u64,       // meaningful with .Ack
	running: u8,        // counts after the transition, meaningful with .Ack
	queued:  u8,
}

State :: struct {
	generation:     u64,
	retired:        bool,
	lease_live:     bool,
	lease_owner:    u64,
	lease_deadline: u64,
	queued:         u8,
	running:        u8,
	ticket:         u64, // connection ordinal of the queued or running slot
	read_granted:   bool,
}

// A cold state: open, no lease, no slot. The generation must be positive.
init :: proc "contextless" (generation: u64) -> (s: State, ok: bool) {
	if generation == 0 { return {}, false }
	return State{generation = generation}, true
}

// Add without wrapping: a sum past the maximum stays at the maximum.
sat_add :: proc "contextless" (a, b: u64) -> u64 {
	if a > max(u64) - b { return max(u64) }
	return a + b
}

clamp_seconds :: proc "contextless" (seconds: i64) -> i64 {
	return min(max(seconds, MIN_LEASE_SECONDS), MAX_LEASE_SECONDS)
}

// A lease at or past its deadline is no longer live. Only a live generation
// is touched, so retirement stays absorbing.
expire :: proc "contextless" (s: ^State, now: u64) {
	if s.retired || !s.lease_live { return }
	if now >= s.lease_deadline {
		s.lease_live = false
		s.lease_owner = 0
		s.lease_deadline = 0
	}
}

// Apply one control line. The caller publishes an ACK only for outcome .Ack.
control :: proc "contextless" (s: ^State, c: Control, now: u64) -> Control_Effect {
	if s.retired { return {outcome = .Ignored} }
	if c.generation != s.generation { return {outcome = .Stale} }
	expire(s, now)
	switch c.kind {
	case .Close:
		seconds := DEFAULT_LEASE_SECONDS
		if c.has_seconds { seconds = clamp_seconds(c.seconds) }
		s.lease_live = true
		s.lease_owner = c.request
		s.lease_deadline = sat_add(now, u64(seconds) * NS_PER_SECOND)
		return ack(s, .Closed, c.request)
	case .Confirm:
		if s.lease_live && s.lease_owner == c.request { return ack(s, .Closed, c.request) }
		return ack(s, .Expired, c.request)
	case .Open:
		s.lease_live = false
		s.lease_owner = 0
		s.lease_deadline = 0
		return ack(s, .Open, c.request)
	case .Retire:
		retire(s)
		return {outcome = .Retired}
	}
	return {outcome = .Ignored}
}

@(private)
ack :: proc "contextless" (s: ^State, state: Ack_State, request: u64) -> Control_Effect {
	return {outcome = .Ack, state = state, request = request, running = s.running, queued = s.queued}
}

// Revoke the generation for good: discard the lease and the queued grant. A
// running slot keeps its count until finish releases it, but gets no new read.
retire :: proc "contextless" (s: ^State) {
	s.retired = true
	s.lease_live = false
	s.lease_owner = 0
	s.lease_deadline = 0
	s.queued = 0
	if s.running == 0 { s.ticket = 0 }
}

// An authenticated request names generation g and connection ordinal k. Only a
// current, live generation with a free slot queues it. A close lease permits it.
queue :: proc "contextless" (s: ^State, g, k: u64, now: u64) -> bool {
	if s.retired || g != s.generation || k == 0 || s.queued != 0 || s.running != 0 { return false }
	expire(s, now)
	s.queued = 1
	s.ticket = k
	s.read_granted = false
	return true
}

// Consume the queued ticket once. A live close lease refuses it and the ticket
// stays queued until finish drops it.
start :: proc "contextless" (s: ^State, g, k: u64, now: u64) -> bool {
	if s.retired || g != s.generation || s.queued != 1 || s.ticket != k { return false }
	expire(s, now)
	if s.lease_live { return false }
	s.queued = 0
	s.running = 1
	s.read_granted = false
	return true
}

// The single read grant of the running slot. The grant is the linearization
// point: a second call, a stale ticket or a retired generation gets nothing.
read :: proc "contextless" (s: ^State, g, k: u64) -> bool {
	if s.retired || g != s.generation || s.running != 1 || s.ticket != k || s.read_granted { return false }
	s.read_granted = true
	return true
}

// Release the slot of exactly this generation and ticket, also after
// retirement. Anything else changes nothing, so a late finish of an old
// connection can never drop a later slot.
finish :: proc "contextless" (s: ^State, g, k: u64) -> bool {
	if g != s.generation || s.queued + s.running != 1 || s.ticket != k { return false }
	s.queued = 0
	s.running = 0
	s.ticket = 0
	s.read_granted = false
	return true
}

// The invariants of the design, asserted after every step by tests and replay.
invariant :: proc "contextless" (s: ^State) -> bool {
	if s.generation == 0 { return false }
	if s.queued > 1 || s.running > 1 || s.queued + s.running > 1 { return false }
	if s.read_granted && s.running != 1 { return false }
	if (s.queued + s.running == 1) != (s.ticket != 0) { return false }
	if s.lease_live && (s.lease_owner == 0 || s.retired) { return false }
	if !s.lease_live && (s.lease_owner != 0 || s.lease_deadline != 0) { return false }
	if s.retired && s.queued != 0 { return false }
	return true
}

// ---------------------------------------------------------------- wire text

// Canonical positive decimal u64: no sign, no leading zero, at most 20 digits.
parse_u64 :: proc "contextless" (text: string) -> (v: u64, ok: bool) {
	if len(text) == 0 || len(text) > 20 || text[0] == '0' { return 0, false }
	for i in 0 ..< len(text) {
		d := text[i]
		if d < '0' || d > '9' { return 0, false }
		digit := u64(d - '0')
		if v > (max(u64) - digit) / 10 { return 0, false }
		v = v * 10 + digit
	}
	return v, true
}

// Canonical signed i64: optional minus, "0" alone or no leading zero, in range.
parse_i64 :: proc "contextless" (text: string) -> (v: i64, ok: bool) {
	if len(text) == 0 { return 0, false }
	if text == "0" { return 0, true }
	neg := text[0] == '-'
	body := text[1:] if neg else text
	mag, mag_ok := parse_u64(body)
	if !mag_ok { return 0, false }
	if neg {
		if mag > u64(max(i64)) + 1 { return 0, false }
		return -i64(mag - 1) - 1, true
	}
	if mag > u64(max(i64)) { return 0, false }
	return i64(mag), true
}

// Parse one control line without its LF: CLOSE G R [S], CONFIRM G R, OPEN G R
// or RETIRE G, single spaces, canonical numbers. Anything else is malformed.
parse_control :: proc "contextless" (line: string) -> (c: Control, ok: bool) {
	if len(line) == 0 || len(line) >= MAX_LINE { return {}, false }
	words: [5]string
	count := 0
	from := 0
	for i in 0 ..= len(line) {
		if i == len(line) || line[i] == ' ' {
			if i == from || count == len(words) { return {}, false }
			words[count] = line[from:i]
			count += 1
			from = i + 1
		}
	}
	if count < 2 { return {}, false }
	g, g_ok := parse_u64(words[1])
	if !g_ok { return {}, false }
	c.generation = g
	switch words[0] {
	case "RETIRE":
		if count != 2 { return {}, false }
		c.kind = .Retire
		return c, true
	case "CLOSE":
		if count != 3 && count != 4 { return {}, false }
		c.kind = .Close
	case "CONFIRM":
		if count != 3 { return {}, false }
		c.kind = .Confirm
	case "OPEN":
		if count != 3 { return {}, false }
		c.kind = .Open
	case:
		return {}, false
	}
	r, r_ok := parse_u64(words[2])
	if !r_ok { return {}, false }
	c.request = r
	if count == 4 {
		s, s_ok := parse_i64(words[3])
		if !s_ok { return {}, false }
		c.seconds, c.has_seconds = s, true
	}
	return c, true
}
