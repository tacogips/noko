#+build darwin
// The narrow CLI owner of the local loop baseline
// (docs/migration/noko-loop-baseline.md). It composes the frozen read-only
// loop reader, the frozen loopviews projection, the pure decisions and the
// private store. It never claims, repairs, advances or writes a run.
package loopbaselinecli

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"
import fr "../flowrun"
import lb "../loopbaseline"
import st "../loopbaseline/store"
import lv "../loopviews"
import rh "../runhost"

// A confirmed regression exits 3 through lb.regress_exit.
EXIT_OK :: 0
EXIT_REFUSED :: 1
EXIT_USAGE :: 2
EXIT_NO_EVIDENCE :: 4

@(private)
Result :: struct {
	code:      int,
	message:   string, // fixed text for stderr, empty on success
	committed: bool,
}

@(private)
Work :: struct {
	command:            ^Command,
	reader:             ^rh.Loop_Reader,
	store:              st.Store,
	batch:              lv.Batch,
	evidence:           [lb.MAX_GRANTS]lb.Evidence,
	facts:              rh.Loop_Facts,
	session:            lv.Session,
	row, current, next: lb.Row,
	out:                strings.Builder,
}

@(private)
refuse :: proc "contextless" (message: string) -> Result {
	return {code = EXIT_REFUSED, message = message}
}

@(private)
no_evidence :: proc "contextless" (message: string) -> Result {
	return {code = EXIT_NO_EVIDENCE, message = message}
}

@(private)
reason_text :: proc "contextless" (reason: lb.Reason) -> string {
	switch reason {
	case .None: return ""
	case .Invalid_Input: return "invalid baseline evidence"
	case .No_Baseline: return "no loop baseline set"
	case .No_Gates: return "session has no recorded gate decisions"
	case .Exists: return "baseline already exists; use --force to replace it"
	case .Stale_State: return "baseline changed concurrently; read it again before retrying"
	case .Stale_Grant: return "stored baseline does not match the granted session revision"
	case .Stale_Evidence: return "stored baseline does not match the committed gate evidence"
	case .Contract_Mismatch: return "sessions do not share one review contract"
	case .Not_Confirmed: return "evidence or ownership changed before commit"
	case .Generation_Exhausted: return "baseline generation is exhausted"
	case .No_Match: return "no matching gates in baseline and candidate"
	case .Grant_Missing: return "a referenced session has no grant"
	case .Grant_Unused: return "a grant names a session this command does not use"
	case .No_Candidate: return "no candidate loop evidence recorded"
	case .Ambiguous: return "multiple candidate grants; grant exactly one candidate"
	}
	return "invalid baseline evidence"
}

@(private)
store_text :: proc "contextless" (reason: st.Reason) -> string {
	switch reason {
	case .None: return ""
	case .Busy: return "baseline store is busy"
	case .Unsafe: return "baseline store is unsafe"
	case .Foreign: return "baseline store belongs to another root or owner"
	case .Version: return "baseline store version is unsupported"
	case .Corrupt: return "baseline store is corrupt"
	case .Full: return "baseline store is full"
	case .Out_Of_Memory: return "out of memory"
	case .Storage: return "baseline storage failed"
	case .Stale: return "baseline changed concurrently; read it again before retrying"
	case .Uncertain: return "commit outcome is uncertain; reopen the baseline before retrying"
	}
	return "baseline storage failed"
}

@(private)
reader_text :: proc "contextless" (reason: rh.Loop_Reason) -> string {
	switch reason {
	case .None: return ""
	case .Unavailable: return "session or run store is unavailable"
	case .Busy: return "run store is busy"
	case .Invalid_Receipt: return "session receipt is invalid"
	case .Stale: return "session is not at the granted revision"
	case .Mismatch: return "session does not match the granted definition"
	case .Corrupt: return "session evidence is corrupt"
	case .Limit: return "session evidence exceeds a read limit"
	case .Ownership_Lost: return "session evidence changed during the read"
	case .Missing_Evidence: return "session review evidence is missing"
	}
	return "session or run store is unavailable"
}

