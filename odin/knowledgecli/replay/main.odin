// Replays Quint traces of odin/knowledgecli/model.qnt against the compiled
// production operator. The implementation is driven with inputs alone: real
// argv, a real private store, and the payload on a regular-file stdin. The
// expected values come only from the trace. Observations are the refusal
// reason, whether any payload byte was read, the store version, the visible
// IDs, revisions, links, content bytes, and what a fresh handle reopens. The
// hidden slots are seeded independently through the store, not the operator.
// Run with RAVEN_RUN_DIR naming the private scratch directory.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import kn "../../knowledge"
import store "../../knowledge/store"
import cli ".."

MNote :: struct {
	live, tomb: bool,
	rev:        u64,
}
Model :: struct {
	ver:  u64,
	n:    [4]MNote,
	edge: [2]bool,
}
Action :: struct {
	op:                                          string,
	slot, peer, ver, rev, pre, bad, junk: u64,
}
Expected :: struct {
	cur, prev: Model,
	status:    string,
	read:      bool,
}
Replay_State :: struct {
	path:      string, // resolved store directory
	started:   bool,
	cur:       Model,
	status:    string,
	read:      bool,
	content:   [2]string,
	pend_slot: u64,
	pend_text: string,
}

runs, steps, ios: int
root: string

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status", "read"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "slot", "peer", "ver", "rev", "pre", "bad", "junk"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.slot = num(r, "slot") or_return
	v.peer = num(r, "peer") or_return
	v.ver = num(r, "ver") or_return
	v.rev = num(r, "rev") or_return
	v.pre = num(r, "pre") or_return
	v.bad = num(r, "bad") or_return
	v.junk = num(r, "junk") or_return
	if v.slot > 4 || v.peer > 4 || v.bad > 6 || v.junk > 1 {return {}, bad("input outside model")}
	return v, nil
}

decode_model :: proc(row: q.Record, name: string) -> (m: Model, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"ver", "n", "edge"}) or_return
	m.ver = num(r, "ver") or_return
	edges := q.expect_list(q.field_value(r, "edge")) or_return
	if len(edges) != 2 {return {}, bad("expected two edges")}
	for item, i in edges {m.edge[i] = q.expect_bool(item) or_return}
	notes := q.expect_list(q.field_value(r, "n")) or_return
	if len(notes) != 4 {return {}, bad("expected four notes")}
	for x, i in notes {
		nr := q.expect_record(x) or_return
		q.require_exact_fields(nr, {"live", "tomb", "rev"}) or_return
		m.n[i].live = q.expect_bool(q.field_value(nr, "live")) or_return
		m.n[i].tomb = q.expect_bool(q.field_value(nr, "tomb")) or_return
		m.n[i].rev = num(nr, "rev") or_return
	}
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_model(row, "cur") or_return
	e.prev = decode_model(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	e.read = q.expect_bool(q.field_value(row, "read")) or_return
	return e, nil
}

// ---- host helpers -----------------------------------------------------------

User_All :: kn.Operations{.List, .Read, .Read_Content, .Create, .Edit, .Delete, .Attach, .Link}

next_dir :: proc() -> (string, bool) {
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return "", false}
	// The operator refuses links, so the resolved directory is used. The
	// small libc result is deliberately left to process exit.
	resolved := posix.realpath(base, nil)
	if resolved == nil {return "", false}
	path := fmt.aprintf("%s/kc-replay.%d.%d", string(resolved), posix.getpid(), runs)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if posix.mkdir(cpath, transmute(posix.mode_t)u16(0o700)) != .OK {
		delete(path)
		return "", false
	}
	return path, true
}

