package sessiondiff

import fr "../flowrun"
import rs "../runstate"

// Deterministic record fold. The caller feeds the revision-one header and each
// committed record in order, only while the surrounding read is provisional.
// Any impossible transition poisons the fold. A poisoned fold never yields a
// projection. This checks recorded metadata only. It cannot reconstruct
// unissued steps, execute the plan or verify payload contents.

Fold :: struct {
	header:   rs.Header,
	policy:   Policy,
	next:     u64,
	highest:  u64,
	live_n:   u32,
	done:     bool,
	failed:   bool,
	// Serial slots held before the first issued ticket. It is 0 for plain runs
	// and 1 for a worker wave child, which reserves the wave context.
	base_used: u32,
	terminal: rs.Terminal,
	wait:     rs.Wait_Phase,
	park:     rs.Key,
	proj:     Projection,
}

fold_init :: proc(f: ^Fold, header: rs.Header, policy: Policy, base_used: u32 = 0) -> bool {
	f^ = {}
	if !rs.header_valid(header) || base_used > MAX_BASE_USED || base_used >= header.limit {
		f.failed = true
		return false
	}
	f.header = header
	f.policy = policy
	f.base_used = base_used
	f.next = 1
	return true
}

key_zero :: proc "contextless" (k: rs.Key) -> bool {
	return k == rs.Key{}
}

@(private)
row_of :: proc(f: ^Fold, t: fr.Ticket) -> (^Row, bool) {
	if t.run_id != f.header.identity.run_id || t.serial <= f.base_used || t.serial - f.base_used > f.proj.row_count {return nil, false}
	row := &f.proj.rows[t.serial - 1 - f.base_used]
	if row.step != t.step || row.wave != t.wave || row.item != t.item {return nil, false}
	return row, true
}

@(private)
live_row :: proc(f: ^Fold, key: rs.Key, want: State) -> (^Row, bool) {
	if key.identity != f.header.identity || key.attempt == 0 {return nil, false}
	row, ok := row_of(f, key.ticket)
	if !ok || row.state != want || row.attempt != key.attempt {return nil, false}
	return row, true
}

@(private)
ticket_shape_ok :: proc(f: ^Fold, t: fr.Ticket) -> bool {
	return t.run_id == f.header.identity.run_id && t.serial != 0 && t.serial <= f.header.limit &&
		t.step < fr.MAX_STEPS && t.wave < t.serial && t.item < fr.MAX_ITEMS && (t.wave != 0 || t.item == 0)
}

@(private)
issue_new :: proc(f: ^Fold, key: rs.Key) -> bool {
	t := key.ticket
	if key.identity != f.header.identity || !ticket_shape_ok(f, t) || t.serial != f.base_used + f.proj.row_count + 1 ||
	   f.proj.row_count >= MAX_ROWS || key.attempt != f.highest + 1 || f.live_n >= fr.MAX_CONCURRENCY {return false}
	f.proj.rows[f.proj.row_count] = Row{step = t.step, wave = t.wave, item = t.item, state = .Reserved,
		attempt = key.attempt, issuances = 1}
	f.proj.row_count += 1
	f.highest = key.attempt
	f.live_n += 1
	return true
}

// Recovery replaces the whole reserved wave in serial order with fresh attempts.
@(private)
reissue :: proc(f: ^Fold, rec: ^rs.Record) -> bool {
	n := int(rec.issued_count)
	if n == 0 || u32(n) != f.live_n {return false}
	idx := 0
	prev: u32
	for i in 0 ..< int(f.proj.row_count) {
		row := &f.proj.rows[i]
		if row.state != .Reserved && row.state != .Dispatched {continue}
		if row.state != .Reserved || idx >= n {return false}
		key := rec.issued[idx]
		if key.identity != f.header.identity || key.ticket.serial != f.base_used + u32(i + 1) || key.ticket.serial <= prev ||
		   !ticket_shape_ok(f, key.ticket) || key.ticket.step != row.step || key.ticket.wave != row.wave ||
		   key.ticket.item != row.item || key.attempt != f.highest + 1 + u64(idx) {return false}
		prev = key.ticket.serial
		idx += 1
	}
	if idx != n {return false}
	idx = 0
	for i in 0 ..< int(f.proj.row_count) {
		row := &f.proj.rows[i]
		if row.state != .Reserved {continue}
		row.attempt = rec.issued[idx].attempt
		row.issuances += 1
		idx += 1
	}
	f.highest += u64(n)
	return true
}

@(private)
outcome_cause :: proc "contextless" (o: rs.Outcome) -> rs.Cause {
	#partial switch o {
	case .Failed: return .Failed
	case .Internal: return .Internal
	case .Out_Of_Memory: return .Out_Of_Memory
	case .Timeout: return .Timeout
	case .Cancelled: return .Cancelled
	}
	return .None
}

@(private)
ref_present :: proc "contextless" (r: rs.Ref) -> bool {
	return r.size != 0 && r.hash != [32]u8{}
}