// Map the closed receipts of the replayed journal onto the frozen projection.
@(private)
project_facts :: proc(facts: ^rh.Loop_Facts, out: ^lv.Session) -> bool {
	if facts.n < 0 || facts.n > lv.MAX_ROWS { return false }
	rows: [lv.MAX_ROWS]lv.Closed
	for row, i in facts.rows[:facts.n] {
		role: lv.Role
		switch row.role {
		case .Verify: role = .Verify
		case .Review: role = .Review
		case .Repair: role = .Repair
		case .Accept: role = .Accept
		}
		disposition: lv.Disposition
		switch row.disposition {
		case .Absent: return false
		case .Success: disposition = .Success
		case .Failure: disposition = .Failure
		case .Unlaunched: disposition = .Unlaunched
		case .Uncertain: disposition = .Uncertain
		}
		verdict: lv.Verdict
		switch row.verdict {
		case .Invalid: verdict = .None
		case .Passed: verdict = .Passed
		case .Rejected: verdict = .Rejected
		case .Repaired: verdict = .Repaired
		case .Accepted: verdict = .Accepted
		}
		rows[i] = {role, row.step, row.serial, disposition, verdict}
	}
	status: lv.Status
	switch facts.cause {
	case .None: status = .Incomplete
	case .Succeeded: status = .Succeeded
	case .Failed: status = .Failed
	case .Step_Limit: status = .Step_Limit
	case .Timeout: status = .Timeout
	case .Cancelled: status = .Cancelled
	case .Stalled: status = .Stalled
	case .Ambiguous: status = .Ambiguous
	case .Exhausted: status = .Exhausted
	case .Internal: status = .Internal
	case .Out_Of_Memory: status = .Out_Of_Memory
	}
	contract := lv.Contract{facts.definition, facts.steps, facts.verifier, facts.max_visits, facts.max_equal}
	return lv.project(out, facts.run_id, facts.revision, contract, status, facts.accepted, rows[:facts.n])
}

// Load one granted run once, at its granted revision and pinned definition.
@(private)
demand :: proc(w: ^Work, id: u64) -> (^lb.Evidence, Result) {
	slot, load, ok := lv.batch_demand(&w.batch, id)
	if !ok { return nil, refuse("a referenced session has no grant") }
	if load {
		c := w.command
		if reason := rh.loop_reader_load(w.reader, id, c.revisions[slot], c.definition, &w.facts, c.verb == .Findings); reason != .None {
			lv.batch_poison(&w.batch)
			return nil, refuse(reader_text(reason))
		}
		if !project_facts(&w.facts, &w.session) || !lb.evidence_from(&w.evidence[slot], &w.session) {
			lv.batch_poison(&w.batch)
			return nil, refuse("session evidence cannot be projected")
		}
		if !lv.batch_confirm(&w.batch, slot, w.facts.revision) { return nil, refuse("session is not at the granted revision") }
	}
	return &w.evidence[slot], {}
}

// The final recheck of every demanded run. Call once before commit or output.
@(private)
fence :: proc(w: ^Work) -> bool {
	held := rh.loop_reader_confirm(w.reader) == .None
	if w.batch.opened {
		if !lv.batch_fence(&w.batch, held) || !lv.batch_settle(&w.batch, true) { return false }
	}
	return held && lv.batch_publish(&w.batch)
}

@(private)
settled :: proc(w: ^Work, result: Result) -> Result {
	if !fence(w) { return refuse("evidence or ownership changed before publication") }
	return result
}

