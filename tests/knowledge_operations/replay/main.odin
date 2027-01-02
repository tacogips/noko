// Replays Quint traces of tests/knowledge_operations/model.qnt. The production
// domain decides every command, the production projection and publication run
// against a real generation directory, and the results are read back from the
// state and a fresh reader. Only the trace inputs drive the implementation.
// Run with RAVEN_RUN_DIR naming a private scratch directory.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import kn "../../../odin/knowledge"
import knowledgecli "../../../odin/knowledgecli"
import engine "../../../odin/searchindex/engine"

CONTENTS :: 5
UNKNOWN_CONTENT :: u64(99)
IDENTITY :: "knowledge-operations-replay"

MNote :: struct {
	live, tomb, locked: bool,
	rev, content:       u64,
}
MHead :: struct {
	exists:            bool,
	gen, ver, c1, c2: u64,
}
Model :: struct {
	ver:               u64,
	first, second:     MNote,
	published:         MHead,
	upserted, removed: u64,
}
Action :: struct {
	op:                string,
	key, rev, content: u64,
}
Expected :: struct {
	world:  Model,
	status: string,
}
Replay_State :: struct {
	dir:               i32,
	path:              string,
	notes:             kn.State,
	status:            string,
	upserted, removed: u64,
	started:           bool,
}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"world", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "key", "rev", "content"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.key = num(r, "key") or_return
	v.rev = num(r, "rev") or_return
	v.content = num(r, "content") or_return
	if v.key > 2 || v.content > CONTENTS {return {}, bad("input outside model")}
	return v, nil
}

decode_note :: proc(world: q.Record, name: string) -> (n: MNote, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(world, name)) or_return
	q.require_exact_fields(r, {"live", "tomb", "locked", "rev", "content"}) or_return
	n.live = flag(r, "live") or_return
	n.tomb = flag(r, "tomb") or_return
	n.locked = flag(r, "locked") or_return
	n.rev = num(r, "rev") or_return
	n.content = num(r, "content") or_return
	return n, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	w := q.expect_record(q.field_value(row, "world")) or_return
	q.require_exact_fields(w, {"ver", "first", "second", "published", "upserted", "removed"}) or_return
	e.world.ver = num(w, "ver") or_return
	e.world.first = decode_note(w, "first") or_return
	e.world.second = decode_note(w, "second") or_return
	e.world.upserted = num(w, "upserted") or_return
	e.world.removed = num(w, "removed") or_return
	h := q.expect_record(q.field_value(w, "published")) or_return
	q.require_exact_fields(h, {"exists", "gen", "ver", "c1", "c2"}) or_return
	e.world.published.exists = flag(h, "exists") or_return
	e.world.published.gen = num(h, "gen") or_return
	e.world.published.ver = num(h, "ver") or_return
	e.world.published.c1 = num(h, "c1") or_return
	e.world.published.c2 = num(h, "c2") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

SCOPES := [1]kn.Scope{{library = "lib", notebook = "book"}}

grant :: proc() -> kn.Grant {
	return kn.Grant{actor = .User, ops = {.Read, .Read_Content, .Create, .Edit, .Delete}, scopes = SCOPES[:]}
}

markdown :: proc(content: u64) -> string {
	return fmt.tprintf("# n%d\nbody %d", content, content)
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	cleanup(s)
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return false}
	s.path = fmt.aprintf("%s/kops-replay.%d.%d", base, posix.getpid(), runs)
	cpath := fmt.ctprintf("%s", s.path)
	if posix.mkdir(cpath, transmute(posix.mode_t)u16(0o700)) != .OK {return false}
	s.dir = i32(posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if s.dir < 0 {return false}
	s.notes = kn.state_init(context.allocator)
	s.status = "Ok"
	s.started = true
	return true
}

reason_name :: proc(r: kn.Reason) -> string {
	if r == .None {return "Ok"}
	return fmt.tprintf("%v", r)
}

