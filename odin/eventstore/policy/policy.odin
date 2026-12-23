package eventstore_policy

// Pure decisions for R5 local event delivery. No file, SQLite, process, clock,
// network, environment or CLI access. The store package turns each verdict
// into one checked effect. Run completion is never an input here, so it cannot
// influence receipt or cursor decisions.

// Delivery phase of one stored event. Confirmed is the only phase that has a
// receipt and the only phase counted in the committed cursor prefix.
Phase :: enum u8 {
	Pending,
	Issued,
	Uncertain,
	Confirmed,
}

// Facts the store reloads under the exclusive lock before a receive.
// key_found means a row with the same source and event ID exists. key_same
// means that row also has this position, payload bytes and sink binding.
// position_held means another event ID owns this position. unsettled means
// the source already has a row that is not confirmed.
Receive_Facts :: struct {
	cursor:        i64,
	key_found:     bool,
	key_same:      bool,
	position_held: bool,
	unsettled:     bool,
}

Receive_Verdict :: enum u8 {
	Accept,
	Duplicate,
	Conflict,
	Overlap,
	Gap,
	Exhausted,
	Invalid,
}

// Existing keys are compared first, even behind the cursor. Exhaustion is
// checked before any addition to the cursor.
receive_decide :: proc "contextless" (position: i64, f: Receive_Facts) -> Receive_Verdict {
	if position <= 0 || f.cursor < 0 {
		return .Invalid
	}
	if f.key_found {
		return .Duplicate if f.key_same else .Conflict
	}
	if f.position_held {
		return .Conflict
	}
	if f.unsettled {
		return .Overlap
	}
	if f.cursor == max(i64) {
		return .Exhausted
	}
	if position != f.cursor + 1 {
		return .Gap
	}
	return .Accept
}

// authorized means instance, source, event, position and token all matched the
// stored row. cancelled is the caller cancellation flag read just before the
// effect.
Deliver_Facts :: struct {
	phase:      Phase,
	published:  bool,
	authorized: bool,
	cancelled:  bool,
}

Deliver_Verdict :: enum u8 {
	Refuse,
	Cancel,
	Issue,
	Awaiting_Ack,
	Mark_Uncertain,
	Blocked,
	Confirmed,
}

// Only a pending row may be issued. An issued row without a durable success
// marker belongs to a lost owner and becomes uncertain. Nothing here permits
// a second publication.
deliver_decide :: proc "contextless" (f: Deliver_Facts) -> Deliver_Verdict {
	if !f.authorized {
		return .Refuse
	}
	switch f.phase {
	case .Confirmed:
		return .Confirmed
	case .Pending:
		return .Cancel if f.cancelled else .Issue
	case .Issued:
		return .Awaiting_Ack if f.published else .Mark_Uncertain
	case .Uncertain:
		return .Blocked
	}
	return .Refuse
}

// Result of the one publication attempt of an issued row.
Attempt :: enum u8 {
	Published,
	Failed,
	Interrupted,
}

Settle :: enum u8 {
	Keep_Issued_Published,
	Mark_Uncertain,
}

// After issue any failure, interruption or ambiguity is uncertain. Absence of
// an error is not evidence, only a synced publication is.
settle_attempt :: proc "contextless" (a: Attempt) -> Settle {
	return .Keep_Issued_Published if a == .Published else .Mark_Uncertain
}

// Result of reopening the exact final sink file and comparing the whole frame.
Evidence :: enum u8 {
	Missing,
	Mismatch,
	Verified,
}

Ack_Facts :: struct {
	phase:      Phase,
	authorized: bool,
	evidence:   Evidence,
	cursor:     i64,
	position:   i64,
	cancelled:  bool,
}

Ack_Verdict :: enum u8 {
	Refuse,
	Not_Pending,
	Missing,
	Mismatch,
	Cancel,
	Conflict,
	Confirm,
	Already,
}

// A mismatched retry is refused even after confirmation. Pending cannot be
// acknowledged. Missing or mismatched evidence leaves the cursor unchanged.
ack_decide :: proc "contextless" (f: Ack_Facts) -> Ack_Verdict {
	if !f.authorized {
		return .Refuse
	}
	switch f.phase {
	case .Confirmed:
		return .Already
	case .Pending:
		return .Not_Pending
	case .Issued, .Uncertain:
	}
	switch f.evidence {
	case .Missing:
		return .Missing
	case .Mismatch:
		return .Mismatch
	case .Verified:
	}
	if f.cancelled {
		return .Cancel
	}
	if _, ok := next_cursor(f.cursor, f.position); !ok {
		return .Conflict
	}
	return .Confirm
}

