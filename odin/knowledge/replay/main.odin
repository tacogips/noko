// Replays Quint traces of odin/knowledge/model.qnt against real on-disk
// stores. Expected values come only from the trace; the implementation is
// driven with typed commands built from the trace inputs and its results are
// read back from the files through fresh handles (and, for ordering, through
// the long-lived handle). Contents and attachment bytes are compared with the
// bytes this replay itself sent. Run with RAVEN_RUN_DIR naming the private
// scratch directory supplied by the Raven child runner.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import kn ".."
import store "../store"

MNote :: struct {
	live, tomb: bool,
	rev:        u64,
	b:          [2]bool,
}
MRow :: struct {
	kind, op:                string,
	note, peer, rev, dig: u64,
}
Model :: struct {
	ver:   u64,
	reg:   bool,
	n:     [2]MNote,
	edge:  [2]bool,
	obj:   [2]bool,
	feed:  []MRow,
	pend:  bool,
}
Action :: struct {
	op:                              string,
	slot, dig, ver, rev, drev, cut: u64,
}
Expected :: struct {
	cur, prev: Model,
	status:    string,
}
Replay_State :: struct {
	dir:        i32,
	handle:     ^store.Store,
	cur:        Model,
	status:     string,
	started:    bool,
	content:    [2]string, // what each live note must read back
	pend_slot:  u64,
	pend_text:  string,
	edits:      int,
	feed_rows:  int,
}

runs, steps: int
blobs: [2]string
digests: [2]kn.Content_ID

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "slot", "dig", "ver", "rev", "drev", "cut"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.slot = num(r, "slot") or_return
	v.dig = num(r, "dig") or_return
	v.ver = num(r, "ver") or_return
	v.rev = num(r, "rev") or_return
	v.drev = num(r, "drev") or_return
	v.cut = num(r, "cut") or_return
	if v.slot > 2 || v.dig > 2 || v.cut > 3 {return {}, bad("input outside model")}
	return v, nil
}

decode_bools :: proc(r: q.Record, field: string) -> (out: [2]bool, err: q.Decode_Error) {
	list := q.expect_list(q.field_value(r, field)) or_return
	if len(list) != 2 {return {}, bad("expected two booleans")}
	for item, i in list {out[i] = q.expect_bool(item) or_return}
	return out, nil
}

decode_model :: proc(row: q.Record, name: string, a: mem.Allocator) -> (m: Model, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"ver", "reg", "n", "edge", "obj", "feed", "pend"}) or_return
	m.ver = num(r, "ver") or_return
	m.reg = q.expect_bool(q.field_value(r, "reg")) or_return
	m.pend = q.expect_bool(q.field_value(r, "pend")) or_return
	m.edge = decode_bools(r, "edge") or_return
	m.obj = decode_bools(r, "obj") or_return
	notes := q.expect_list(q.field_value(r, "n")) or_return
	if len(notes) != 2 {return {}, bad("expected two notes")}
	for x, i in notes {
		nr := q.expect_record(x) or_return
		q.require_exact_fields(nr, {"live", "tomb", "rev", "b"}) or_return
		m.n[i].live = q.expect_bool(q.field_value(nr, "live")) or_return
		m.n[i].tomb = q.expect_bool(q.field_value(nr, "tomb")) or_return
		m.n[i].rev = num(nr, "rev") or_return
		m.n[i].b = decode_bools(nr, "b") or_return
	}
	feed := q.expect_list(q.field_value(r, "feed")) or_return
	rows, merr := make([]MRow, len(feed), a)
	if merr != .None {return {}, bad("allocation")}
	for x, i in feed {
		fr := q.expect_record(x) or_return
		q.require_exact_fields(fr, {"kind", "op", "note", "peer", "rev", "dig"}) or_return
		rows[i].kind = q.expect_string(q.field_value(fr, "kind")) or_return
		rows[i].op = q.expect_string(q.field_value(fr, "op")) or_return
		rows[i].note = num(fr, "note") or_return
		rows[i].peer = num(fr, "peer") or_return
		rows[i].rev = num(fr, "rev") or_return
		rows[i].dig = num(fr, "dig") or_return
	}
	m.feed = rows
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_model(row, "cur", a) or_return
	e.prev = decode_model(row, "prev", a) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// Two fixed blobs, ordered so digest 1 sorts before digest 2 bytewise.