publish :: proc(s: ^Replay_State) -> bool {
	projection, ok := knowledgecli.project_notes(&s.notes, grant(), context.allocator)
	if !ok {return false}
	defer knowledgecli.projection_release(&projection)
	target := knowledgecli.index_target(&s.notes, &projection, IDENTITY)
	dir := engine.Dir{s.dir, s.path}
	report, failure := knowledgecli.refresh_index(dir, &target, nil, context.allocator)
	if failure != .None {
		s.status = fmt.tprintf("%v", failure)
		return true
	}
	s.status = "Unchanged" if report.unchanged else "Published"
	s.upserted, s.removed = u64(report.upserted), u64(report.removed)
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.upserted, s.removed = 0, 0
	steps += 1
	id := kn.Note_ID(a.key)
	version := s.notes.version
	r: kn.Result
	switch a.op {
	case "add", "seed":
		next, ok := kn.next_note_id(&s.notes)
		if !ok || next != id {return false}
		if a.op == "add" {
			r = kn.apply(&s.notes, version, grant(), kn.Create{id = id, library = "lib", notebook = "book", category = .Knowledge, markdown = markdown(a.content)})
		} else {
			// Trusted material is what regular commands may not change.
			r = kn.apply_ingest(&s.notes, version, kn.System_Grant{trusted = true}, kn.Ingest{id = id, library = "lib", notebook = "book", category = .Knowledge, markdown = markdown(a.content)})
		}
	case "update":
		r = kn.apply(&s.notes, version, grant(), kn.Edit{id = id, expected_revision = a.rev, markdown = markdown(a.content)})
	case "delete":
		r = kn.apply(&s.notes, version, grant(), kn.Delete{id = id, expected_revision = a.rev})
	case "sync":
		return publish(s)
	case: return false
	}
	s.status = reason_name(r.reason)
	return true
}

content_of :: proc(body: string) -> u64 {
	for c in 1 ..= u64(CONTENTS) {
		if body == markdown(c) {return c}
	}
	return UNKNOWN_CONTENT
}

observe_note :: proc(s: ^Replay_State, key: u64) -> MNote {
	m: MNote
	id := kn.Note_ID(key)
	if i := kn.find_note(&s.notes, id); i >= 0 {
		n := &s.notes.notes[i]
		m.live = true
		m.locked = n.provenance == .System
		m.rev = n.revision
		m.content = content_of(n.markdown)
	} else if t := kn.find_tomb(&s.notes, id); t >= 0 {
		m.tomb = true
		m.rev = s.notes.tombs[t].revision
	}
	return m
}

published_content :: proc(reader: ^engine.Reader, key: u64) -> u64 {
	fp, found := engine.reader_lookup(reader, fmt.tprintf(knowledgecli.KEY_FORMAT, key))
	if !found {return 0}
	for c in 1 ..= u64(CONTENTS) {
		if fp == engine.fingerprint(fmt.tprintf("n%d", c), markdown(c)) {return c}
	}
	return UNKNOWN_CONTENT
}

observe_head :: proc(s: ^Replay_State) -> (h: MHead, ok: bool) {
	reader, failure := engine.open_reader(engine.Dir{s.dir, s.path}, context.allocator)
	if failure == .Missing {return {}, true}
	if failure != .None {return {}, false}
	defer engine.reader_close(reader)
	info := engine.reader_info(reader)
	h = MHead{true, info.generation, info.vector.version[knowledgecli.NOTES_SOURCE], published_content(reader, 1), published_content(reader, 2)}
	return h, true
}

compare_note :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: MNote) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.live", label), want.live, got.live)
	ok = q.check_field(diffs, fmt.tprintf("%s.tomb", label), want.tomb, got.tomb) && ok
	// A tombstone's protection is not observable.
	if want.live {ok = q.check_field(diffs, fmt.tprintf("%s.locked", label), want.locked, got.locked) && ok}
	ok = q.check_field(diffs, fmt.tprintf("%s.rev", label), want.rev, got.rev) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.content", label), want.content, got.content) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	w := e.world
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "ver", w.ver, s.notes.version) && ok
	ok = compare_note(diffs, "doc1", w.first, observe_note(s, 1)) && ok
	ok = compare_note(diffs, "doc2", w.second, observe_note(s, 2)) && ok
	ok = q.check_field(diffs, "upserted", w.upserted, s.upserted) && ok
	ok = q.check_field(diffs, "removed", w.removed, s.removed) && ok
	head, read := observe_head(s)
	ok = q.check_field(diffs, "head.readable", true, read) && ok
	ok = q.check_field(diffs, "head.exists", w.published.exists, head.exists) && ok
	ok = q.check_field(diffs, "head.publications", w.published.gen, head.gen) && ok
	ok = q.check_field(diffs, "head.version", w.published.ver, head.ver) && ok
	ok = q.check_field(diffs, "head.doc1", w.published.c1, head.c1) && ok
	ok = q.check_field(diffs, "head.doc2", w.published.c2, head.c2) && ok
	dirty := !w.published.exists || w.published.ver != w.ver
	ok = q.check_field(diffs, "dirty", dirty, !head.exists || head.ver != s.notes.version) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.started {
		kn.state_release(&s.notes)
		posix.close(posix.FD(s.dir))
	}
	if len(s.path) > 0 {delete(s.path)}
	s^ = {}
}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "knowledge_operations", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 || steps == 0 {return 1}
	return 0
}
