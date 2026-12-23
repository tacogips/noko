// Package webreads holds the pure decisions of the loopback console reads: path
// recognition, the refusal order, the join of a launch grant with one instance
// observation and the bounded JSON projection. It has no transport, filesystem,
// database, CLI or provider imports. Every procedure borrows its arguments for
// one call. See docs/migration/noko-web-console-reads.md.
package webreads

import "../envlive"

RESPONSE_MAX :: 16384
HEADER_RESERVE :: 512
BODY_MAX :: RESPONSE_MAX - HEADER_RESERVE
SOURCE_MAX :: 16
RUN_MAX :: 16
ID_BYTES :: 128

// Widest encoded rows, separator included.
SOURCE_ROW_MAX :: 288
EXECUTION_ROW_MAX :: 128
NAME_ROW_MAX :: 128

Id :: struct {
	n: u8,
	b: [ID_BYTES]u8,
}

// The public identifier syntax of the instance store. A bearer-shaped string
// is refused.
id_ok :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > ID_BYTES || s == "." || s == ".." {return false}
	hex := true
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case 'g' ..= 'z', 'G' ..= 'Z', '.', '_', '-': hex = false
		case: return false
		}
	}
	return !(len(s) == 64 && hex)
}

id_make :: proc "contextless" (s: string) -> (id: Id, ok: bool) {
	if !id_ok(s) {return {}, false}
	for i in 0 ..< len(s) {id.b[i] = s[i]}
	id.n = u8(len(s))
	return id, true
}

id_string :: proc "contextless" (id: ^Id) -> string {
	return string(id.b[:min(int(id.n), ID_BYTES)])
}

// Proven in proofs/Bound.lean: true exactly when used + count * width <= cap,
// and then neither the product nor the sum overflows.
fits :: proc "contextless" (used, count, width, cap: u64) -> bool {
	return used <= cap && (width == 0 || count <= (cap - used) / width)
}

Route :: enum u8 {
	None,
	Sources,
	Definition,
	Executions,
	Execution_Detail,
	Global_Detail,
	Environment,
}

// Other keeps the existing reply of the host.
Syntax :: enum u8 {
	Other,
	Read,
	Invalid,
}

// Owned copies, so a connection can keep them after the request head is gone.
Operands :: struct {
	route:   Route,
	first:   Id, // source or instance
	session: Id,
}