init_blobs :: proc() {
	a, b := "alpha attachment bytes \x00\x01\x02 東京", "beta attachment bytes \xfe\xff"
	da, db := kn.content_id_of(transmute([]u8)a), kn.content_id_of(transmute([]u8)b)
	if string(da[:]) < string(db[:]) {
		blobs = {a, b}
		digests = {da, db}
	} else {
		blobs = {b, a}
		digests = {db, da}
	}
}

GRANT_SCOPES := [1]kn.Scope{{library = "lib", notebook = "book"}}

grant :: proc() -> kn.Grant {
	return kn.Grant {
		actor = .User,
		ops = {.List, .Read, .Read_Content, .Create, .Edit, .Delete, .Attach, .Link},
		scopes = GRANT_SCOPES[:],
		indexing = true,
	}
}

scratch_dir :: proc() -> (fd: i32, ok: bool) {
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return -1, false}
	path := fmt.ctprintf("%s/kn-replay.%d.%d", base, posix.getpid(), runs)
	if posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) != .OK {return -1, false}
	fd = i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	return fd, fd >= 0
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	cleanup(s)
	s^ = {}
	init_blobs()
	fd, ok := scratch_dir()
	if !ok {return false}
	s.dir = fd
	h, why := store.open(fd)
	if why != .None {return false}
	s.handle = h
	s.status = "Ok"
	s.started = true
	return observe(s)
}