// The cursor moves only from its expected predecessor, never wraps and never
// decreases.
next_cursor :: proc "contextless" (cursor, position: i64) -> (next: i64, ok: bool) {
	if cursor < 0 || cursor == max(i64) || position != cursor + 1 {
		return cursor, false
	}
	return position, true
}

// Store format of one ledger. Legacy stores keep the fixed local-sink-1
// binding and carry no durable pre-effect record of an attempt.
Format :: enum u8 {
	Legacy_V1,
	Bound_V2,
}

Reconcile_Action :: enum u8 {
	Retry,
	Quarantine,
}

// Facts the store reloads under the exclusive lock. evidence is the verified
// sink evidence. zero_effects is true only when every attempt generation is
// durably unarmed with no receipt and no publication, the staging namespace is
// clean, custody is exclusive and every earlier owner is fenced. Absence
// alone never sets it. revision_ok means the request revision is current.
Reconcile_Facts :: struct {
	format:       Format,
	phase:        Phase,
	authorized:   bool,
	revision_ok:  bool,
	sink_ok:      bool,
	evidence:     Evidence,
	known:        bool,
	zero_effects: bool,
	quarantined:  bool,
	cancelled:    bool,
}

Reconcile_Verdict :: enum u8 {
	Refuse,
	Unsupported,
	Stale,
	Wrong_Sink,
	Not_Uncertain,
	Cancel,
	Grant_Retry,
	Seal_Quarantine,
	Remain_Uncertain,
}

// Never sends and never confirms. A retry grant needs verified absence and
// proven zero effects. Mismatch can only be sealed as a dead letter. Unknown
// evidence leaves the event uncertain.
reconcile_decide :: proc "contextless" (action: Reconcile_Action, f: Reconcile_Facts) -> Reconcile_Verdict {
	if !f.authorized {
		return .Refuse
	}
	if f.format != .Bound_V2 {
		return .Unsupported
	}
	if !f.revision_ok {
		return .Stale
	}
	if !f.sink_ok {
		return .Wrong_Sink
	}
	if f.phase != .Uncertain || f.quarantined {
		return .Not_Uncertain
	}
	if f.cancelled {
		return .Cancel
	}
	if !f.known {
		return .Remain_Uncertain
	}
	switch action {
	case .Retry:
		if f.evidence == .Missing && f.zero_effects {
			return .Grant_Retry
		}
	case .Quarantine:
		if f.evidence == .Mismatch || (f.evidence == .Missing && !f.zero_effects) {
			return .Seal_Quarantine
		}
	}
	return .Remain_Uncertain
}

// Closed set of local sinks a version 2 store can bind. Each sink owns one
// fixed private directory below `sink`. Identifiers never reach a path.
Sink :: enum u8 {
	Local_Sink_1,
	Local_Sink_2,
}

SINKS := [2]Sink{.Local_Sink_1, .Local_Sink_2}

sink_name :: proc "contextless" (s: Sink) -> string {
	switch s {
	case .Local_Sink_1:
		return "local-sink-1"
	case .Local_Sink_2:
		return "local-sink-2"
	}
	return ""
}

sink_dir :: proc "contextless" (s: Sink) -> string {
	switch s {
	case .Local_Sink_1:
		return "sink-1"
	case .Local_Sink_2:
		return "sink-2"
	}
	return ""
}

parse_sink :: proc "contextless" (text: string) -> (s: Sink, ok: bool) {
	for candidate in SINKS {
		if sink_name(candidate) == text {
			return candidate, true
		}
	}
	return .Local_Sink_1, false
}

// Skip keeps the R5 rule that an unsettled head refuses every overlap. Queue
// admits one waiting successor at exactly head plus one.
Source_Policy :: enum u8 {
	Skip,
	Queue,
}

parse_source_policy :: proc "contextless" (text: string) -> (p: Source_Policy, ok: bool) {
	switch text {
	case "skip":
		return .Skip, true
	case "queue":
		return .Queue, true
	}
	return .Skip, false
}

BINDINGS_MAX :: 16

// Immutable mapping of one source. source borrows its text.
Binding :: struct {
	source: string,
	sink:   Sink,
	mode:   Source_Policy,
}