// Validate and apply one closure. Returns the key it closed.
@(private)
close_row :: proc(f: ^Fold, rec: ^rs.Record, c: rs.Receipt, terminal: bool) -> (key: rs.Key, ok: bool) {
	row, found := row_of(f, c.ticket)
	if !found || c.attempt != row.attempt || c.revision != rec.revision || c.attempt == 0 {return {}, false}
	key = rs.Key{identity = f.header.identity, ticket = c.ticket, attempt = c.attempt}
	event_key := rec.event.key
	switch c.disposition {
	case .Success:
		if row.state != .Dispatched || rec.event.op != .Complete || rec.event.outcome != .Success ||
		   event_key != key || !ref_present(c.output) || c.failure != .None {return {}, false}
		row.output = c.output
	case .Failure:
		if row.state != .Dispatched || rec.event.op != .Complete || !terminal || event_key != key ||
		   c.failure == .None || c.failure != outcome_cause(rec.event.outcome) || c.output != (rs.Ref{}) {return {}, false}
		row.failure = c.failure
	case .Unlaunched:
		if row.state != .Reserved || !terminal || c.output != (rs.Ref{}) || c.failure != .None {return {}, false}
	case .Uncertain:
		if row.state != .Dispatched || !terminal || c.output != (rs.Ref{}) || c.failure != .None {return {}, false}
	case .Absent:
		return {}, false
	}
	row.state = State(u8(c.disposition) + 2)
	f.live_n -= 1
	return key, true
}

@(private)
terminal_ok :: proc(f: ^Fold, rec: ^rs.Record, completed: rs.Key, have_completed: bool, completed_state: rs.Disposition, completed_ref: rs.Ref) -> bool {
	t := rec.terminal
	id := f.header.identity
	if u8(t.cause) > u8(rs.Cause.Out_Of_Memory) || t.identity != id || t.revision != rec.revision ||
	   t.used != f.base_used + f.proj.row_count || t.highest_attempt != f.highest || f.live_n != 0 {return false}
	// Uncertain keys follow closure order. Unused slots stay zero.
	n := 0
	for i in 0 ..< int(rec.closed_count) {
		c := rec.closed[i]
		if c.disposition != .Uncertain {continue}
		if n >= len(t.uncertain) || t.uncertain[n] != (rs.Key{identity = id, ticket = c.ticket, attempt = c.attempt}) {return false}
		n += 1
	}
	if t.uncertain_count != u32(n) {return false}
	for i in n ..< len(t.uncertain) {
		if !key_zero(t.uncertain[i]) {return false}
	}
	if have_completed && completed_state == .Failure {
		if t.cause != outcome_cause(rec.event.outcome) || t.decisive != completed {return false}
		return t.sink == (rs.Ref{})
	}
	if t.cause == .Succeeded {
		return have_completed && completed_state == .Success && t.decisive == completed && ref_present(t.sink) &&
			t.sink == completed_ref
	}
	if t.sink != (rs.Ref{}) {return false}
	if !key_zero(t.decisive) {
		// Only an uncertain closure may be decisive when nothing failed.
		found := false
		for i in 0 ..< int(rec.closed_count) {
			c := rec.closed[i]
			if c.disposition == .Uncertain && t.decisive == (rs.Key{identity = id, ticket = c.ticket, attempt = c.attempt}) {found = true}
		}
		if !found {return false}
	} else if t.cause == .Stalled {
		return false
	}
	return true
}

fold_step :: proc(f: ^Fold, revision: u64, rec: ^rs.Record) -> bool {
	if f == nil || f.failed {return false}
	if !fold_step_inner(f, revision, rec) {
		f.failed = true
		return false
	}
	return true
}