// Whether the physical object file for a digest exists.
object_present :: proc(s: ^Replay_State, digest: kn.Content_ID) -> bool {
	od := i32(posix.openat(posix.FD(s.dir), "objects", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if od < 0 {return false}
	defer posix.close(posix.FD(od))
	hex := kn.content_hex(digest)
	name := fmt.ctprintf("%s", string(hex[:]))
	st: posix.stat_t
	return posix.fstatat(posix.FD(od), name, &st, {.SYMLINK_NOFOLLOW}) == .OK
}

reason_name :: proc(r: kn.Reason) -> string {
	if r == .None {return "Ok"}
	return fmt.tprintf("%v", r)
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.pend_slot = 0
	if a.op == "reopen" {
		store.close(s.handle)
		h, why := store.open(s.dir)
		if why != .None {return false}
		s.handle = h
		s.status = "Ok"
		steps += 1
		return observe(s)
	}
	g := grant()
	id := kn.Note_ID(a.slot)
	obj_steps := 0
	cut := 0
	r: kn.Result
	switch a.op {
	case "create":
		text := fmt.aprintf("# 東京 %d\n本文 create", a.slot)
		defer delete(text)
		s.pend_slot = a.slot
		if a.cut == 2 {cut = 2} else if a.cut == 3 {cut = 5}
		s.handle.cut = cut
		r = store.apply(s.handle, a.ver, g, kn.Create{id = id, library = "lib", notebook = "book", category = .Knowledge, markdown = text, expected_revision = a.rev})
		keep_text(s, text)
	case "edit":
		s.edits += 1
		text := fmt.aprintf("# 編集 %d\n本文 edit %d", a.slot, s.edits)
		defer delete(text)
		if a.cut == 2 {cut = 2} else if a.cut == 3 {cut = 5}
		s.handle.cut = cut
		r = store.apply(s.handle, a.ver, g, kn.Edit{id = id, expected_revision = a.rev, markdown = text})
		s.pend_slot = a.slot
		keep_text(s, text)
	case "attach":
		d := digests[a.dig - 1]
		obj_steps = 1 if object_present(s, d) else 6
		switch a.cut {
		case 1: cut = 3
		case 2: cut = obj_steps + 2
		case 3: cut = obj_steps + 5
		}
		s.handle.cut = cut
		r = store.attach(s.handle, a.ver, g, id, a.rev, "application/octet-stream", transmute([]u8)blobs[a.dig - 1])
	case "link":
		if a.cut == 2 {cut = 2} else if a.cut == 3 {cut = 5}
		s.handle.cut = cut
		r = store.apply(s.handle, a.ver, g, kn.Link{src = id, src_revision = a.rev, dst = kn.Note_ID(3 - a.slot), dst_revision = a.drev})
	case "delete":
		if a.cut == 2 {cut = 2} else if a.cut == 3 {cut = 5}
		s.handle.cut = cut
		r = store.apply(s.handle, a.ver, g, kn.Delete{id = id, expected_revision = a.rev})
	case: return false
	}
	s.handle.cut = 0
	s.status = reason_name(r.reason)
	// A failure or uncertainty never returns a receipt.
	if r.reason != .None && (r.changed || r.version != 0 || r.revision != 0 || r.id != 0) {return false}
	steps += 1
	return observe(s)
}

// The candidate text of the last create or edit, kept until compare knows
// from the trace whether it committed.
keep_text :: proc(s: ^Replay_State, text: string) {
	if len(s.pend_text) > 0 {delete(s.pend_text)}
	s.pend_text = fmt.aprintf("%s", text)
}

fresh_state :: proc(s: ^Replay_State) -> (kn.State, kn.Reason) {
	h, why := store.open(s.dir)
	if why != .None {return {}, why}
	defer store.close(h)
	return store.snapshot(h)
}

row_of :: proc(c: kn.Change) -> MRow {
	r: MRow
	switch c.kind {
	case .Library: r.kind = "Library"
	case .Notebook: r.kind = "Notebook"
	case .Note: r.kind = "Note"
	case .Edge: r.kind = "Edge"
	case .Binding: r.kind = "Binding"
	}
	r.op = "Put" if c.op == .Put else "Delete"
	r.note, r.peer, r.rev = u64(c.note), u64(c.peer), c.revision
	if c.kind == .Binding {
		for i in 0 ..< 2 {
			if digests[i] == c.digest {r.dig = u64(i + 1)}
		}
	}
	return r
}

// Build the observed model from the committed files through a fresh handle.
observe :: proc(s: ^Replay_State) -> bool {
	st, why := fresh_state(s)
	if why != .None {return false}
	defer kn.state_release(&st)
	m: Model
	m.ver = st.version
	m.reg = len(st.libraries) > 0
	for slot in 1 ..= 2 {
		id := kn.Note_ID(slot)
		mn := &m.n[slot - 1]
		if i := kn.find_note(&st, id); i >= 0 {
			mn.live = true
			mn.rev = st.notes[i].revision
		} else if ti := kn.find_tomb(&st, id); ti >= 0 {
			mn.tomb = true
			mn.rev = st.tombs[ti].revision
		}
		for d in 0 ..< 2 {
			_, found := kn.binding_slot(&st, id, digests[d])
			mn.b[d] = found
		}
		_, ef := kn.edge_slot(&st, kn.Edge{id, kn.Note_ID(3 - slot), .Link})
		m.edge[slot - 1] = ef
	}
	for d in 0 ..< 2 {m.obj[d] = object_present(s, digests[d])}
	rows := make([]MRow, len(st.changes))
	for c, i in st.changes {rows[i] = row_of(c)}
	m.feed = rows
	m.pend = s.handle.needs_reload
	if len(s.cur.feed) > 0 {delete(s.cur.feed)}
	s.cur = m
	return true
}

feed_text :: proc(rows: []MRow) -> string {
	out := ""
	for r in rows {
		out = fmt.tprintf("%s[%s %s %d %d %d %d]", out, r.kind, r.op, r.note, r.peer, r.rev, r.dig)
	}
	return out
}

cmp_model :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Model) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.ver", label), want.ver, got.ver)
	ok = q.check_field(diffs, fmt.tprintf("%s.reg", label), want.reg, got.reg) && ok
	for i in 0 ..< 2 {
		w, g := want.n[i], got.n[i]
		ok = q.check_field(diffs, fmt.tprintf("%s.n%d.live", label, i + 1), w.live, g.live) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.n%d.tomb", label, i + 1), w.tomb, g.tomb) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.n%d.rev", label, i + 1), w.rev, g.rev) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.n%d.bind", label, i + 1), w.b, g.b) && ok
	}
	ok = q.check_field(diffs, fmt.tprintf("%s.edge", label), want.edge, got.edge) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.obj", label), want.obj, got.obj) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.feed", label), feed_text(want.feed), feed_text(got.feed)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.pend", label), want.pend, got.pend) && ok
	return ok
}

