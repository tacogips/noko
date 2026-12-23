// Pure filter, order, page and latest decisions of the confirmed session
// directory. Production and ITF replay share these procedures. Nothing here
// reads a store, a clock, an environment or a socket and nothing allocates.
// See docs/migration/noko-session-directory.md.
package sessiondirectory

MAX_ROWS :: 256
MAX_PAGE :: 64
DEFAULT_LIMIT :: 10
MAX_WORKFLOW :: 128

Status :: enum u8 {
	Nonterminal,
	Completed,
	Cancelled,
	Failed,
}

Op :: enum u8 {
	List,
	Latest,
}

Reason :: enum u8 {
	None,
	Invalid, // the request itself is not admissible
	Unavailable, // absent cursor, latest across boots or bad row set
	Capacity, // more rows than one scan may hold
}

// An omitted filter is nil. A cursor of zero is omitted because run ids are
// nonzero. Latest takes no status, limit or cursor and leaves them zero.
Request :: struct {
	op:       Op,
	workflow: Maybe(string), // borrowed for the call
	status:   Maybe(Status),
	limit:    int,
	after:    u64,
}

// One confirmed run. The id is copied, so a row borrows nothing.
Row :: struct {
	run_id:       u64,
	start_ms:     u64,
	boot:         [16]u8,
	status:       Status,
	workflow_len: u8,
	workflow:     [MAX_WORKFLOW]u8,
}

// The only fields a surface may publish.
Item :: struct {
	run_id:       u64,
	status:       Status,
	workflow_len: u8,
	workflow:     [MAX_WORKFLOW]u8,
}

// Inline and owned. Unused slots are zero.
Page :: struct {
	count: int,
	items: [MAX_PAGE]Item,
}

status_name :: proc "contextless" (s: Status) -> string {
	switch s {
	case .Nonterminal:
		return "nonterminal"
	case .Completed:
		return "completed"
	case .Cancelled:
		return "cancelled"
	case .Failed:
		return "failed"
	}
	return ""
}

status_title :: proc "contextless" (s: Status) -> string {
	switch s {
	case .Nonterminal:
		return "Nonterminal"
	case .Completed:
		return "Completed"
	case .Cancelled:
		return "Cancelled"
	case .Failed:
		return "Failed"
	}
	return ""
}

status_parse :: proc "contextless" (text: string) -> (Status, bool) {
	switch text {
	case "nonterminal":
		return .Nonterminal, true
	case "completed":
		return .Completed, true
	case "cancelled":
		return .Cancelled, true
	case "failed":
		return .Failed, true
	}
	return .Nonterminal, false
}

// The local workflow id grammar. ASCII letters and digits, with '.', '-' and
// '_' after the first byte and never two dots in a row.
workflow_ok :: proc "contextless" (name: string) -> bool {
	if len(name) < 1 || len(name) > MAX_WORKFLOW {
		return false
	}
	for i in 0 ..< len(name) {
		c := name[i]
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {
			continue
		}
		if i == 0 || (c != '.' && c != '-' && c != '_') || (c == '.' && name[i - 1] == '.') {
			return false
		}
	}
	return true
}

request_ok :: proc "contextless" (req: Request) -> bool {
	if name, has := req.workflow.?; has && !workflow_ok(name) {
		return false
	}
	if status, has := req.status.?; has && status > max(Status) {
		return false
	}
	switch req.op {
	case .List:
		return req.limit >= 0 && req.limit <= MAX_PAGE
	case .Latest:
		_, has_status := req.status.?
		return !has_status && req.limit == 0 && req.after == 0
	}
	return false
}

// Copies the workflow id into the row. False leaves the row unchanged.
row_set_workflow :: proc "contextless" (row: ^Row, name: string) -> bool {
	if row == nil || !workflow_ok(name) {
		return false
	}
	row.workflow = {}
	for i in 0 ..< len(name) {
		row.workflow[i] = name[i]
	}
	row.workflow_len = u8(len(name))
	return true
}

@(private)
row_matches :: proc(row: ^Row, req: Request) -> bool {
	if name, has := req.workflow.?; has && string(row.workflow[:row.workflow_len]) != name {
		return false
	}
	if status, has := req.status.?; has && row.status != status {
		return false
	}
	return true
}

// Boot bytes ascending group rows deterministically and carry no time
// meaning. Within one boot the later monotonic start comes first and equal
// starts order by ascending numeric id.
@(private)
row_before :: proc "contextless" (a, b: ^Row) -> bool {
	for i in 0 ..< len(a.boot) {
		if a.boot[i] != b.boot[i] {
			return a.boot[i] < b.boot[i]
		}
	}
	if a.start_ms != b.start_ms {
		return a.start_ms > b.start_ms
	}
	return a.run_id < b.run_id
}

// The confirmation gate of one scan. The rows are borrowed storage. Once a
// candidate is refused nothing from the scan can be published.
Scan :: struct {
	rows:   []Row,
	count:  int,
	failed: bool,
}

scan_confirm :: proc "contextless" (s: ^Scan, row: Row) -> bool {
	if s.failed || s.count >= len(s.rows) {
		s.failed = true
		return false
	}
	s.rows[s.count] = row
	s.count += 1
	return true
}

scan_reject :: proc "contextless" (s: ^Scan) {
	s.failed = true
}

scan_select :: proc(s: ^Scan, req: Request) -> (page: Page, reason: Reason) {
	if s.failed || s.count < 0 || s.count > len(s.rows) {
		return {}, .Unavailable
	}
	return select(s.rows[:s.count], req)
}

// Filter, order, then cut. Any refusal returns a zero page.
select :: proc(rows: []Row, req: Request) -> (page: Page, reason: Reason) {
	if !request_ok(req) {
		return {}, .Invalid
	}
	if len(rows) > MAX_ROWS {
		return {}, .Capacity
	}
	order: [MAX_ROWS]u16
	matched := 0
	for i in 0 ..< len(rows) {
		row := &rows[i]
		if row.run_id == 0 || int(row.workflow_len) > MAX_WORKFLOW || row.status > max(Status) {
			return {}, .Unavailable
		}
		for j in 0 ..< i {
			if rows[j].run_id == row.run_id {
				return {}, .Unavailable
			}
		}
		if !row_matches(row, req) {
			continue
		}
		at := matched
		for at > 0 && row_before(row, &rows[order[at - 1]]) {
			order[at] = order[at - 1]
			at -= 1
		}
		order[at] = u16(i)
		matched += 1
	}
	start, take := 0, req.limit
	switch req.op {
	case .Latest:
		for k in 1 ..< matched {
			if rows[order[k]].boot != rows[order[0]].boot {
				return {}, .Unavailable
			}
		}
		take = 1
	case .List:
		if req.after != 0 {
			found := false
			for k in 0 ..< matched {
				if rows[order[k]].run_id == req.after {
					start, found = k + 1, true
					break
				}
			}
			if !found {
				return {}, .Unavailable
			}
		}
	}
	page.count = min(take, matched - start)
	for k in 0 ..< page.count {
		row := &rows[order[start + k]]
		page.items[k] = {
			run_id       = row.run_id,
			status       = row.status,
			workflow_len = row.workflow_len,
			workflow     = row.workflow,
		}
	}
	return page, .None
}
