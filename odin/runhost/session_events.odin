package runhost

// Pure page decisions for `noko session events`. Nothing here performs IO or
// allocates. The accumulator sees consecutive validated observations and the
// finish decision publishes a page only after a confirmed read.

import rs "../runstate"
import st "../runstore"

SESSION_EVENTS_DEFAULT_LIMIT :: 32
SESSION_EVENTS_MAX_LIMIT :: 64

// One redacted structural row per journal record after the header.
Event_Row :: struct {
	revision: u64,
	kind:     rs.Operation,
	has_key:  bool,
	serial:   u32,
	attempt:  u64,
	outcome:  rs.Outcome,
	cause:    rs.Cause,
}

// Value-owned result. Unused slots are zero. Nothing is borrowed.
Event_Page :: struct {
	session_id:    u64,
	head_revision: u64,
	next_after:    u64,
	has_more:      bool,
	count:         u32,
	rows:          [SESSION_EVENTS_MAX_LIMIT]Event_Row,
}

Page_Acc :: struct {
	after, limit: u64,
	last:         u64,
	started:      bool,
	failed:       bool,
	count:        u32,
	rows:         [SESSION_EVENTS_MAX_LIMIT]Event_Row,
}

// Canonical unsigned decimal including zero. Checked arithmetic.
canonical_u64 :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 || len(s) > 20 || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	v: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, true
}

events_args_ok :: proc(id, after, limit: u64) -> bool {
	return id != 0 && after <= rs.MAX_REVISION && limit >= 1 && limit <= SESSION_EVENTS_MAX_LIMIT
}

acc_init :: proc(acc: ^Page_Acc, after, limit: u64) {
	acc^ = {after = after, limit = limit}
}

event_row_of :: proc(revision: u64, record: ^rs.Record) -> Event_Row {
	row := Event_Row{revision = revision, kind = record.event.op, outcome = record.event.outcome, cause = record.terminal.cause}
	#partial switch record.event.op {
	case .Dispatch, .Progress, .Complete, .Park, .Answer_True, .Answer_False, .Reconcile, .Loss:
		row.has_key = true
		row.serial = record.event.key.ticket.serial
		row.attempt = record.event.key.attempt
	}
	return row
}

// Observation 1 is the header and carries no record. Every later observation
// must be the next revision. Any gap, duplicate or overflow latches failure.
acc_observe :: proc(acc: ^Page_Acc, revision: u64, record: ^rs.Record) {
	if acc.failed {return}
	if !acc.started {
		if revision != 1 || record != nil {acc.failed = true; return}
		acc.started = true
		acc.last = 1
		return
	}
	if record == nil || revision != acc.last + 1 || revision > rs.MAX_REVISION || record.revision != revision {
		acc.failed = true
		return
	}
	acc.last = revision
	base := max(u64(1), acc.after)
	if revision > base && u64(acc.count) < acc.limit {
		if acc.count >= SESSION_EVENTS_MAX_LIMIT {
			acc.failed = true
			return
		}
		acc.rows[acc.count] = event_row_of(revision, record)
		acc.count += 1
	}
}

// Publish only a confirmed, gapless, exactly covered page.
acc_finish :: proc(acc: ^Page_Acc, id, head: u64, confirmed: bool) -> (Event_Page, st.Reason) {
	if !confirmed || acc.failed || !acc.started || head == 0 || head > rs.MAX_REVISION || acc.last != head {
		return {}, .Bad_Result
	}
	if acc.after > head || !events_args_ok(id, acc.after, acc.limit) {
		return {}, .Bad_Result
	}
	base := max(u64(1), acc.after)
	want := min(acc.limit, head - base)
	if u64(acc.count) != want {
		return {}, .Bad_Result
	}
	page := Event_Page{session_id = id, head_revision = head, next_after = acc.after, count = acc.count, rows = acc.rows}
	if acc.count > 0 {
		page.next_after = acc.rows[acc.count - 1].revision
	}
	page.has_more = base + u64(acc.count) < head
	return page, .None
}