@(private)
hex_digit :: proc "contextless" (c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

// Recognize one of the six reads in an already admitted request. The decoded
// path selects the shape; only the raw canonical spelling is then accepted.
recognize :: proc(method, target: string, scratch: []u8) -> (op: Operands, syntax: Syntax) {
	if method != "GET" || len(target) == 0 || target[0] != '/' {return {}, .Other}
	end := len(target)
	aliased := false
	for i in 0 ..< len(target) {
		if target[i] == '?' {
			end, aliased = i, true
			break
		}
	}
	if end > len(scratch) {return {}, .Other}
	parts: [6]string
	count, n, start := 0, 0, 0
	i := 1
	for i <= end {
		if i == end || target[i] == '/' {
			if count == len(parts) {return {}, .Other}
			parts[count] = string(scratch[start:n])
			count += 1
			start = n
			i += 1
			continue
		}
		c := target[i]
		if c == '%' && i + 2 < end {
			high, high_ok := hex_digit(target[i + 1])
			low, low_ok := hex_digit(target[i + 2])
			if high_ok && low_ok {
				c = high * 16 + low
				i += 2
				aliased = true
			}
		}
		scratch[n] = c
		n += 1
		i += 1
	}
	if count < 4 || parts[0] != "api" || parts[1] != "v1" {return {}, .Other}

	route := Route.None
	first, session: string
	need_first, need_session := false, false
	switch parts[2] {
	case "workflows":
		if parts[3] != "sources" {break}
		if count == 4 {
			route = .Sources
		} else if count == 6 && parts[5] == "definition" {
			route, first, need_first = .Definition, parts[4], true
		}
	case "instances":
		first, need_first = parts[3], true
		if count == 5 && parts[4] == "executions" {
			route = .Executions
		} else if count == 5 && parts[4] == "environment" {
			route = .Environment
		} else if count == 6 && parts[4] == "executions" {
			route, session, need_session = .Execution_Detail, parts[5], true
		}
	case "executions":
		if count == 4 {
			route, session, need_session = .Global_Detail, parts[3], true
		}
	}
	if route == .None {return {}, .Other}
	if aliased {return {}, .Invalid}
	ok: bool
	op.route = route
	if need_first {
		if op.first, ok = id_make(first); !ok {return {}, .Invalid}
	}
	if need_session {
		if op.session, ok = id_make(session); !ok {return {}, .Invalid}
	}
	return op, .Read
}

Gate :: enum u8 {
	Pass, // not a console read
	Invalid,
	Conflict,
	Proceed,
}

// The refusal order after admission and after the whole body arrived.
gate :: proc "contextless" (syntax: Syntax, profile_matches: bool, body_bytes: u64) -> Gate {
	if syntax == .Other {return .Pass}
	if syntax == .Invalid || body_bytes > 0 {return .Invalid}
	if !profile_matches {return .Conflict}
	return .Proceed
}

Source :: struct {
	workflow:            Id, // also the sourceId
	nodes, steps, edges: u32,
	revision, instance:  [32]u8,
}

// The instance row an assignment was validated against.
Row_Pin :: struct {
	revision:                     u64,
	workflow:                     Id,
	plan_revision, plan_instance: [32]u8,
}

Status :: enum u8 {
	Pending,
	Succeeded,
	Failed,
}

// One validated assignment of a journal to an instance, frozen at launch.
Run :: struct {
	number:           u64,
	identity:         Id,
	session_revision: u64,
	status:           Status,
	pin:              Row_Pin,
}

// What one read of one journal established.
Receipt :: struct {
	run:                u64,
	definition, policy: [32]u8,
	revision:           u64,
	digest:             [32]u8,
	status:             Status,
}

receipts_agree :: proc "contextless" (before, after: Receipt) -> bool {
	return before == after
}

// The launch grant. Sources are sorted by name and runs by number.
Grant :: struct {
	instances:    bool, // an instance store is granted
	source_count: int,
	sources:      [SOURCE_MAX]Source,
	run_count:    int,
	runs:         [RUN_MAX]Run,
}

// Refuses a full grant and a second source of the same workflow.
grant_add_source :: proc(g: ^Grant, source: Source) -> bool {
	added := source
	name := id_string(&added.workflow)
	if g.source_count >= SOURCE_MAX || !id_ok(name) {return false}
	at := 0
	for at < g.source_count {
		other := id_string(&g.sources[at].workflow)
		if other == name {return false}
		if other > name {break}
		at += 1
	}
	for i := g.source_count; i > at; i -= 1 {g.sources[i] = g.sources[i - 1]}
	g.sources[at] = added
	g.source_count += 1
	return true
}

// Refuses a full grant, a zero number and a second assignment of one number.
grant_add_run :: proc(g: ^Grant, run: Run) -> bool {
	if g.run_count >= RUN_MAX || run.number == 0 {return false}
	at := 0
	for at < g.run_count {
		if g.runs[at].number == run.number {return false}
		if g.runs[at].number > run.number {break}
		at += 1
	}
	for i := g.run_count; i > at; i -= 1 {g.runs[i] = g.runs[i - 1]}
	g.runs[at] = run
	g.run_count += 1
	return true
}

Lookup :: enum u8 {
	Not_Read,
	Found,
	Missing,
	Failed,
}

// One read of one instance row.
Observed :: struct {
	state: Lookup,
	row:   Row_Pin,
	names: envlive.Names, // only for the environment read
}

Code :: enum u8 {
	Ok,
	Invalid_Request,
	Conflict,
	Source_Missing,
	Instance_Missing,
	Session_Missing,
	Unavailable,
}

code_status :: proc "contextless" (code: Code) -> int {
	switch code {
	case .Ok: return 200
	case .Invalid_Request: return 400
	case .Conflict: return 409
	case .Source_Missing, .Instance_Missing, .Session_Missing: return 404
	case .Unavailable: return 503
	}
	return 500
}

// The selected records as positions in the grant.
Answer :: struct {
	code:      Code,
	source:    int, // Definition
	run_count: int,
	runs:      [RUN_MAX]int,
	revision:  u64, // Environment: instance revision
	names:     envlive.Names,
}

@(private)
decimal :: proc "contextless" (buf: ^[20]u8, value: u64) -> string {
	v := value
	i := len(buf)
	for {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
		if v == 0 {break}
	}
	return string(buf[i:])
}

@(private)
find_run :: proc(g: ^Grant, session: string) -> (int, bool) {
	for i in 0 ..< g.run_count {
		digits: [20]u8
		if decimal(&digits, g.runs[i].number) == session {return i, true}
	}
	return 0, false
}

@(private)
pinned :: proc(run: ^Run, row: Row_Pin) -> bool {
	current := row
	return run.pin.revision == current.revision &&
	       id_string(&run.pin.workflow) == id_string(&current.workflow) &&
	       run.pin.plan_revision == current.plan_revision &&
	       run.pin.plan_instance == current.plan_instance
}

// The instance that must be read before answering, when any. A denial or a
// fixed answer needs no read.
need :: proc(g: ^Grant, op: ^Operands) -> (identity: Id, read: bool) {
	switch op.route {
	case .None, .Sources, .Definition:
	case .Executions, .Execution_Detail, .Environment:
		if g.instances {return op.first, true}
	case .Global_Detail:
		if i, found := find_run(g, id_string(&op.session)); found && g.instances {
			return g.runs[i].identity, true
		}
	}
	return {}, false
}

// Join the grant with the observation requested by need.
answer :: proc(g: ^Grant, op: ^Operands, seen: ^Observed) -> (a: Answer) {
	switch op.route {
	case .None:
		a.code = .Unavailable
	case .Sources:
	case .Definition:
		a.code = .Source_Missing
		for i in 0 ..< g.source_count {
			if id_string(&g.sources[i].workflow) == id_string(&op.first) {
				a.code, a.source = .Ok, i
			}
		}
	case .Environment:
		if !g.instances {
			a.code = .Conflict
			return
		}
		switch seen.state {
		case .Not_Read, .Failed: a.code = .Unavailable
		case .Missing: a.code = .Conflict
		case .Found:
			if !envlive.names_ok(seen.names) {
				a.code = .Unavailable
				return
			}
			a.revision, a.names = seen.row.revision, seen.names
		}
	case .Executions, .Execution_Detail:
		if !g.instances {
			a.code = .Instance_Missing
			return
		}
		switch seen.state {
		case .Not_Read, .Failed: a.code = .Unavailable
		case .Missing: a.code = .Instance_Missing
		case .Found:
			detail := op.route == .Execution_Detail
			for i in 0 ..< g.run_count {
				run := &g.runs[i]
				if id_string(&run.identity) != id_string(&op.first) {continue}
				if detail {
					digits: [20]u8
					if decimal(&digits, run.number) != id_string(&op.session) {continue}
				}
				if !pinned(run, seen.row) {return {code = .Conflict}}
				a.runs[a.run_count] = i
				a.run_count += 1
			}
			if detail && a.run_count == 0 {a.code = .Session_Missing}
		}
	case .Global_Detail:
		i, found := find_run(g, id_string(&op.session))
		if !found || !g.instances {
			a.code = .Session_Missing
			return
		}
		switch seen.state {
		case .Not_Read, .Failed: a.code = .Unavailable
		case .Missing: a.code = .Session_Missing
		case .Found:
			if !pinned(&g.runs[i], seen.row) {
				a.code = .Conflict
				return
			}
			a.runs[0], a.run_count = i, 1
		}
	}
	return
}