@(private)
fold_step_inner :: proc(f: ^Fold, revision: u64, rec: ^rs.Record) -> bool {
	if f.done || revision == 0 || revision != f.next || revision > rs.MAX_REVISION {return false}
	if rec == nil {
		if revision != 1 {return false}
		f.next = 2
		return true
	}
	if revision < 2 || rec.revision != revision || rec.expected != revision - 1 || rec.identity != f.header.identity ||
	   rec.issued_count > 2 || rec.closed_count > 2 || u8(rec.event.op) > u8(rs.Operation.Answer_False) {return false}
	for i in int(rec.issued_count) ..< len(rec.issued) {
		if !key_zero(rec.issued[i]) {return false}
	}
	for i in int(rec.closed_count) ..< len(rec.closed) {
		if rec.closed[i] != (rs.Receipt{}) {return false}
	}
	terminal := rec.terminal.cause != .None
	if !terminal && rec.terminal != (rs.Terminal{}) {return false}
	op := rec.event.op
	keyed := op == .Dispatch || op == .Progress || op == .Complete || op == .Park || op == .Answer_True ||
		op == .Answer_False
	if !keyed && !key_zero(rec.event.key) {return false}
	if (op == .Complete) != (rec.event.outcome != .None) || (op == .Stop) != (rec.event.reason != .None) {return false}
	if terminal {
		if rec.issued_count != 0 {return false}
	} else {
		switch op {
		case .Reserve:
			if rec.issued_count != 1 || !issue_new(f, rec.issued[0]) {return false}
		case .Recover:
			if f.wait == .Pending || !reissue(f, rec) {return false}
		case .Dispatch:
			if rec.issued_count != 0 || rec.closed_count != 0 || f.wait == .Pending {return false}
			row, ok := live_row(f, rec.event.key, .Reserved)
			if !ok {return false}
			row.state = .Dispatched
		case .Progress:
			if rec.issued_count != 0 || rec.closed_count != 0 {return false}
			if _, ok := live_row(f, rec.event.key, .Dispatched); !ok {return false}
		case .Complete:
			if rec.issued_count != 0 || rec.closed_count != 1 {return false}
		case .Park:
			// One park per run, only for the sole live reservation. The row stays Reserved.
			if rec.issued_count != 0 || rec.closed_count != 0 || f.wait != .None || f.live_n != 1 {return false}
			if _, ok := live_row(f, rec.event.key, .Reserved); !ok {return false}
			f.wait = .Pending
			f.park = rec.event.key
		case .Answer_True, .Answer_False:
			if rec.issued_count != 0 || rec.closed_count != 0 || f.wait != .Pending || f.live_n != 1 ||
			   rec.event.key != f.park {return false}
			if _, ok := live_row(f, rec.event.key, .Reserved); !ok {return false}
			f.wait = .Answered
		case .Stop, .Poll, .Replace_Reserve:
			// Replace_Reserve is monitored-only; this reader accepts no monitored runs.
			return false
		}
		if (op == .Reserve || op == .Recover) && rec.closed_count != 0 {return false}
	}
	// Closures in strict serial order.
	completed: rs.Key
	completed_ref: rs.Ref
	completed_state := rs.Disposition.Absent
	have_completed := false
	prev: u32
	for i in 0 ..< int(rec.closed_count) {
		c := rec.closed[i]
		if c.ticket.serial <= prev {return false}
		prev = c.ticket.serial
		key, ok := close_row(f, rec, c, terminal)
		if !ok {return false}
		if key == rec.event.key && (c.disposition == .Success || c.disposition == .Failure) {
			completed, completed_state, completed_ref, have_completed = key, c.disposition, c.output, true
		}
	}
	if op == .Complete && rec.event.outcome != .Lost && !have_completed {return false}
	if op != .Complete && have_completed {return false}
	if terminal {
		if !terminal_ok(f, rec, completed, have_completed, completed_state, completed_ref) {return false}
		f.done = true
		f.terminal = rec.terminal
	} else if op == .Complete && completed_state != .Success {
		return false
	}
	f.next = revision + 1
	return true
}

// Finish a successful read. The head must equal the journal's own summary.
// On success the projection is final and rows carry occurrence and order.
fold_finish :: proc(f: ^Fold, summary: rs.Terminal, revision: u64) -> (^Projection, bool) {
	if f == nil || f.failed || f.next != revision + 1 || revision == 0 {return nil, false}
	if f.done {
		if summary != f.terminal {return nil, false}
	} else if summary != (rs.Terminal{}) {
		return nil, false
	}
	p := &f.proj
	p.run_id = f.header.identity.run_id
	p.revision = revision
	p.base_used = f.base_used
	p.definition = f.header.identity.definition
	p.policy = f.policy
	finish_rows(p)
	t := &p.terminal
	t^ = {cause = f.terminal.cause, used = f.terminal.used, highest_attempt = f.terminal.highest_attempt, sink = f.terminal.sink}
	if f.done {
		t.decisive = coord_of(p, f.terminal.decisive)
		t.uncertain_count = f.terminal.uncertain_count
		for i in 0 ..< int(t.uncertain_count) {
			t.uncertain[i] = coord_of(p, f.terminal.uncertain[i])
		}
	}
	return p, true
}

@(private)
coord_of :: proc(p: ^Projection, k: rs.Key) -> Coord {
	if key_zero(k) || k.ticket.serial <= p.base_used || k.ticket.serial - p.base_used > p.row_count {return {}}
	r := p.rows[k.ticket.serial - 1 - p.base_used]
	return {present = true, step = r.step, wave = r.wave, item = r.item, occurrence = r.occurrence, attempt = k.attempt}
}

row_less :: proc "contextless" (a, b: Row) -> bool {
	if a.step != b.step {return a.step < b.step}
	if a.wave != b.wave {return a.wave < b.wave}
	if a.item != b.item {return a.item < b.item}
	return a.occurrence < b.occurrence
}

// Compute occurrence numbers in issuance order and the sorted order index.
finish_rows :: proc "contextless" (p: ^Projection) {
	n := int(p.row_count)
	for i in 0 ..< n {
		occ: u32
		for j in 0 ..< i {
			r := p.rows[j]
			if r.step == p.rows[i].step && r.wave == p.rows[i].wave && r.item == p.rows[i].item {occ += 1}
		}
		p.rows[i].occurrence = occ
	}
	for i in 0 ..< n {
		pos := i
		for pos > 0 && row_less(p.rows[i], p.rows[p.order[pos - 1]]) {
			p.order[pos] = p.order[pos - 1]
			pos -= 1
		}
		p.order[pos] = u16(i)
	}
}