@(private)
commit_change :: proc(w: ^Work, op: lb.Op, live, proposed: ^lb.Evidence) -> Result {
	c := w.command
	if w.store.db == nil {
		if reason := st.create(&w.store); reason != .None { return refuse(store_text(reason)) }
	}
	if reason := st.begin(&w.store); reason != .None { return refuse(store_text(reason)) }
	defer _ = st.rollback(&w.store)
	if reason := st.read(&w.store, &w.current); reason != .None { return refuse(store_text(reason)) }
	if w.current != w.row { return refuse(reason_text(.Stale_State)) }
	changed, decision := lb.plan_write(op, c.force, w.row.generation, &w.current, live, proposed, &c.note, &w.next)
	if decision != .None || !changed { return refuse(reason_text(decision if decision != .None else .Stale_State)) }
	staged, reason := st.stage(&w.store, w.current.generation, &w.next)
	if reason != .None { return refuse(store_text(reason)) }
	confirmed := fence(w) && st.bound(&w.store)
	if gate := lb.commit_gate(staged, confirmed); gate != .None { return refuse(reason_text(gate)) }
	if failed := st.commit(&w.store); failed != .None { return refuse(store_text(failed)) }
	return {committed = true}
}

@(private)
write_json_string :: proc(out: ^strings.Builder, text: string) {
	digits := "0123456789abcdef"
	strings.write_byte(out, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"': strings.write_string(out, "\\\"")
		case '\\': strings.write_string(out, "\\\\")
		case '\b': strings.write_string(out, "\\b")
		case '\t': strings.write_string(out, "\\t")
		case '\n': strings.write_string(out, "\\n")
		case '\f': strings.write_string(out, "\\f")
		case '\r': strings.write_string(out, "\\r")
		case:
			if c < 0x20 {
				strings.write_string(out, "\\u00")
				strings.write_byte(out, digits[c >> 4])
				strings.write_byte(out, digits[c & 15])
			} else {
				strings.write_byte(out, c)
			}
		}
	}
	strings.write_byte(out, '"')
}

@(private)
run_findings :: proc(w: ^Work) -> Result {
	c := w.command
	if reason := lb.demand_exact(c.ids[:c.n], 0, c.session); reason != .None { return refuse(reason_text(reason)) }
	evidence, failure := demand(w, c.session)
	if evidence == nil { return failure }
	// Unavailable evidence has no result. Only a confirmed projection is empty.
	stored, loaded := rh.loop_reader_findings(w.reader, c.session)
	if !loaded || len(stored) > lb.MAX_GATES { return refuse("session review evidence is missing") }
	groups: [lb.MAX_GATES]lb.Finding_Group
	total := 0
	for group, i in stored {
		groups[i] = {group.ticket.step, group.ticket.serial, group.rows}
		total += len(group.rows)
	}
	refs, alloc_error := make([]lb.Finding_Ref, total)
	if alloc_error != nil { return refuse("out of memory") }
	defer delete(refs)
	n, selection := lb.select_findings(evidence, groups[:len(stored)], c.filter, refs)
	if selection != .None { return refuse("finding evidence does not match the committed gates") }
	if unwritten := write_findings(&w.out, groups[:len(stored)], refs[:n]); unwritten.message != "" { return unwritten }
	// The report is only staged. It becomes output if the final fence holds.
	if lb.publish_findings(selection, fence(w)) != .None { return refuse("evidence or ownership changed before publication") }
	return {}
}

// Room for the fixed keys and punctuation of one finding.
@(private)
FINDING_FRAME_BYTES :: 80

