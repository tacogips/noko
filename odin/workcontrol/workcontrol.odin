package workcontrol

// The write authority of one `noko work serve --write-once` launch generation
// (docs/migration/noko-graphql-work-control.md). The transport lifecycle stays
// in odin/runtimesession. This package owns only the small value decisions of
// one confirmed signed handover edit.
//
//   replies <= confirmed <= applies <= dispatches <= attempts <= 1
//
// Pure: no IO, no host, store, cmd, workcli or vendor import. Every transition
// returns whether it was accepted and leaves the whole value unchanged when it
// was refused, with one exception. A decision that finds the grant expired
// retires it, because retirement is monotone and expiry is final. A settlement
// of an already dispatched edit may be recorded after retirement so cleanup can
// finish, but a reply is suppressed once the grant is retired or expired.

// The seven signed actions. None is never a valid grant.
Action :: enum u8 {
	None,
	Assign,
	Deliver,
	Reject,
	Retry,
	Supersede,
	Accept,
	Reopen,
}

Digest :: [32]u8

// The grant lifetime in nanoseconds is 1 through 60 seconds.
MIN_TTL_NS :: u64(1_000_000_000)
MAX_TTL_NS :: u64(60_000_000_000)

// Counters leave room for one increment. Both the store version and the task
// revision must be below this bound.
MAX_COUNTER :: u64(0xffff_ffff_ffff_ffff)

// Widest canonical u64 decimal.
MAX_DECIMAL_DIGITS :: 20

Grant :: struct {
	action:      Action, // the bound operation, fixed at init
	generation:  u64, // nonzero identity of this launch generation
	version:     u64, // the bound store version V, positive with room for one increment
	revision:    u64, // the bound task revision R, positive with room for one increment
	entry:       Digest, // the bound history entry ID E
	deadline:    u64, // monotonic nanoseconds since launch start, exclusive
	attempts:    u8,
	dispatches:  u8,
	applies:     u8,
	confirmed:   u8,
	replies:     u8,
	closed:      bool, // a settlement of either kind was recorded
	retired:     bool,
}

// What the host verified about one decoded request before any store was
// opened. The numeric and entry bindings are compared here. scope_ok says the
// topic, task, actor, canonical round trip and operation matched the launch.
// proof_ok says the detached signature verified.
Binding :: struct {
	action:   Action,
	version:  u64,
	revision: u64,
	entry:    Digest,
	scope_ok: bool,
	proof_ok: bool,
}

wc_valid_action :: proc "contextless" (a: Action) -> bool {
	return a >= .Assign && a <= .Reopen
}

// Bind a fresh generation. now is the monotonic time since launch start at the
// moment of binding. Rejects an invalid action, a zero generation, counters
// that are zero or without room for one increment, a zero entry, a TTL outside
// one to sixty seconds and an overflowing deadline.
wc_init :: proc "contextless" (g: ^Grant, action: Action, generation, version, revision: u64, entry: Digest, now, ttl: u64) -> bool {
	if g == nil || !wc_valid_action(action) || generation == 0 { return false }
	if version == 0 || version == MAX_COUNTER || revision == 0 || revision == MAX_COUNTER { return false }
	if entry == (Digest{}) { return false }
	if ttl < MIN_TTL_NS || ttl > MAX_TTL_NS || now > MAX_COUNTER - ttl { return false }
	g^ = Grant{action = action, generation = generation, version = version, revision = revision, entry = entry, deadline = now + ttl}
	return true
}

@(private)
wc_live :: proc "contextless" (g: ^Grant, generation: u64) -> bool {
	return g != nil && wc_valid_action(g.action) && generation != 0 && generation == g.generation && !g.retired
}

// Expiry at equality. A retired grant is expired for every purpose.
wc_expired :: proc "contextless" (g: ^Grant, now: u64) -> bool {
	return g == nil || g.retired || now >= g.deadline
}

// Retire an expired grant in place. Reports whether the grant is now unusable.
@(private)
wc_expire :: proc "contextless" (g: ^Grant, now: u64) -> bool {
	if g.retired { return true }
	if now >= g.deadline {
		g.retired = true
		return true
	}
	return false
}

// Reserve the one attempt. Transport framing, 401 and disconnect spend it too.
wc_reserve :: proc "contextless" (g: ^Grant, generation: u64) -> bool {
	if !wc_live(g, generation) || g.attempts != 0 { return false }
	g.attempts = 1
	return true
}

// The binding decision at the point of dispatch. It is the production decision
// the Quint replay drives. It needs a live grant, a reserved and unspent
// attempt, an unexpired grant and the full binding of action, version,
// revision, entry, scope and proof.
wc_dispatch_ok :: proc "contextless" (g: ^Grant, generation: u64, b: Binding, now: u64) -> bool {
	if !wc_live(g, generation) || g.attempts != 1 || g.dispatches != 0 || now >= g.deadline { return false }
	return b.scope_ok && b.proof_ok && b.action == g.action && b.version == g.version && b.revision == g.revision && b.entry == g.entry
}

