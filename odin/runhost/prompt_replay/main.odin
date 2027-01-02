package main

// Production replay of odin/runhost/prompt_receipt.qnt through the public typed
// host operations over real paired storage. Each trace uses a fresh private
// root below .raven of the working directory. No worker or process starts.

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import fr "../../flowrun"
import host ".."
import rp "../../runprogress"
import rs "../../runstate"
import st "../../runstore"

PLAN :: `{"format":"noko-local-v1","id":"repair","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

Action :: struct {op: string, attempt, kind, tight: u64}
Snapshot :: struct {
	kind, tight, rev, slot, phase, attempt, parent, successor, terminal, launches, charged, limit, engine,
	started, fenced, sent, blocked, moved, stored, sealed, keyed: u64,
}
Expected :: struct {cur: Snapshot, status: string}

State :: struct {
	root: [1100]u8,
	root_len: int,
	now: u64,
	h: ^host.Prompt_Host,
	agent: rs.Key,
	image, selected: st.Digest,
	saved: host.Prompt_Repair,
	cur: Snapshot,
	status: string,
}
count, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "attempt", "kind", "tight"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.attempt = number(r, "attempt") or_return
	v.kind = number(r, "kind") or_return
	v.tight = number(r, "tight") or_return
	if v.attempt > 8 || v.kind > 1 || v.tight > 1 {return {}, bad("input outside model")}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"kind", "tight", "rev", "slot", "phase", "attempt", "parent", "successor",
		"terminal", "launches", "charged", "limit", "engine", "started", "fenced", "sent", "blocked",
		"moved", "stored", "sealed", "keyed"}) or_return
	s := &e.cur
	s.kind = number(r, "kind") or_return
	s.tight = number(r, "tight") or_return
	s.rev = number(r, "rev") or_return
	s.slot = number(r, "slot") or_return
	s.phase = number(r, "phase") or_return
	s.attempt = number(r, "attempt") or_return
	s.parent = number(r, "parent") or_return
	s.successor = number(r, "successor") or_return
	s.terminal = number(r, "terminal") or_return
	s.launches = number(r, "launches") or_return
	s.charged = number(r, "charged") or_return
	s.limit = number(r, "limit") or_return
	s.engine = number(r, "engine") or_return
	s.started = number(r, "started") or_return
	s.fenced = number(r, "fenced") or_return
	s.sent = number(r, "sent") or_return
	s.blocked = number(r, "blocked") or_return
	s.moved = number(r, "moved") or_return
	s.stored = number(r, "stored") or_return
	s.sealed = number(r, "sealed") or_return
	s.keyed = number(r, "keyed") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

grant_of :: proc() -> fr.Grant {
	return {executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home", model = "m"}
}

root_of :: proc(s: ^State) -> string {return string(s.root[:s.root_len])}

tick :: proc(s: ^State) -> u64 {
	s.now += 10
	return s.now
}

release :: proc(s: ^State) {
	if s.h != nil {host.prompt_host_close(s.h)}
	s.h = nil
}

JOURNAL_MAX :: 144 + 64 * 3136 + 80

sha :: proc(parts: ..[]u8) -> (out: st.Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for part in parts {sha2.update(&ctx, part)}
	sha2.final(&ctx, out[:])
	return
}

// The path of one file of the run, terminated for posix.
file_of :: proc(s: ^State, buf: []u8, tail: string) -> cstring {
	n := copy(buf, root_of(s))
	n += copy(buf[n:], tail)
	buf[n] = 0
	return cstring(raw_data(buf))
}

journal_path :: proc(s: ^State, buf: []u8) -> cstring {
	return file_of(s, buf, "/0000000000000007/journal")
}

// Read a whole file of at most len(dst) bytes.
slurp :: proc(path: cstring, dst: []u8) -> (n: int, ok: bool) {
	fd := posix.open(path, {})
	if fd < 0 {return 0, false}
	defer posix.close(fd)
	size := posix.lseek(fd, 0, .END)
	if size <= 0 || int(size) > len(dst) {return 0, false}
	if posix.pread(fd, raw_data(dst), uint(size), 0) != int(size) {return 0, false}
	return int(size), true
}

// The seal at the end of the selected journal names the viewed history.
journal_sealed :: proc(s: ^State, v: host.Prompt_View) -> bool {
	buf: [1200]u8
	data := make([]u8, JOURNAL_MAX)
	defer delete(data)
	n := slurp(journal_path(s, buf[:]), data) or_return
	if n < 144 + 80 {return false}
	seal := data[n - 80:n]
	revision: u64
	for i in 0 ..< 8 {revision |= u64(seal[8 + i]) << uint(8 * i)}
	digest := v.digest
	return revision == v.revision && string(seal[16:48]) == string(digest[:])
}

// The image the view names exists with exactly the viewed size and digest.
image_stored :: proc(s: ^State, v: host.Prompt_View) -> bool {
	PREFIX :: "/h-0000000000000007/i-"
	hex := "0123456789abcdef"
	digest := v.image
	tail: [128]u8
	n := copy(tail[:], PREFIX)
	for b in digest {
		tail[n], tail[n + 1] = hex[b >> 4], hex[b & 15]
		n += 2
	}
	buf: [1200]u8
	data := make([]u8, int(v.image_size) + 1)
	defer delete(data)
	got := slurp(file_of(s, buf[:], string(tail[:n])), data) or_return
	return got == int(v.image_size) && sha(data[:got]) == v.image
}

// Parent and successor are the reserved key, the successor one attempt later.
keys_match :: proc(s: ^State, v: host.Prompt_View) -> bool {
	parent, successor: rs.Key
	if u64(v.phase) >= 1 {parent = s.agent}
	if u64(v.phase) == 2 {
		successor = s.agent
		successor.attempt += 1
	}
	return v.parent == parent && v.successor == successor
}

// Rights and revisions come from the production view. slot, started and sent
// follow only committed outcomes.
observe :: proc(s: ^State) {
	if s.h == nil {
		s.cur = {}
		return
	}
	v := host.prompt_host_view(s.h)
	if v.image != s.image {
		s.image = v.image
		s.cur.engine += 1
	}
	s.cur.moved = u64(v.digest != s.selected ? 1 : 0)
	s.selected = v.digest
	s.cur.sealed = u64(journal_sealed(s, v) ? 1 : 0)
	s.cur.stored = u64(image_stored(s, v) ? 1 : 0)
	s.cur.keyed = u64(keys_match(s, v) ? 1 : 0)
	s.cur.rev = v.revision
	s.cur.phase = u64(v.phase)
	s.cur.parent = v.parent.attempt
	s.cur.successor = v.successor.attempt
	s.cur.terminal = u64(v.terminal)
	s.cur.launches = u64(v.launches)
	s.cur.charged = v.charged
	s.cur.limit = u64(v.effective_limit)
	s.cur.blocked = u64(v.blocked ? 1 : 0)
}

advance :: proc(s: ^State, command: rs.Command, facts: st.Prompt_Observed = {}) -> host.Prompt_Result {
	return host.prompt_host_step(s.h, command, tick(s), command.event.op == .Stop, facts)
}

status_of :: proc(out: host.Prompt_Result) -> string {
	if out.reason == .Invalid {return "Blocked"}
	if out.reason == .Stale {return "Stale"}
	if out.reason != .None {return fmt.tprint(out.reason)}
	// The specific repair denial is compared, not only its class.
	if out.deny == .Repair {return fmt.tprint(out.repair)}
	if out.deny != .None {return fmt.tprint(out.deny)}
	return fmt.tprint(out.status)
}

// .raven may be a link into build storage and the store walks a root without
// following links, so the root is made below the resolved directory.
make_root :: proc(s: ^State) -> bool {
	parent: [1024]u8
	if posix.realpath(".raven", raw_data(parent[:])) == nil {return false}
	TAIL :: "/prr-XXXXXX"
	n := copy(s.root[:], string(cstring(&parent[0])))
	copy(s.root[n:], TAIL)
	s.root[n + len(TAIL)] = 0
	if posix.mkdtemp(&s.root[0]) == nil {return false}
	s.root_len = n + len(TAIL)
	return true
}

// Create the run and reserve the sole agent ticket behind the literal seed.
setup :: proc(s: ^State, tight: bool) -> bool {
	make_root(s) or_return
	s.now = 1000
	cfg := host.Prompt_Config{
		stall_s = 5, max_replacements = 1, max_steps = tight ? 2 : 4, step_ceiling = tight ? 3 : 6,
		deadline_ms = 600000, prompt_limit = 200,
	}
	source := string(PLAN)
	h, reason := host.prompt_host_create(root_of(s), transmute([]u8)source, 7, {0 = 1}, s.now, grant_of(), cfg, context.allocator)
	if reason != .None {return false}
	s.h = h
	key: rs.Key
	for op in ([4]rs.Operation{.Reserve, .Dispatch, .Complete, .Reserve}) {
		c := rs.Command{event = {op = op, key = key}}
		if op == .Reserve {c.event.key = {}}
		if op == .Complete {c.event.outcome = .Success}
		out := advance(s, c)
		if out.reason != .None || out.status != .Prepared || out.deny != .None {return false}
		if op == .Reserve {key = out.record.issued[0]}
	}
	s.agent = key
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.attempt != 0 || (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	release(s)
	s.cur = {kind = a.kind, tight = a.tight, slot = 1, attempt = 2}
	s.image, s.selected, s.saved = {}, {}, {}
	// A setup failure is reported as a state difference, not as a driver error.
	s.status = setup(s, a.tight == 1) ? "Created" : "SetupFailed"
	// Creation is not a change of an earlier selection.
	if s.h != nil {s.selected = host.prompt_host_view(s.h).digest}
	observe(s)
	return true
}

measured :: proc(rejection: rp.Rejection, text: string) -> (st.Prompt_Observed, bool) {
	dst: [1024]u8
	f, _, ok := host.prompt_measure(rejection, text, dst[:])
	return f, ok
}

rejection_of :: proc(s: ^State) -> rp.Rejection {
	return s.cur.kind == 1 ? .Local_Overflow : .Provider_Refusal
}

open_again :: proc(s: ^State) -> st.Reason {
	grant := grant_of()
	h, reason := host.prompt_host_open(root_of(s), 7, context.allocator, &grant)
	if reason == .None {s.h = h}
	return reason
}

// Flip one byte of the first selected frame, require refusal and restore it.
damage :: proc(s: ^State) -> string {
	release(s)
	buf: [1200]u8
	n := copy(buf[:], root_of(s))
	n += copy(buf[n:], "/0000000000000007/journal")
	fd := posix.open(cstring(&buf[0]), {.RDWR})
	if fd < 0 {return "DriverIO"}
	defer posix.close(fd)
	b: [1]u8
	if posix.pread(fd, &b[0], 1, 184) != 1 {return "DriverIO"}
	b[0] ~= 1
	if posix.pwrite(fd, &b[0], 1, 184) != 1 {return "DriverIO"}
	refused := open_again(s)
	release(s)
	b[0] ~= 1
	if posix.pwrite(fd, &b[0], 1, 184) != 1 {return "DriverIO"}
	if refused == .None {return "Accepted"}
	return open_again(s) == .None ? "Refused" : "Lost"
}

// Rewrite the receipt link of the last frame and rehash that frame and the seal
// so only the reader link check can refuse it. Then restore the genuine bytes.
forge :: proc(s: ^State) -> string {
	FRAME :: 3136
	DIGEST :: 3104
	LINK :: 14 + 1042 + 122 // receipt_previous inside one frame
	release(s)
	buf: [1200]u8
	path := journal_path(s, buf[:])
	data := make([]u8, JOURNAL_MAX)
	defer delete(data)
	n, read := slurp(path, data)
	if !read || n < 144 + FRAME + 80 {return "DriverIO"}
	good := make([]u8, n)
	defer delete(good)
	copy(good, data[:n])
	last := n - 80 - FRAME
	previous := last == 144 ? data[112:144] : data[last - 32:last]
	data[last + LINK] ~= 1
	digest := sha(previous, data[last:last + DIGEST])
	copy(data[last + DIGEST:last + FRAME], digest[:])
	seal := data[n - 80:n]
	copy(seal[16:48], digest[:])
	sealed := sha(seal[:48])
	copy(seal[48:80], sealed[:])
	fd := posix.open(path, {.WRONLY})
	if fd < 0 {return "DriverIO"}
	defer posix.close(fd)
	if posix.pwrite(fd, raw_data(data), uint(n), 0) != n {return "DriverIO"}
	refused := open_again(s)
	release(s)
	if posix.pwrite(fd, raw_data(good), uint(n), 0) != n {return "DriverIO"}
	if refused == .None {return "Accepted"}
	return open_again(s) == .None ? "Refused" : "Lost"
}

repair :: proc(s: ^State, op: string) -> string {
	long: [201]u8
	for &c in long {c = 'q'}
	request := host.Prompt_Repair{
		id = 1, head = s.cur.rev, text = "ok", consent = true, boot = {0 = 1},
		renewal = s.cur.tight == 1 ? 3 : 0, grant = grant_of(),
	}
	// A repeat names the committed head.
	if s.cur.phase == 2 {request.head = s.saved.head}
	switch op {
	case "retry_other_id": request.id = 2
	case "retry_other_text": request.text = "no"
	case "retry_stale": request.head -= 1
	case "retry_no_consent": request.consent = false
	case "retry_larger": request.text = string(long[:])
	case "retry_renewal": request.renewal = s.cur.tight == 1 ? 0 : 5
	case "retry_over": request.renewal = s.cur.tight == 1 ? 4 : 7
	case "retry_grant": request.grant.model = "n"
	}
	request.now_ms = tick(s)
	class, out := host.prompt_host_repair(s.h, request)
	if out.reason != .None || out.deny != .None {return status_of(out)}
	#partial switch class {
	case .Duplicate, .Conflict, .Consumed: return fmt.tprint(class)
	}
	if out.status == .Prepared {
		s.saved = request
		s.saved.text = "ok"
		s.cur.slot, s.cur.attempt = 1, out.record.issued[0].attempt
		s.cur.started, s.cur.fenced = 0, 0
	}
	return status_of(out)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if a.kind != s.cur.kind || a.tight != s.cur.tight {return false}
	steps += 1
	if s.h == nil {
		s.status = "NoHost"
		return true
	}
	key := s.agent
	key.attempt = a.attempt
	switch a.op {
	case "reopen":
		release(s)
		s.status = open_again(s) == .None ? "Opened" : "Lost"
		s.cur.fenced = 1
	case "damage":
		s.status = damage(s)
		s.cur.fenced = 1
	case "forge":
		s.status = forge(s)
		s.cur.fenced = 1
	case "retry", "retry_other_id", "retry_other_text", "retry_stale", "retry_no_consent",
	     "retry_larger", "retry_renewal", "retry_over", "retry_grant":
		s.status = repair(s, a.op)
	case "cancel":
		out := advance(s, {event = {op = .Stop, reason = .Cancel}})
		s.status = status_of(out)
		if s.status == "Prepared" {s.cur.slot = 4}
	case "dispatch":
		text: [200]u8
		n := s.cur.kind == 1 ? 200 : 100
		for i in 0 ..< n {text[i] = 'p'}
		facts, ok := measured(.None, string(text[:n]))
		if s.cur.phase == 2 {facts, ok = measured(rejection_of(s), "ok")}
		if !ok {return false}
		out := advance(s, {event = {op = .Dispatch, key = key}}, facts)
		s.status = status_of(out)
		if s.status == "Prepared" {
			s.cur.slot = 2
			if s.cur.phase == 2 {s.cur.sent = 1}
		}
	case "progress":
		out := advance(s, {event = {op = .Progress, key = key}})
		s.status = status_of(out)
		if s.status == "Prepared" {s.cur.started = 1}
	case "reject", "partial":
		facts := st.Prompt_Observed{
			stop_refused = true, terminal_evidence = true, exited = true, joined = a.op == "reject",
			retired = true, cleanup_done = true, effects = st.PROMPT_EFFECTS_NONE,
		}
		out := advance(s, {event = {op = .Prompt_Reject, key = key}}, facts)
		s.status = status_of(out)
		if s.status == "Prepared" {s.cur.slot = 3}
	case "succeed", "fail":
		c := rs.Command{event = {op = .Complete, key = key, outcome = a.op == "fail" ? .Failed : .Success}}
		if a.op == "succeed" {
			answer := "answer"
			c.payload = transmute([]u8)answer
		}
		out := advance(s, c)
		s.status = status_of(out)
		if s.status == "Prepared" {s.cur.slot = 4}
	case:
		return false
	}
	observe(s)
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	w, g := e.cur, s.cur
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "kind", w.kind, g.kind) && ok
	ok = q.check_field(diffs, "tight", w.tight, g.tight) && ok
	ok = q.check_field(diffs, "rev", w.rev, g.rev) && ok
	ok = q.check_field(diffs, "slot", w.slot, g.slot) && ok
	ok = q.check_field(diffs, "phase", w.phase, g.phase) && ok
	ok = q.check_field(diffs, "attempt", w.attempt, g.attempt) && ok
	ok = q.check_field(diffs, "parent", w.parent, g.parent) && ok
	ok = q.check_field(diffs, "successor", w.successor, g.successor) && ok
	ok = q.check_field(diffs, "terminal", w.terminal, g.terminal) && ok
	ok = q.check_field(diffs, "launches", w.launches, g.launches) && ok
	ok = q.check_field(diffs, "charged", w.charged, g.charged) && ok
	ok = q.check_field(diffs, "limit", w.limit, g.limit) && ok
	ok = q.check_field(diffs, "engine", w.engine, g.engine) && ok
	ok = q.check_field(diffs, "started", w.started, g.started) && ok
	ok = q.check_field(diffs, "fenced", w.fenced, g.fenced) && ok
	ok = q.check_field(diffs, "sent", w.sent, g.sent) && ok
	ok = q.check_field(diffs, "blocked", w.blocked, g.blocked) && ok
	ok = q.check_field(diffs, "moved", w.moved, g.moved) && ok
	ok = q.check_field(diffs, "stored", w.stored, g.stored) && ok
	ok = q.check_field(diffs, "sealed", w.sealed, g.sealed) && ok
	ok = q.check_field(diffs, "keyed", w.keyed, g.keyed) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "runhost-prompt-receipt", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = release,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