open_dir :: proc(path: string) -> i32 {
	return i32(posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
}

// Seed slot 3 (a user note of another scope) and slot 4 (protected system
// material of the caller's scope) through the store itself.
seed :: proc(path: string) -> bool {
	fd := open_dir(path)
	if fd < 0 {return false}
	defer posix.close(posix.FD(fd))
	h, why := store.open(fd)
	if why != .None {return false}
	defer store.close(h)
	other := [1]kn.Scope{{library = "lib", notebook = "book", topic = "other"}}
	g := kn.Grant {
		actor  = .User,
		ops    = User_All,
		scopes = other[:],
	}
	r := store.apply(h, 0, g, kn.Create{id = 3, library = "lib", notebook = "book", topic = "other", category = .Knowledge, markdown = "# other scope\n"})
	if r.reason != .None {return false}
	r = store.ingest(h, 1, kn.System_Grant{trusted = true}, kn.Ingest{id = 4, library = "lib", notebook = "book", category = .Knowledge, markdown = "# protected\n", read_only = true})
	return r.reason == .None
}

new_file :: proc(data: string) -> i32 {
	ios += 1
	path := fmt.ctprintf("%s.io.%d", root, ios)
	fd := i32(posix.open(path, {.CREAT, .EXCL, .RDWR, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd >= 0 && len(data) > 0 {cli.write_all(fd, transmute([]u8)data)}
	if fd >= 0 {posix.lseek(posix.FD(fd), 0, .SET)}
	return fd
}

slurp :: proc(fd: i32) -> string {
	posix.lseek(posix.FD(fd), 0, .SET)
	buf: [dynamic]u8
	chunk: [4096]u8
	for {
		n := posix.read(posix.FD(fd), raw_data(chunk[:]), len(chunk))
		if n <= 0 {break}
		append(&buf, ..chunk[:n])
	}
	return string(buf[:])
}

Call :: struct {
	code:   int,
	stdout: string,
	stderr: string,
	read:   bool,
}

call :: proc(argv: []string, stdin: string) -> Call {
	in_fd, out_fd, err_fd := new_file(stdin), new_file(""), new_file("")
	c: Call
	c.code = cli.run(argv, cli.Streams{in_fd, out_fd, err_fd}, context.allocator)
	c.read = posix.lseek(posix.FD(in_fd), 0, .CUR) > 0
	c.stdout, c.stderr = slurp(out_fd), slurp(err_fd)
	posix.close(posix.FD(in_fd))
	posix.close(posix.FD(out_fd))
	posix.close(posix.FD(err_fd))
	return c
}

call_free :: proc(c: ^Call) {
	delete(c.stdout)
	delete(c.stderr)
}

// The reason name printed on stderr, or "ok".
status_of :: proc(c: Call) -> string {
	if c.code == 0 {return "ok"}
	at := strings.index(c.stderr, "error: ")
	if at < 0 {return "no-reason"}
	rest := c.stderr[at + 7:]
	end := strings.index_byte(rest, '\n')
	if end < 0 {end = len(rest)}
	return strings.clone(rest[:end], context.temp_allocator)
}

join :: proc(parts: ..[]string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for p in parts {append(&out, ..p)}
	return out[:]
}

// Slice literals live on the stack, so lists are copied before they return.
scope_args :: proc(s: ^Replay_State) -> []string {
	return join([]string{"--store", s.path, "--library", "lib", "--notebook", "book", "--topicless"})
}

id_text :: proc(n: u64) -> string {
	return fmt.tprintf("%d", n)
}

// The consent token, perturbed in exactly one field when bad is nonzero.
consent_args :: proc(a: Action, verb: string, rev: u64) -> []string {
	v, r := a.ver, rev
	cverb, cid, cnb, cv, cr := verb, a.slot, "book", v, r
	peer_text := ""
	if verb == "link" {peer_text = id_text(a.peer)}
	switch a.bad {
	case 1: cverb = "edit" if verb != "edit" else "delete"
	case 2: cid = a.slot + 1
	case 3: cnb = "other"
	case 4: cv = v + 1
	case 5: cr = r + 1
	case 6: peer_text = "9" if verb == "link" else "8"
	}
	token := join([]string{"--actor", "user", "--version", id_text(v), "--revision", id_text(r), "--confirm", cverb, "user", id_text(cid), "lib", cnb, "topicless", id_text(cv), id_text(cr)})
	if len(peer_text) == 0 {return token}
	return join(token, []string{"PEER", peer_text})
}

// ---- driver -----------------------------------------------------------------

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	cleanup(s)
	s^ = {}
	path, ok := next_dir()
	if !ok {return false}
	s.path = path
	root = path
	if !seed(path) {return false}
	s.status = "ok"
	s.started = true
	return observe(s)
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.pend_slot = 0
	s.read = false
	if a.op == "reopen" {
		s.status = "ok"
		steps += 1
		return observe(s)
	}
	text := ""
	stdin := ""
	id := id_text(a.slot)
	// The command line cannot spell revision zero for an existing-note verb.
	// A note the model says is absent is refused whatever revision is named,
	// so one is substituted there.
	rev, pre := max(a.rev, 1), max(a.pre, 1)
	argv: []string
	switch a.op {
	case "create":
		text = fmt.tprintf("# 東京 %d\n本文 create %d\n", a.slot, steps)
		stdin = text if a.junk == 0 else "bad \xff utf8"
		argv = join([]string{"create", id}, scope_args(s), consent_args(a, "create", 0), []string{"--stdin"})
	case "edit":
		text = fmt.tprintf("# 編集 %d\n本文 edit %d\n", a.slot, steps)
		stdin = text if a.junk == 0 else "bad \xff utf8"
		argv = join([]string{"edit", id}, scope_args(s), consent_args(a, "edit", rev), []string{"--stdin"})
	case "link":
		argv = join([]string{"link", id, id_text(a.peer)}, scope_args(s), consent_args(a, "link", rev), []string{"--peer-revision", id_text(pre)})
	case "delete":
		argv = join([]string{"delete", id}, scope_args(s), consent_args(a, "delete", rev))
	case: return false
	}
	c := call(argv, stdin)
	defer call_free(&c)
	s.status = strings.clone(status_of(c), context.temp_allocator)
	s.read = c.read
	if (a.op == "create" || a.op == "edit") && len(text) > 0 {
		s.pend_slot = a.slot
		delete(s.pend_text)
		s.pend_text = strings.clone(text)
	}
	steps += 1
	return observe(s)
}

// Build the observed model from the committed files through a fresh handle.
observe :: proc(s: ^Replay_State) -> bool {
	fd := open_dir(s.path)
	if fd < 0 {return false}
	defer posix.close(posix.FD(fd))
	h, why := store.open(fd)
	if why != .None {return false}
	defer store.close(h)
	st, srv := store.snapshot(h)
	if srv != .None {return false}
	defer kn.state_release(&st)
	m: Model
	m.ver = st.version
	for slot in 1 ..= 4 {
		id := kn.Note_ID(slot)
		mn := &m.n[slot - 1]
		if i := kn.find_note(&st, id); i >= 0 {
			mn.live = true
			mn.rev = st.notes[i].revision
		} else if ti := kn.find_tomb(&st, id); ti >= 0 {
			mn.tomb = true
			mn.rev = st.tombs[ti].revision
		}
	}
	for slot in 1 ..= 2 {
		_, found := kn.edge_slot(&st, kn.Edge{kn.Note_ID(slot), kn.Note_ID(3 - slot), .Link})
		m.edge[slot - 1] = found
	}
	s.cur = m
	return true
}

// The operator's own reads: visible IDs, content bytes, hidden-note absence.
compare_reads :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	list := call(join([]string{"list"}, scope_args(s), []string{"--output", "json"}), "")
	want := make([dynamic]u64, context.temp_allocator)
	for slot in 1 ..= 2 {
		if e.cur.n[slot - 1].live {append(&want, u64(slot))}
	}
	got := make([dynamic]u64, context.temp_allocator)
	rest := list.stdout
	for {
		at := strings.index(rest, `"id":"`)
		if at < 0 {break}
		rest = rest[at + 6:]
		end := strings.index_byte(rest, '"')
		if end < 0 {break}
		n, nok := parse_digits(rest[:end])
		if nok {append(&got, n)}
		rest = rest[end:]
	}
	ok = q.check_field(diffs, "reads.list.code", 0, list.code) && ok
	ok = q.check_list(diffs, "reads.list.ids", want[:], got[:]) && ok
	call_free(&list)
	for slot in 1 ..= 4 {
		mn := e.cur.n[slot - 1]
		visible := slot <= 2 && mn.live
		show := call(join([]string{"show", id_text(u64(slot))}, scope_args(s)), "")
		if visible {
			ok = q.check_field(diffs, fmt.tprintf("reads.show%d.code", slot), 0, show.code) && ok
			ok = q.check_field(diffs, fmt.tprintf("reads.show%d.rev", slot), true, strings.contains(show.stdout, fmt.tprintf("revision: %d\n", mn.rev))) && ok
		} else {
			// Hidden, protected, other-scope, retired and never-created notes
			// all look the same.
			ok = q.check_field(diffs, fmt.tprintf("reads.show%d.reason", slot), "not-found", status_of(show)) && ok
		}
		call_free(&show)
		if visible {
			exp := call(join([]string{"export", id_text(u64(slot))}, scope_args(s), []string{"--revision", id_text(mn.rev), "--raw-stdout"}), "")
			ok = q.check_field(diffs, fmt.tprintf("reads.content%d", slot), s.content[slot - 1], exp.stdout) && ok
			call_free(&exp)
		}
	}
	return ok
}

parse_digits :: proc(text: string) -> (u64, bool) {
	if len(text) == 0 {return 0, false}
	v: u64
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
		v = v * 10 + u64(c - '0')
	}
	return v, true
}

cmp_model :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Model) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.ver", label), want.ver, got.ver)
	for i in 0 ..< 4 {
		w, g := want.n[i], got.n[i]
		ok = q.check_field(diffs, fmt.tprintf("%s.n%d.live", label, i + 1), w.live, g.live) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.n%d.tomb", label, i + 1), w.tomb, g.tomb) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.n%d.rev", label, i + 1), w.rev, g.rev) && ok
	}
	ok = q.check_field(diffs, fmt.tprintf("%s.edge", label), want.edge, got.edge) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	// The candidate text became the note's content only if the trace says the
	// version moved.
	if s.pend_slot != 0 && e.cur.ver != e.prev.ver {
		delete(s.content[s.pend_slot - 1])
		s.content[s.pend_slot - 1] = strings.clone(s.pend_text)
	}
	s.pend_slot = 0
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "read", e.read, s.read) && ok
	ok = cmp_model(diffs, "cur", e.cur, s.cur) && ok
	ok = compare_reads(s, e, diffs) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	for c in s.content {
		if len(c) > 0 {delete(c)}
	}
	if len(s.pend_text) > 0 {delete(s.pend_text)}
	if len(s.path) > 0 {delete(s.path)}
	s^ = {}
}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "knowledgecli", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 || steps == 0 {return 1}
	return 0
}