// Contents, attachment bytes, ordering and cursor pages read through fresh
// and existing handles, compared with what this replay itself sent.
compare_reads :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	g := grant()
	ok := true
	fresh, why := store.open(s.dir)
	if why != .None {return q.check_field(diffs, "reads.open", 0, 1)}
	defer store.close(fresh)
	for slot in 1 ..= 2 {
		mn := e.cur.n[slot - 1]
		id := kn.Note_ID(slot)
		if !mn.live {
			sum, drc := store.detail(fresh, g, id)
			kn.summary_release(&sum, context.allocator)
			ok = q.check_field(diffs, fmt.tprintf("reads.absent%d", slot), "Missing", reason_name(drc)) && ok
			continue
		}
		text, trc := store.read_markdown(fresh, g, id, mn.rev)
		ok = q.check_field(diffs, fmt.tprintf("reads.content.reason%d", slot), "Ok", reason_name(trc)) && ok
		ok = q.check_field(diffs, fmt.tprintf("reads.content%d", slot), s.content[slot - 1], text) && ok
		delete(text)
		stale_text, stale := store.read_markdown(fresh, g, id, mn.rev + 1)
		delete(stale_text)
		ok = q.check_field(diffs, fmt.tprintf("reads.stale%d", slot), "Stale_Revision", reason_name(stale)) && ok
		for d in 0 ..< 2 {
			if !mn.b[d] {continue}
			att, arc := store.read_attachment(fresh, g, id, mn.rev, digests[d])
			ok = q.check_field(diffs, fmt.tprintf("reads.attachment.reason%d.%d", slot, d + 1), "Ok", reason_name(arc)) && ok
			ok = q.check_field(diffs, fmt.tprintf("reads.attachment%d.%d", slot, d + 1), blobs[d], string(att.bytes)) && ok
			store.attachment_release(&att, context.allocator)
		}
	}
	// Ordering through the fresh and the long-lived handle.
	want_ids := make([dynamic]u64, context.temp_allocator)
	for slot in 1 ..= 2 {
		if e.cur.n[slot - 1].live {append(&want_ids, u64(slot))}
	}
	for h, which in ([2]^store.Store{fresh, s.handle}) {
		page, prc := store.list(h, g, kn.Filter{}, 0, 100)
		got := make([dynamic]u64, context.temp_allocator)
		for row in page.rows {append(&got, u64(row.id))}
		ok = q.check_list(diffs, fmt.tprintf("reads.order%d", which), want_ids[:], got[:]) && ok
		ok = q.check_field(diffs, fmt.tprintf("reads.order.reason%d", which), "Ok", reason_name(prc)) && ok
		kn.page_release(&page, context.allocator)
	}
	// Size-one change pages concatenate to the whole feed.
	cursor, count := kn.Cursor(0), 0
	for {
		page, crc := store.changes_since(fresh, g, cursor, 1)
		if crc != .None || len(page.rows) == 0 {
			if crc == .None && page.next != cursor {ok = q.check_field(diffs, "reads.cursor.empty", u64(cursor), u64(page.next)) && ok}
			kn.change_page_release(&page, context.allocator)
			break
		}
		count += 1
		if page.rows[0].change.seq != u64(count) {ok = q.check_field(diffs, "reads.cursor.seq", u64(count), page.rows[0].change.seq) && ok}
		cursor = page.next
		kn.change_page_release(&page, context.allocator)
	}
	ok = q.check_field(diffs, "reads.cursor.count", len(e.cur.feed), count) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	// The candidate text of an edit or create became the note's content only
	// if the trace says the version moved.
	if s.pend_slot != 0 && e.cur.ver != e.prev.ver {
		delete(s.content[s.pend_slot - 1])
		s.content[s.pend_slot - 1] = fmt.aprintf("%s", s.pend_text)
	}
	s.pend_slot = 0
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = cmp_model(diffs, "cur", e.cur, s.cur) && ok
	ok = compare_reads(s, e, diffs) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.handle != nil {store.close(s.handle)}
	if s.dir > 0 {posix.close(posix.FD(s.dir))}
	for c in s.content {
		if len(c) > 0 {delete(c)}
	}
	if len(s.pend_text) > 0 {delete(s.pend_text)}
	if len(s.cur.feed) > 0 {delete(s.cur.feed)}
	s^ = {}
}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "knowledge", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 || steps == 0 {return 1}
	return 0
}