// The historical blocking finding vocabulary in fixed key order. Lines and
// evidence references were never recorded and are omitted.
@(private)
write_findings :: proc(out: ^strings.Builder, groups: []lb.Finding_Group, refs: []lb.Finding_Ref) -> Result {
	size := FINDING_FRAME_BYTES
	for ref in refs {
		row := groups[ref.group].rows[ref.row]
		if !utf8.valid_string(row.rule) || !utf8.valid_string(row.location) || !utf8.valid_string(row.defect) {
			return refuse("finding text cannot be represented in JSON")
		}
		// One byte escapes to at most six.
		size += FINDING_FRAME_BYTES + 6 * (len(row.rule) + len(row.location) + len(row.defect))
	}
	if reserve(&out.buf, size) != nil { return refuse("out of memory") }
	strings.write_string(out, "{\"findings\":[")
	for ref, i in refs {
		row := groups[ref.group].rows[ref.row]
		if i > 0 { strings.write_byte(out, ',') }
		strings.write_string(out, "{\"id\":")
		write_json_string(out, row.rule)
		strings.write_string(out, ",\"severity\":")
		write_json_string(out, severity_name(row.severity))
		strings.write_string(out, ",\"filePath\":")
		write_json_string(out, row.location)
		strings.write_string(out, ",\"message\":")
		write_json_string(out, row.defect)
		strings.write_byte(out, '}')
	}
	strings.write_string(out, "]}\n")
	return {}
}

@(private)
run_regress :: proc(w: ^Work, stored: u64) -> Result {
	c := w.command
	candidate_id, selection := lb.select_candidate(c.ids[:c.n], stored)
	live, candidate: ^lb.Evidence
	failure: Result
	// Load only what an admissible selection demands.
	if stored != 0 && (selection == .None || selection == .No_Candidate) {
		live, failure = demand(w, stored)
		if live == nil { return failure }
		if selection == .None {
			// A stale baseline refuses before the candidate is read.
			if reason := lb.evidence_current(&w.row.evidence, live); reason != .None { return refuse(reason_text(reason)) }
			candidate, failure = demand(w, candidate_id)
			if candidate == nil { return failure }
		}
	}
	comparison: lb.Comparison
	reason := lb.regress(&w.row, c.ids[:c.n], live, candidate, &comparison)
	code := lb.regress_exit(reason, comparison.regressed)
	if reason == .No_Baseline { return settled(w, no_evidence("no loop baseline recorded")) }
	if reason == .No_Candidate { return settled(w, no_evidence(reason_text(reason))) }
	if reason != .None { return refuse(reason_text(reason)) }
	strings.write_string(&w.out, "{\"baseline\":\"")
	strings.write_u64(&w.out, stored)
	strings.write_string(&w.out, "\",\"compared\":")
	strings.write_int(&w.out, comparison.compared)
	strings.write_string(&w.out, ",\"regressed\":")
	strings.write_string(&w.out, "true" if comparison.regressed else "false")
	strings.write_string(&w.out, ",\"session\":\"")
	strings.write_u64(&w.out, candidate_id)
	strings.write_string(&w.out, "\"}\n")
	return settled(w, {code = code})
}

@(private)
run_stored :: proc(w: ^Work) -> Result {
	c := w.command
	writable := c.verb == .Set || c.verb == .Clear
	if reason := st.open(&w.store, c.root, c.definition, writable); reason != .None { return refuse(store_text(reason)) }
	if reason := st.read(&w.store, &w.row); reason != .None { return refuse(store_text(reason)) }
	stored := w.row.evidence.id if w.row.present else 0
	if c.verb == .Regress { return run_regress(w, stored) }
	requested := c.session if c.verb == .Set else 0
	if reason := lb.demand_exact(c.ids[:c.n], stored, requested); reason != .None { return refuse(reason_text(reason)) }
	live, proposed: ^lb.Evidence
	failure: Result
	if stored != 0 {
		live, failure = demand(w, stored)
		if live == nil { return failure }
	}
	if c.verb == .Show {
		if !w.row.present { return settled(w, refuse(reason_text(.No_Baseline))) }
		if reason := lb.evidence_current(&w.row.evidence, live); reason != .None { return refuse(reason_text(reason)) }
		strings.write_string(&w.out, "{\"note\":")
		if w.row.note.present {
			write_json_string(&w.out, lb.note_text(&w.row.note))
		} else {
			strings.write_string(&w.out, "null")
		}
		strings.write_string(&w.out, ",\"session\":\"")
		strings.write_u64(&w.out, stored)
		strings.write_string(&w.out, "\"}\n")
		return settled(w, {})
	}
	if c.verb == .Set {
		proposed, failure = demand(w, requested)
		if proposed == nil { return failure }
	}
	op := lb.Op.Set if c.verb == .Set else lb.Op.Clear
	changed, decision := lb.plan_write(op, c.force, w.row.generation, &w.row, live, proposed, &c.note, &w.next)
	if decision != .None { return refuse(reason_text(decision)) }
	if !changed { return settled(w, {}) }
	return commit_change(w, op, live, proposed)
}