// Spend the one dispatch immediately before entering the store owner. Refused
// leaves the grant unchanged, except that an expired grant is retired.
wc_dispatch :: proc "contextless" (g: ^Grant, generation: u64, b: Binding, now: u64) -> bool {
	if wc_live(g, generation) && wc_expire(g, now) { return false }
	if !wc_dispatch_ok(g, generation, b, now) { return false }
	g.dispatches = 1
	return true
}

// The recheck of time and generation immediately before handing off to apply.
// It counts the one apply call. After this point expiry cannot undo a commit.
wc_apply :: proc "contextless" (g: ^Grant, generation: u64, now: u64) -> bool {
	if !wc_live(g, generation) { return false }
	if wc_expire(g, now) { return false }
	if g.dispatches != 1 || g.applies != 0 { return false }
	g.applies = 1
	return true
}

// Record how the one dispatch ended. A confirmed settlement needs the apply
// call. Any other end closes the attempt. Allowed after retirement so cleanup
// can finish. Never repeats.
wc_settle :: proc "contextless" (g: ^Grant, generation: u64, confirmed: bool) -> bool {
	if g == nil || !wc_valid_action(g.action) || generation == 0 || generation != g.generation { return false }
	if g.dispatches != 1 || g.closed { return false }
	if confirmed {
		if g.applies != 1 { return false }
		g.confirmed = 1
	}
	g.closed = true
	return true
}

// The decision to hand a success to the transport. Late success is suppressed.
wc_reply :: proc "contextless" (g: ^Grant, generation: u64, now: u64) -> bool {
	if !wc_live(g, generation) || g.confirmed != 1 || g.replies != 0 { return false }
	if wc_expire(g, now) { return false }
	g.replies = 1
	return true
}

// Stop, expiry or release retires the grant. Monotone, and a repeat is refused.
wc_retire :: proc "contextless" (g: ^Grant) -> bool {
	if g == nil || g.retired { return false }
	g.retired = true
	return true
}

// A lost delivery never restores a right. This is only a probe for tests and
// the model. It never changes state.
wc_can_rearm :: proc "contextless" (g: ^Grant) -> bool {
	return g != nil && g.attempts == 0 && !g.retired && wc_valid_action(g.action)
}

wc_invariant :: proc "contextless" (g: ^Grant) -> bool {
	if g == nil { return false }
	if g.attempts > 1 || g.dispatches > g.attempts || g.applies > g.dispatches { return false }
	if g.confirmed > g.applies || g.replies > g.confirmed { return false }
	if g.confirmed == 1 && !g.closed { return false }
	if g.closed && g.dispatches != 1 { return false }
	if g.dispatches == 1 && (!wc_valid_action(g.action) || g.generation == 0 || g.version == 0 || g.revision == 0) { return false }
	return true
}

// The scope of one signed action as decided from the operation text, for the
// launch parser. The names are the CLI operation names.
wc_action_of :: proc "contextless" (name: string) -> Action {
	switch name {
	case "assign": return .Assign
	case "deliver": return .Deliver
	case "reject": return .Reject
	case "retry": return .Retry
	case "supersede": return .Supersede
	case "accept": return .Accept
	case "reopen": return .Reopen
	}
	return .None
}

// Write one quoted JSON string of text into a slot of exactly width + 2 bytes,
// followed by spaces. The total length never changes, so a reserved response
// keeps its exact size. Only letters, digits and hyphens are accepted, so no
// escaping is ever needed. Returns false for a wrong slot size or longer text.
wc_fill_text :: proc "contextless" (slot: []u8, width: int, text: string) -> bool {
	if width < 1 || len(slot) != width + 2 || len(text) < 1 || len(text) > width { return false }
	for i in 0 ..< len(text) {
		c := text[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || c == '-') { return false }
	}
	slot[0] = '"'
	copy(slot[1:], text)
	slot[1 + len(text)] = '"'
	for k in 2 + len(text) ..< len(slot) { slot[k] = ' ' }
	return true
}

// Write v as a canonical decimal into a slot of MAX_DECIMAL_DIGITS + 2 bytes.
wc_fill_decimal :: proc "contextless" (slot: []u8, v: u64) -> bool {
	if len(slot) != MAX_DECIMAL_DIGITS + 2 { return false }
	digits: [MAX_DECIMAL_DIGITS]u8
	i := len(digits)
	x := v
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	n := len(digits) - i
	slot[0] = '"'
	copy(slot[1:], digits[i:])
	slot[1 + n] = '"'
	for k in 2 + n ..< len(slot) { slot[k] = ' ' }
	return true
}