// Parses SOURCE=SINK,POLICY. Every other shape is refused.
parse_binding :: proc "contextless" (text: string) -> (b: Binding, ok: bool) {
	eq, comma := -1, -1
	for i in 0 ..< len(text) {
		if text[i] == '=' && eq < 0 {
			eq = i
		} else if text[i] == ',' && eq >= 0 && comma < 0 {
			comma = i
		}
	}
	if eq < 0 || comma < 0 {
		return {}, false
	}
	b.source = text[:eq]
	if !valid_id(b.source) {
		return {}, false
	}
	b.sink = parse_sink(text[eq + 1:comma]) or_return
	b.mode = parse_source_policy(text[comma + 1:]) or_return
	return b, true
}

// One to BINDINGS_MAX entries with valid and distinct source IDs.
bindings_valid :: proc "contextless" (list: []Binding) -> bool {
	if len(list) < 1 || len(list) > BINDINGS_MAX {
		return false
	}
	for b, i in list {
		if !valid_id(b.source) {
			return false
		}
		for j in 0 ..< i {
			if list[j].source == b.source {
				return false
			}
		}
	}
	return true
}

// Facts the store reloads under the exclusive lock before a bound receive.
// head means a non-waiting unsettled row exists. waiter means a waiting row
// exists. quarantined means a sealed dead letter blocks the source.
Bound_Receive_Facts :: struct {
	cursor:        i64,
	mode:          Source_Policy,
	key_found:     bool,
	key_same:      bool,
	position_held: bool,
	quarantined:   bool,
	head:          bool,
	waiter:        bool,
}

Bound_Receive_Verdict :: enum u8 {
	Accept,
	Accept_Waiting,
	Duplicate,
	Conflict,
	Overlap,
	Gap,
	Exhausted,
	Invalid,
	Quarantined,
}

// Exact duplicates and conflicts come first. A waiter is admitted only for a
// queue source at exactly cursor plus two. Bounds are checked before any sum.
bound_receive_decide :: proc "contextless" (position: i64, f: Bound_Receive_Facts) -> Bound_Receive_Verdict {
	if position <= 0 || f.cursor < 0 {
		return .Invalid
	}
	if f.key_found {
		return .Duplicate if f.key_same else .Conflict
	}
	if f.position_held {
		return .Conflict
	}
	if f.quarantined {
		return .Quarantined
	}
	if f.head {
		if f.mode != .Queue || f.waiter {
			return .Overlap
		}
		if f.cursor > max(i64) - 2 {
			return .Exhausted
		}
		return .Accept_Waiting if position == f.cursor + 2 else .Gap
	}
	if f.cursor == max(i64) {
		return .Exhausted
	}
	if position != f.cursor + 1 {
		return .Gap
	}
	return .Accept
}

// Checks shared by bound deliver and ack before the R5 decision runs.
// revision_ok is true for a read-only repeat of a settled result.
Gate_Facts :: struct {
	authorized:  bool,
	revision_ok: bool,
	sink_ok:     bool,
	quarantined: bool,
	waiting:     bool,
}

Gate_Verdict :: enum u8 {
	Refuse,
	Stale,
	Wrong_Sink,
	Quarantined,
	Not_Head,
	Pass,
}

bound_gate :: proc "contextless" (f: Gate_Facts) -> Gate_Verdict {
	if !f.authorized {
		return .Refuse
	}
	if !f.revision_ok {
		return .Stale
	}
	if !f.sink_ok {
		return .Wrong_Sink
	}
	if f.quarantined {
		return .Quarantined
	}
	if f.waiting {
		return .Not_Head
	}
	return .Pass
}

// Durable attempt history of one event, reloaded under the exclusive lock.
// open counts attempts whose owner is not closed. consistent means the history
// is non-empty and its newest generation is the event generation.
History_Facts :: struct {
	attempts:   i64,
	armed:      i64,
	published:  i64,
	open:       i64,
	receipt:    bool,
	stage:      bool,
	consistent: bool,
	custody:    bool,
}

// True only when no attempt could have linked a final leaf. Every generation
// is durably unarmed, none is published, no owner is open, no receipt exists,
// the staging namespace is clean and the caller holds exclusive custody.
zero_effects :: proc "contextless" (f: History_Facts) -> bool {
	return f.consistent && f.custody && f.attempts > 0 && f.armed == 0 && f.published == 0 && f.open == 0 && !f.receipt && !f.stage
}