@(private)
write_all :: proc(fd: posix.FD, text: string) -> bool {
	data := transmute([]u8)text
	for len(data) > 0 {
		n := posix.write(fd, raw_data(data), uint(len(data)))
		if n < 0 && posix.errno() == .EINTR { continue }
		if n <= 0 { return false }
		data = data[int(n):]
	}
	return true
}

@(private)
report :: proc(message: string) {
	_ = write_all(2, "noko loop: error: ")
	_ = write_all(2, message)
	_ = write_all(2, "\n")
}

// Run one parsed command and release every handle before anything is printed.
@(private)
execute :: proc(c: ^Command) -> int {
	w, alloc_error := new(Work)
	if alloc_error != nil {
		report("out of memory")
		return EXIT_REFUSED
	}
	defer free(w)
	w.command = c
	w.store.root_fd = -1
	builder, builder_error := strings.builder_make_len_cap(0, 6 * lb.MAX_NOTE + 128)
	if builder_error != nil {
		report("out of memory")
		return EXIT_REFUSED
	}
	w.out = builder
	// The staged report can hold finding text.
	defer {
		mem.zero_explicit(raw_data(w.out.buf), cap(w.out.buf))
		strings.builder_destroy(&w.out)
	}

	reader, open_reason := rh.loop_reader_open(c.root, context.allocator)
	if open_reason != .None {
		report(reader_text(open_reason))
		return EXIT_REFUSED
	}
	w.reader = reader
	result: Result
	if c.n > 0 && (!lv.batch_init(&w.batch, c.ids[:c.n], c.revisions[:c.n]) || !lv.batch_open(&w.batch)) {
		result = refuse("invalid grants")
	} else if c.verb == .Findings {
		result = run_findings(w)
	} else {
		result = run_stored(w)
	}
	closed := st.close(&w.store)
	closed = rh.loop_reader_close(w.reader) && closed
	if !closed {
		report("change committed but cleanup failed; reopen before retrying" if result.committed else "cleanup failed")
		return EXIT_REFUSED
	}
	// Refusals print no partial report. A regression is a complete report.
	if result.message != "" {
		report(result.message)
		return result.code
	}
	if !write_all(1, strings.to_string(w.out)) {
		report("writing the result failed")
		return EXIT_REFUSED
	}
	return result.code
}

// args starts at the word after `loop`.
process_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	c, alloc_error := new(Command)
	if alloc_error != nil {
		report("out of memory")
		return EXIT_REFUSED
	}
	defer {
		mem.zero_explicit(c, size_of(Command))
		free(c)
	}
	switch parse(args, c) {
	case .Ok:
	case .Usage:
		report("usage error")
		_ = write_all(2, HELP)
		return EXIT_USAGE
	case .Missing_Session_Option:
		report("missing --session")
		return EXIT_REFUSED
	case .Missing_Session_Id:
		report("missing session id")
		return EXIT_REFUSED
	case .Grant_Conflict:
		report("conflicting grants for one session")
		return EXIT_REFUSED
	case .Grant_Limit:
		report("too many grants")
		return EXIT_REFUSED
	}
	if c.verb == .Help { return EXIT_OK if write_all(1, HELP) else EXIT_REFUSED }
	return execute(c)
}