@(private)
event_kind_name :: proc "contextless" (o: rs.Operation) -> string {
	switch o {
	case .Reserve: return "reserve"
	case .Dispatch: return "dispatch"
	case .Progress: return "progress"
	case .Complete: return "complete"
	case .Stop: return "stop"
	case .Poll: return "poll"
	case .Recover: return "recover"
	case .Park: return "park"
	case .Answer_True: return "answer_true"
	case .Answer_False: return "answer_false"
	case .Replace_Reserve: return "replace_reserve"
	case .Reconcile: return "reconcile"
	case .Loss: return "loss"
	case .Prompt_Reject: return "prompt_reject"
	case .Prompt_Retry: return "prompt_retry"
	case .Watch_Meta: return "watch_meta"
	}
	return "reserve"
}

@(private)
outcome_name :: proc "contextless" (o: rs.Outcome) -> string {
	switch o {
	case .None: return "none"
	case .Success: return "success"
	case .Failed: return "failed"
	case .Internal: return "internal"
	case .Out_Of_Memory: return "out_of_memory"
	case .Cancelled: return "cancelled"
	case .Timeout: return "timeout"
	case .Lost: return "lost"
	}
	return "none"
}

// The CLI spellings of one row for other typed projections. outcome and cause
// are empty exactly when the CLI prints null.
Event_Row_Names :: struct {
	kind:    string,
	outcome: string,
	cause:   string,
}

event_row_names :: proc "contextless" (row: Event_Row) -> Event_Row_Names {
	names := Event_Row_Names{kind = event_kind_name(row.kind)}
	if row.outcome != .None {names.outcome = outcome_name(row.outcome)}
	if row.cause != .None {names.cause = cause_name(row.cause)}
	return names
}

// Compact JSON for one page. Fixed field order, decimal strings for integers.
format_event_page :: proc(b: ^Builder, page: ^Event_Page) {
	bput(b, "{\"sessionId\":\"")
	bput_u64(b, page.session_id)
	bput(b, "\",\"headRevision\":\"")
	bput_u64(b, page.head_revision)
	bput(b, "\",\"nextAfter\":\"")
	bput_u64(b, page.next_after)
	bput(b, "\",\"hasMore\":")
	bput(b, "true" if page.has_more else "false")
	bput(b, ",\"events\":[")
	for i in 0 ..< int(page.count) {
		row := page.rows[i]
		if i > 0 {bput(b, ",")}
		bput(b, "{\"revision\":\"")
		bput_u64(b, row.revision)
		bput(b, "\",\"kind\":\"")
		bput(b, event_kind_name(row.kind))
		bput(b, "\",\"serial\":")
		if row.has_key {
			bput(b, "\"")
			bput_u64(b, u64(row.serial))
			bput(b, "\"")
		} else {
			bput(b, "null")
		}
		bput(b, ",\"attempt\":")
		if row.has_key {
			bput(b, "\"")
			bput_u64(b, row.attempt)
			bput(b, "\"")
		} else {
			bput(b, "null")
		}
		bput(b, ",\"outcome\":")
		if row.outcome != .None {
			bput(b, "\"")
			bput(b, outcome_name(row.outcome))
			bput(b, "\"")
		} else {
			bput(b, "null")
		}
		bput(b, ",\"cause\":")
		if row.cause != .None {
			bput(b, "\"")
			bput(b, cause_name(row.cause))
			bput(b, "\"")
		} else {
			bput(b, "null")
		}
		bput(b, "}")
	}
	bput(b, "]}\n")
}

// Render one page into a caller buffer. Returns the used length and false when
// the buffer is too small.
render_event_page :: proc(page: ^Event_Page, buf: []u8) -> (n: int, ok: bool) {
	b := Builder{buf = buf, ok = true}
	format_event_page(&b, page)
	return b.n, b.ok
}
