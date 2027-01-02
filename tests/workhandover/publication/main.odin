// Publication, corruption and allocation consumer for the R5 task handover.
// It drives only the public workboard, store and workview API on real private
// directories under the scratch root given as the first argument. Faults come
// from the store's own publication cut points, from damaged bytes written to
// the image, from planted stage names and from a failing allocator. Keys are
// synthetic. Nothing here uses the network, a provider or user state.
package main

import "base:runtime"
import libc "core:c"
import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"
import view "../../../odin/workview"

root: string
cases: int
passes: int

check :: proc(ok: bool, name: string, loc := #caller_location) {
	passes += 1
	if !ok {
		fmt.eprintln("workhandover publication failed:", name, "line", loc.line)
		os.exit(1)
	}
}

expect :: proc(r: wb.Result, want: wb.Reason, name: string, loc := #caller_location) {
	passes += 1
	if r.reason != want {
		fmt.eprintln("workhandover publication failed:", name, "got", r.reason, "want", want, "line", loc.line)
		os.exit(1)
	}
}

// ---- files -----------------------------------------------------------------

fresh_dir :: proc(name: string) -> i32 {
	cases += 1
	path := fmt.ctprintf("%s/%s", root, name)
	check(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open dir")
	return fd
}

dir_path :: proc(name: string) -> string {
	return fmt.tprintf("%s/%s", root, name)
}

write_file :: proc(dir: i32, name: cstring, data: []u8, mode: u16) {
	fd := i32(posix.openat(posix.FD(dir), name, {.CREAT, .TRUNC, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	check(fd >= 0, "write open")
	if len(data) > 0 {
		n := posix.write(posix.FD(fd), raw_data(data), libc.size_t(len(data)))
		check(int(n) == len(data), "write")
	}
	check(posix.fchmod(posix.FD(fd), transmute(posix.mode_t)mode) == .OK, "chmod")
	posix.close(posix.FD(fd))
}

write_sized :: proc(dir: i32, name: cstring, size: int) {
	fd := i32(posix.openat(posix.FD(dir), name, {.CREAT, .TRUNC, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	check(fd >= 0, "sized open")
	check(posix.ftruncate(posix.FD(fd), posix.off_t(size)) == .OK, "ftruncate")
	check(posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK, "sized chmod")
	posix.close(posix.FD(fd))
}

read_named :: proc(dir: i32, name: cstring) -> []u8 {
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "read open")
	defer posix.close(posix.FD(fd))
	info: posix.stat_t
	check(posix.fstat(posix.FD(fd), &info) == .OK, "fstat")
	buf := make([]u8, int(info.st_size))
	if len(buf) > 0 {
		n := posix.read(posix.FD(fd), raw_data(buf), libc.size_t(len(buf)))
		check(int(n) == len(buf), "read")
	}
	return buf
}

read_image :: proc(dir: i32) -> []u8 {
	return read_named(dir, "board.img")
}

image_is :: proc(dir: i32, want: []u8) -> bool {
	got := read_image(dir)
	defer delete(got)
	return string(got) == string(want)
}

// Last schema digit of the magic, for example '1' for NKWB0001.
schema_digit :: proc(dir: i32) -> u8 {
	image := read_image(dir)
	defer delete(image)
	return image[7]
}

// Entries that are neither the image nor an abandoned stage.
stray_entries :: proc(dir: i32) -> int {
	fd := i32(posix.openat(posix.FD(dir), ".", {.DIRECTORY, .CLOEXEC}))
	check(fd >= 0, "reopen dir")
	handle := posix.fdopendir(posix.FD(fd))
	check(handle != nil, "fdopendir")
	n := 0
	for {
		ent := posix.readdir(handle)
		if ent == nil {break}
		name := string(cstring(&ent.d_name[0]))
		if name == "." || name == ".." || name == "board.img" || strings.has_prefix(name, "board.stage.") {continue}
		n += 1
	}
	posix.closedir(handle)
	return n
}

// ---- byte helpers ----------------------------------------------------------

copy_image :: proc(src: []u8) -> []u8 {
	out := make([]u8, len(src))
	copy(out, src)
	return out
}

flipped :: proc(src: []u8, at: int) -> []u8 {
	out := copy_image(src)
	out[at] ~= 0x01
	return out
}

with_u32 :: proc(src: []u8, at: int, v: u32) -> []u8 {
	out := copy_image(src)
	for i in 0 ..< 4 {out[at + i] = u8(v >> (8 * u32(i)))}
	return out
}

with_u64 :: proc(src: []u8, at: int, v: u64) -> []u8 {
	out := copy_image(src)
	for i in 0 ..< 8 {out[at + i] = u8(v >> (8 * u64(i)))}
	return out
}

concat :: proc(parts: ..[]u8) -> []u8 {
	total := 0
	for p in parts {total += len(p)}
	out := make([]u8, total)
	at := 0
	for p in parts {
		copy(out[at:], p)
		at += len(p)
	}
	return out
}

le32 :: proc(b: []u8, at: int) -> int {
	v: u32
	for i in 0 ..< 4 {v |= u32(b[at + i]) << (8 * u32(i))}
	return int(v)
}

find_bytes :: proc(hay, needle: []u8, from, to: int) -> int {
	for i in from ..= to - len(needle) {
		if string(hay[i:i + len(needle)]) == string(needle) {return i}
	}
	return -1
}

// ---- identities and requests -----------------------------------------------

Actor :: struct {
	priv: ed25519.Private_Key,
	key:  wb.Key,
}

actor_make :: proc(seed: u8) -> Actor {
	a: Actor
	raw: [32]u8
	for i in 0 ..< 32 {raw[i] = seed + u8(i)}
	check(ed25519.private_key_set_bytes(&a.priv, raw[:]), "private key")
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.priv)
	ed25519.public_key_bytes(&pub, a.key[:])
	return a
}

NONCE :: [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}

PAYLOAD_1 := []u8{'r', 'e', 'p', 'o', 'r', 't', ' ', 'v', '1', 0, 255}
PAYLOAD_2 := []u8{'r', 'e', 'p', 'o', 'r', 't', ' ', 'v', '2', 0, 255}

Env :: struct {
	dir:      i32,
	h:        ^store.Store,
	topic:    wb.Topic_ID,
	topic_b:  wb.Topic_ID,
	task:     wb.Task_ID,
	loose:    wb.Task_ID,
	folder:   wb.Task_ID,
	child:    wb.Task_ID,
	promoted: wb.Task_ID,
	remote:   wb.Task_ID,
	owner:    Actor,
	worker:   Actor,
	review:   Actor,
	other:    Actor,
	spare:    Actor,
}

open_handle :: proc(dir: i32) -> ^store.Store {
	h, why := store.open(dir)
	check(why == .None, "open handle")
	return h
}

snap_of :: proc(h: ^store.Store) -> wb.State {
	state, why := store.snapshot(h)
	check(why == .None, "snapshot")
	return state
}

snap :: proc(e: ^Env) -> wb.State {
	return snap_of(e.h)
}

ver_of :: proc(h: ^store.Store) -> u64 {
	state := snap_of(h)
	defer wb.state_release(&state)
	return state.version
}

must_cmd :: proc(e: ^Env, cmd: wb.Command, name: string, loc := #caller_location) -> wb.Result {
	r := store.apply(e.h, ver_of(e.h), cmd)
	expect(r, .None, name, loc)
	return r
}

// A board with one Todo task to hand over and unrelated data around it: two
// topics, a folder with a secondary placement, comments with a reply, one
// promotion and one link.
rich_setup :: proc(name: string) -> Env {
	e: Env
	e.dir = fresh_dir(name)
	e.h = open_handle(e.dir)
	topic, tok := wb.topic_make("topic:handover")
	topic_b, bok := wb.topic_make("topic:unrelated")
	check(tok && bok, "topics")
	e.topic, e.topic_b = topic, topic_b
	made := must_cmd(&e, wb.Create{topic, .Task, "deliver the report", 0}, "create task")
	e.task = made.task
	must_cmd(&e, wb.Set_Status{e.task, .Todo, made.revision}, "task todo")
	e.folder = must_cmd(&e, wb.Create{topic, .Folder, "folder", 0}, "folder").task
	e.loose = must_cmd(&e, wb.Create{topic, .Task, "loose", 0}, "loose").task
	e.child = must_cmd(&e, wb.Create{topic, .Task, "child", e.folder}, "child").task
	must_cmd(&e, wb.Locate{e.loose, e.folder}, "secondary placement")
	remark := must_cmd(&e, wb.Add_Comment{e.loose, "a remark", 0}, "remark")
	must_cmd(&e, wb.Add_Comment{e.loose, "a reply", remark.comment}, "reply")
	e.promoted = must_cmd(&e, wb.Promote{topic, e.loose, remark.comment}, "promotion").task
	must_cmd(&e, wb.Add_Link{topic, e.loose, e.child}, "link")
	e.remote = must_cmd(&e, wb.Create{topic_b, .Task, "keep me", 0}, "other topic").task
	e.owner, e.worker, e.review, e.other, e.spare = actor_make(10), actor_make(50), actor_make(90), actor_make(130), actor_make(170)
	return e
}

restart :: proc(e: ^Env) {
	store.close(e.h)
	e.h = open_handle(e.dir)
}

finish :: proc(e: ^Env) {
	store.close(e.h)
	posix.close(posix.FD(e.dir))
}

prepare :: proc(e: ^Env, who: ^Actor, action: wb.Action) -> wb.Request {
	state := snap(e)
	defer wb.state_release(&state)
	dev, ino := store.identity(e.h)
	req: wb.Request
	req.action, req.topic, req.task, req.actor = action, e.topic, e.task, who.key
	req.nonce = NONCE
	req.device, req.inode, req.version = dev, ino, state.version
	ti := wb.find_task(&state, e.task)
	check(ti >= 0, "task")
	req.revision = state.tasks[ti].revision
	req.content = wb.task_content(&state.tasks[ti])
	mi := wb.managed_index(&state.handover, e.task)
	if mi >= 0 {
		m := state.handover.tasks[mi]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
		if action == .Reject || action == .Accept {req.ref = m.delivery}
		if action == .Retry {req.ref_seq = m.finding}
	}
	return req
}

sign :: proc(who: ^Actor, req: ^wb.Request) -> wb.Signature {
	canon := wb.request_canonical(req)
	defer delete(canon)
	sig: wb.Signature
	ed25519.sign(&who.priv, canon, sig[:])
	return sig
}

step :: proc(e: ^Env, who: ^Actor, action: wb.Action, worker, reviewer: ^Actor, payload: []u8 = nil, finding: string = "") -> wb.Result {
	req := prepare(e, who, action)
	if worker != nil {req.worker = worker.key}
	if reviewer != nil {req.reviewer = reviewer.key}
	req.payload, req.finding = payload, finding
	signed := req
	return store.handover_apply(e.h, req.version, signed, sign(who, &signed))
}

// The request that the cut sweeps submit. `later` hands over a delivery on an
// already managed task, otherwise it is the first assignment that upgrades the
// image.
cut_request :: proc(e: ^Env, later: bool) -> (wb.Request, wb.Signature) {
	if later {
		req := prepare(e, &e.worker, .Deliver)
		req.payload = PAYLOAD_1
		return req, sign(&e.worker, &req)
	}
	req := prepare(e, &e.owner, .Assign)
	req.worker, req.reviewer = e.worker.key, e.review.key
	return req, sign(&e.owner, &req)
}

// ---- comparisons -----------------------------------------------------------

same_slice :: proc(a, b: []$T) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {return false}
	}
	return true
}

// Every board row and counter equal, except the one task named by `skip`.
states_same :: proc(a, b: ^wb.State, skip: wb.Task_ID) -> bool {
	if a.next_task != b.next_task || a.next_comment != b.next_comment || a.next_link != b.next_link {return false}
	if !same_slice(a.topics[:], b.topics[:]) || !same_slice(a.comments[:], b.comments[:]) || !same_slice(a.links[:], b.links[:]) {return false}
	if len(a.tasks) != len(b.tasks) {return false}
	for i in 0 ..< len(a.tasks) {
		if a.tasks[i].id == skip && b.tasks[i].id == skip {continue}
		if a.tasks[i] != b.tasks[i] {return false}
	}
	return true
}

handover_same :: proc(a, b: ^wb.State) -> bool {
	ha, hb := &a.handover, &b.handover
	if ha.bound != hb.bound || ha.nonce != hb.nonce || ha.device != hb.device || ha.inode != hb.inode || ha.next_attempt != hb.next_attempt {return false}
	if len(ha.log) != len(hb.log) || len(ha.tasks) != len(hb.tasks) {return false}
	for i in 0 ..< len(ha.log) {
		if ha.log[i].id != hb.log[i].id || ha.log[i].sig != hb.log[i].sig {return false}
		if string(ha.log[i].req.payload) != string(hb.log[i].req.payload) || ha.log[i].req.finding != hb.log[i].req.finding {return false}
	}
	return same_slice(ha.tasks[:], hb.tasks[:])
}

// The operator and work list projections over every topic and task.
views_same :: proc(a, b: ^wb.State) -> bool {
	if !same_slice(a.topics[:], b.topics[:]) {return false}
	for topic in a.topics {
		for kind in ([]view.Query_Kind{.List, .Lanes}) {
			va := view.project(a, view.Query{kind = kind, topic = topic})
			vb := view.project(b, view.Query{kind = kind, topic = topic})
			same := va.status == vb.status && va.version == vb.version && va.items == vb.items && va.counts == vb.counts && va.anchor == vb.anchor && same_slice(va.rows, vb.rows)
			view.view_release(&va)
			view.view_release(&vb)
			if !same {return false}
		}
	}
	for t in a.tasks {
		if t.kind == .Topic {continue}
		va := view.project(a, view.Query{kind = .Detail, topic = t.topic, task = t.id})
		vb := view.project(b, view.Query{kind = .Detail, topic = t.topic, task = t.id})
		same := va.status == vb.status && va.detail.row == vb.detail.row && va.detail.suppressed == vb.detail.suppressed
		same = same && same_slice(va.detail.placements, vb.detail.placements) && same_slice(va.detail.ancestors, vb.detail.ancestors)
		same = same && same_slice(va.detail.comments, vb.detail.comments) && same_slice(va.detail.incoming, vb.detail.incoming) && same_slice(va.detail.outgoing, vb.detail.outgoing)
		view.view_release(&va)
		view.view_release(&vb)
		if !same {return false}
	}
	return true
}

// ---- publication cut sweeps ------------------------------------------------

// Interrupt the upgrade (`later` false) and a later edit (`later` true) at
// every publication boundary. Boundaries one to four leave the old image. Five
// to seven are a lost acknowledgement, because the rename happened.
case_cuts :: proc(later: bool) {
	for cut in 1 ..= store.CUT_POINTS {
		name := fmt.tprintf("cut-%s-%d", later ? "later" : "upgrade", cut)
		e := rich_setup(name)
		if later {expect(step(&e, &e.owner, .Assign, &e.worker, &e.review), .None, "assign before cut")}
		before := read_image(e.dir)
		old := snap(&e)
		ver := old.version
		req, sig := cut_request(&e, later)
		e.h.cut = cut
		r := store.handover_apply(e.h, ver, req, sig)
		e.h.cut = 0
		if cut <= 4 {
			expect(r, .IO, "prepublish cut")
			check(!r.changed && r.version == ver, "prepublish result keeps the version")
			check(image_is(e.dir, before), "old image after prepublish cut")
			want_digit: u8 = '1'
			if later {want_digit = '2'}
			check(before[7] == want_digit, "schema unchanged by prepublish cut")
			// A fresh reader sees the complete old image.
			fresh := open_handle(e.dir)
			seen := snap_of(fresh)
			check(seen.version == ver && states_same(&old, &seen, 0) && handover_same(&old, &seen), "reopened state equals old state")
			wb.state_release(&seen)
			store.close(fresh)
			// The handle stays usable and the same signed request now commits once.
			expect(store.handover_apply(e.h, ver, req, sig), .None, "same request after prepublish cut")
		} else {
			expect(r, .Indeterminate, "postrename cut")
			check(r.changed, "indeterminate result reports a possible change")
			// The handle refuses every edit until the caller reloads.
			expect(store.handover_apply(e.h, ver, req, sig), .Indeterminate, "handover edit before reload")
			expect(store.apply(e.h, ver, wb.Add_Comment{e.loose, "blocked", 0}), .Indeterminate, "ordinary edit before reload")
			// A fresh reader sees exactly one complete new image.
			fresh := open_handle(e.dir)
			seen := snap_of(fresh)
			check(seen.version == ver + 1 && len(seen.handover.log) == len(old.handover.log) + 1, "new image after postrename cut")
			check(seen.handover.bound && states_same(&old, &seen, e.task), "unrelated rows survive the cut")
			ti, oi := wb.find_task(&seen, e.task), wb.find_task(&old, e.task)
			check(seen.tasks[ti].revision == old.tasks[oi].revision + 1 && seen.tasks[ti].edit_version == ver + 1, "revision and edit version advance once")
			wb.state_release(&seen)
			store.close(fresh)
			// Reconcile on the original handle. The lost acknowledgement is never
			// blindly retried: the signed request is now stale and adds nothing.
			reloaded := snap(&e)
			check(reloaded.version == ver + 1, "reload sees the new image")
			wb.state_release(&reloaded)
			expect(store.handover_apply(e.h, ver, req, sig), .Stale_Version, "lost acknowledgement is not replayed")
			again := snap(&e)
			check(len(again.handover.log) == len(old.handover.log) + 1, "history gained one record")
			wb.state_release(&again)
		}
		// Continue the handover from the committed state through fresh handles.
		restart(&e)
		if later {
			expect(step(&e, &e.review, .Accept, nil, nil), .None, "accept after cut")
		} else {
			expect(step(&e, &e.worker, .Deliver, nil, nil, PAYLOAD_1), .None, "deliver after cut")
		}
		restart(&e)
		done := snap(&e)
		check(len(done.handover.log) == len(old.handover.log) + 2 && done.handover.bound, "two records after the sweep")
		check(states_same(&old, &done, e.task), "unrelated rows after the whole sweep")
		wb.state_release(&done)
		check(stray_entries(e.dir) == 0, "only the image and abandoned stages remain")
		wb.state_release(&old)
		delete(before)
		finish(&e)
	}
}

// The stage numbers of one write: 1, 2, 3 and so on.
stage_count: u64

counted_stage :: proc "contextless" () -> u64 {
	stage_count += 1
	return stage_count
}

// Stage names that already exist are never adopted, followed or overwritten. With
// counted numbers the planted names are the ones the write tries. With the
// system's own numbers leftovers of an earlier process take no attempt away.
case_stages :: proc() {
	Row :: struct {
		planted: int,
		counted: bool,
		want:    wb.Reason,
		tries:   u64, // names asked for, counted rows only
	}
	JUNK := []u8{'j', 'u', 'n', 'k'}
	for row in ([]Row{{0, true, .None, 1}, {3, true, .None, 4}, {15, true, .None, 16}, {16, true, .Busy, 16}, {16, false, .None, 0}}) {
		planted := row.planted
		name := fmt.tprintf("stage-%d-%v", planted, row.counted)
		e := rich_setup(name)
		restart(&e)
		before := read_image(e.dir)
		old := snap(&e)
		ver := old.version
		req, sig := cut_request(&e, false)
		for seq in 1 ..= planted {
			stage := fmt.ctprintf("board.stage.%d.%d", ver + 1, seq)
			if seq == 1 {
				check(posix.symlink("nowhere", fmt.ctprintf("%s/%s", dir_path(name), stage)) == .OK, "plant symlink")
			} else {
				write_file(e.dir, stage, JUNK, 0o600)
			}
		}
		stage_count = 0
		if row.counted {e.h.stage_number = counted_stage}
		r := store.handover_apply(e.h, ver, req, sig)
		e.h.stage_number = nil
		check(stage_count == row.tries, "names asked for")
		if row.want == .None {
			expect(r, .None, "free stage name found")
			after := snap(&e)
			check(after.version == ver + 1 && after.handover.bound, "published beside planted stages")
			wb.state_release(&after)
		} else {
			expect(r, .Busy, "every stage name taken")
			check(!r.changed && r.version == ver && image_is(e.dir, before), "busy leaves the old image")
		}
		for seq in 1 ..= planted {
			stage := fmt.ctprintf("board.stage.%d.%d", ver + 1, seq)
			if seq == 1 {
				info: posix.stat_t
				check(posix.fstatat(posix.FD(e.dir), stage, &info, {.SYMLINK_NOFOLLOW}) == .OK && posix.S_ISLNK(info.st_mode), "planted symlink kept")
			} else {
				kept := read_named(e.dir, stage)
				check(string(kept) == string(JUNK), "planted stage kept")
				delete(kept)
			}
		}
		wb.state_release(&old)
		delete(before)
		finish(&e)
	}
}

// ---- damaged bytes ---------------------------------------------------------

Damage :: struct {
	e:        ^Env,
	original: []u8,
	acc:      wb.Request,
	acc_sig:  wb.Signature,
}

refusal_ok :: proc(r: wb.Reason) -> bool {
	return r == .Corrupt || r == .Foreign_Store
}

// Reason that a fresh handle reports for the given bytes. The image is left
// in place for the caller.
reason_for :: proc(dir: i32, bytes: []u8) -> wb.Reason {
	write_file(dir, "board.img", bytes, 0o600)
	h := open_handle(dir)
	defer store.close(h)
	state, why := store.snapshot(h)
	if why == .None {wb.state_release(&state)}
	return why
}

// One damaged image must be refused on every path, take no edit and stay
// exactly as damaged. The original bytes are restored afterwards.
damage :: proc(d: ^Damage, name: string, bytes: []u8, loc := #caller_location) {
	defer delete(bytes)
	write_file(d.e.dir, "board.img", bytes, 0o600)
	h := open_handle(d.e.dir)
	state, why := store.snapshot(h)
	if why == .None {wb.state_release(&state)}
	check(refusal_ok(why), name, loc)
	r := store.handover_apply(h, d.acc.version, d.acc, d.acc_sig)
	check(refusal_ok(r.reason), name, loc)
	r = store.apply(h, d.acc.version, wb.Add_Comment{d.e.loose, "no", 0})
	check(refusal_ok(r.reason), name, loc)
	rep := store.read(h, store.List_Query{nil, nil})
	check(refusal_ok(rep.reason), name, loc)
	store.reply_release(&rep)
	store.close(h)
	check(image_is(d.e.dir, bytes), name, loc)
	write_file(d.e.dir, "board.img", d.original, 0o600)
}

// A refusal that must not allocate for a hostile size. Takes the bytes.
bounded_refusal :: proc(dir: i32, name: string, bytes: []u8, loc := #caller_location) {
	defer delete(bytes)
	write_file(dir, "board.img", bytes, 0o600)
	h := open_handle(dir)
	defer store.close(h)
	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	state, why := store.snapshot(h, mem.tracking_allocator(&tr))
	if why == .None {wb.state_release(&state)}
	check(why == .Corrupt, name, loc)
	check(tr.current_memory_allocated == 0 && len(tr.bad_free_array) == 0, name, loc)
	check(tr.peak_memory_allocated <= i64(len(bytes)) + 16384, name, loc)
}

case_damage :: proc() {
	e := rich_setup("damage")
	defer finish(&e)
	expect(step(&e, &e.owner, .Assign, &e.worker, &e.review), .None, "assign")
	expect(step(&e, &e.worker, .Deliver, nil, nil, PAYLOAD_1), .None, "deliver one")
	expect(step(&e, &e.review, .Reject, nil, nil, nil, "needs the second table"), .None, "reject")
	expect(step(&e, &e.worker, .Retry, nil, nil), .None, "retry")
	expect(step(&e, &e.worker, .Deliver, nil, nil, PAYLOAD_2), .None, "deliver two")
	image := read_image(e.dir)
	defer delete(image)
	state := snap(&e)
	defer wb.state_release(&state)
	check(len(state.handover.log) == 5, "five records")
	base := store.encoded_size(&state)

	// Locate every record in the managed extension.
	starts, ends: [5]int
	at := base + 16 + 8 + 8 + 4
	for i in 0 ..< 5 {
		starts[i] = at
		at += 4 + le32(image, at) + 64
		ends[i] = at
	}
	check(at == len(image), "extension layout")

	d := Damage{e = &e, original = image}
	d.acc = prepare(&e, &e.review, .Accept)
	d.acc_sig = sign(&e.review, &d.acc)

	// Separate damage kinds: nonce, identity, count, length, signature, history.
	damage(&d, "magic", flipped(image, 0))
	damage(&d, "magic version", flipped(image, 7))
	damage(&d, "nonce", flipped(image, base))
	damage(&d, "device", flipped(image, base + 16))
	damage(&d, "inode", flipped(image, base + 24))
	damage(&d, "count one fewer", with_u32(image, base + 32, 4))
	damage(&d, "count one more", with_u32(image, base + 32, 6))
	damage(&d, "count zero", with_u32(image, base + 32, 0))
	damage(&d, "count over history cap", with_u32(image, base + 32, wb.MAX_HISTORY + 1))
	damage(&d, "length one more", with_u32(image, starts[0], u32(le32(image, starts[0])) + 1))
	damage(&d, "length one fewer", with_u32(image, starts[0], u32(le32(image, starts[0])) - 1))
	damage(&d, "length zero", with_u32(image, starts[3], 0))
	damage(&d, "first signature", flipped(image, ends[0] - 64))
	damage(&d, "last signature", flipped(image, len(image) - 1))
	damage(&d, "request field", flipped(image, starts[2] + 4 + 10))

	// History: a changed link, a reordered pair, a dropped record, a repeat.
	delivery := state.handover.log[1].id
	link := find_bytes(image, delivery[:], starts[2], ends[2])
	check(link >= 0, "reject names the delivery")
	damage(&d, "history link", flipped(image, link))
	damage(&d, "history reorder", concat(image[:starts[1]], image[starts[2]:ends[2]], image[starts[1]:ends[1]], image[starts[3]:]))
	dropped := concat(image[:starts[2]], image[ends[2]:])
	damage(&d, "history dropped", with_u32(dropped, base + 32, 4))
	delete(dropped)
	repeated := concat(image, image[starts[4]:ends[4]])
	damage(&d, "history repeated", with_u32(repeated, base + 32, 6))
	delete(repeated)
	damage(&d, "history truncated tail", with_u32(image[:starts[4]], base + 32, 4))

	// Evidence bytes and a swap between two attempts of equal length.
	one := find_bytes(image, PAYLOAD_1, starts[1], ends[1])
	two := find_bytes(image, PAYLOAD_2, starts[4], ends[4])
	check(one >= 0 && two >= 0, "payload offsets")
	damage(&d, "evidence flip", flipped(image, one))
	swapped := copy_image(image)
	copy(swapped[one:one + len(PAYLOAD_1)], PAYLOAD_2)
	copy(swapped[two:two + len(PAYLOAD_2)], PAYLOAD_1)
	damage(&d, "evidence swapped between attempts", swapped)

	// Truncation and trailing bytes.
	damage(&d, "trailing byte", concat(image, []u8{0}))
	damage(&d, "trailing record", concat(image, image[starts[4]:ends[4]]))
	for n in 0 ..< len(image) {
		check(reason_for(e.dir, image[:n]) == .Corrupt, "every truncation is corrupt")
	}
	// Every byte of the managed extension is covered by a check.
	for offset in base ..< len(image) {
		flip := flipped(image, offset)
		why := reason_for(e.dir, flip)
		delete(flip)
		if !refusal_ok(why) {
			fmt.eprintln("workhandover publication failed: unchecked extension byte", offset - base)
			os.exit(1)
		}
		passes += 1
		free_all(context.temp_allocator)
	}
	// Board rows before the extension are sampled. A flip there is refused or it
	// moves only a row that no signed record covers. That is an open item.
	accepted, sampled := 0, 0
	for offset := 0; offset < base; offset += 5 {
		flip := flipped(image, offset)
		why := reason_for(e.dir, flip)
		delete(flip)
		sampled += 1
		if why == .None {
			accepted += 1
		} else {
			check(refusal_ok(why) || why == .Corrupt, "board byte flip refusal reason")
		}
	}
	fmt.println("open: board bytes outside the signed history accepted after a flip", accepted, "of", sampled, "sampled")

	// Hostile sizes are refused before any allocation grows with them.
	bounded_refusal(e.dir, "history count huge", with_u32(image, base + 32, 0xFFFFFFFF))
	bounded_refusal(e.dir, "record length huge", with_u32(image, starts[0], 0xFFFFFFFF))
	bounded_refusal(e.dir, "record length over cap", with_u32(image, starts[0], u32(1024 + 2 * wb.MAX_TEXT + 1)))
	for count_at in ([]int{40, 44, 48, 52}) {
		bounded_refusal(e.dir, "row count huge", with_u32(image, count_at, 0xFFFFFFFF))
		bounded_refusal(e.dir, "row count over cap", with_u32(image, count_at, wb.MAX_ROWS + 1))
	}
	for counter_at in ([]int{16, 24, 32}) {
		bounded_refusal(e.dir, "zero id counter", with_u64(image, counter_at, 0))
	}

	// The healthy image restored byte for byte works and accepts once.
	write_file(e.dir, "board.img", image, 0o600)
	restart(&e)
	expect(store.handover_apply(e.h, d.acc.version, d.acc, d.acc_sig), .None, "accept on the restored image")
	restart(&e)
	closed := snap(&e)
	defer wb.state_release(&closed)
	mi := wb.managed_index(&closed.handover, e.task)
	check(mi >= 0 && closed.handover.tasks[mi].phase == .Accepted && len(closed.handover.log) == 6, "restored then accepted")
}

// ---- unsafe paths, schema and limits ---------------------------------------

case_unsafe :: proc() {
	e := rich_setup("unsafe-src")
	defer finish(&e)
	plain := read_image(e.dir)
	defer delete(plain)
	check(string(plain[:8]) == "NKWB0001", "legacy schema before enrollment")
	legacy, lwhy := store.decode(plain)
	check(lwhy == .None, "public decode reads the legacy image")
	again, ewhy := store.encode(&legacy)
	check(ewhy == .None && string(again) == string(plain), "legacy encoding is preserved")
	delete(again)
	wb.state_release(&legacy)
	must_cmd(&e, wb.Add_Comment{e.task, "legacy edit", 0}, "legacy edit")
	check(schema_digit(e.dir) == '1', "ordinary edit keeps the legacy schema")
	expect(step(&e, &e.owner, .Assign, &e.worker, &e.review), .None, "assign")
	expect(step(&e, &e.worker, .Deliver, nil, nil, PAYLOAD_1), .None, "deliver")
	managed := read_image(e.dir)
	defer delete(managed)
	check(string(managed[:8]) == "NKWB0002", "managed schema after enrollment")
	_, dwhy := store.decode(managed)
	check(dwhy == .Corrupt, "public decode refuses a managed image")
	must_cmd(&e, wb.Add_Comment{e.task, "after upgrade", 0}, "write after upgrade")
	check(schema_digit(e.dir) == '2', "ordinary edit never downgrades")

	// Wrong mode, link, directory and size.
	modes := []u16{0o644, 0o660, 0o400, 0o700}
	for mode, i in modes {
		dir := fresh_dir(fmt.tprintf("unsafe-mode-%d", i))
		write_file(dir, "board.img", managed, mode)
		check(reason_for_open(dir) == .Unsafe_Path, "unsafe file mode")
		posix.close(posix.FD(dir))
	}
	{
		dir := fresh_dir("unsafe-link")
		write_file(dir, "target", managed, 0o600)
		check(posix.symlink("target", fmt.ctprintf("%s/board.img", dir_path("unsafe-link"))) == .OK, "symlink")
		check(reason_for_open(dir) == .Unsafe_Path, "symlinked image")
		posix.close(posix.FD(dir))
	}
	{
		dir := fresh_dir("unsafe-hardlink")
		write_file(dir, "board.img", managed, 0o600)
		check(posix.link(fmt.ctprintf("%s/board.img", dir_path("unsafe-hardlink")), fmt.ctprintf("%s/other", dir_path("unsafe-hardlink"))) == .OK, "hardlink")
		check(reason_for_open(dir) == .Unsafe_Path, "multiply linked image")
		posix.close(posix.FD(dir))
	}
	{
		dir := fresh_dir("unsafe-dirimage")
		check(posix.mkdir(fmt.ctprintf("%s/board.img", dir_path("unsafe-dirimage")), transmute(posix.mode_t)u16(0o700)) == .OK, "image as directory")
		check(reason_for_open(dir) == .Unsafe_Path, "directory as image")
		posix.close(posix.FD(dir))
	}
	{
		loose := fresh_dir("unsafe-loose-dir")
		check(posix.fchmod(posix.FD(loose), transmute(posix.mode_t)u16(0o750)) == .OK, "chmod dir")
		_, why := store.open(loose)
		check(why == .Unsafe_Path, "group readable directory")
		_, why = store.open(-1)
		check(why == .Invalid, "negative descriptor")
		posix.close(posix.FD(loose))
	}
	{
		dir := fresh_dir("unsafe-oversize")
		write_sized(dir, "board.img", wb.MAX_IMAGE + 1)
		check(reason_for_open(dir) == .Corrupt, "image over the size limit")
		write_sized(dir, "board.img", 0)
		check(reason_for_open(dir) == .Corrupt, "empty image")
		posix.close(posix.FD(dir))
	}

	// Mixed schemas and a copied managed image in another directory.
	for digit in ([]u8{'0', '1', '3', '9'}) {
		other := copy_image(managed)
		other[7] = digit
		dir := fresh_dir(fmt.tprintf("schema-managed-%c", digit))
		write_file(dir, "board.img", other, 0o600)
		check(reason_for_open(dir) == .Corrupt, "managed body under another schema")
		posix.close(posix.FD(dir))
		delete(other)
	}
	for digit in ([]u8{'0', '2', '3', '9'}) {
		other := copy_image(plain)
		other[7] = digit
		dir := fresh_dir(fmt.tprintf("schema-legacy-%c", digit))
		write_file(dir, "board.img", other, 0o600)
		check(reason_for_open(dir) == .Corrupt, "legacy body under another schema")
		posix.close(posix.FD(dir))
		delete(other)
	}
	{
		copied := fresh_dir("copy-empty")
		write_file(copied, "board.img", managed, 0o600)
		check(reason_for_open(copied) == .Foreign_Store, "copy into an empty directory")
		posix.close(posix.FD(copied))
	}
	{
		// A second managed store with the same task and topic IDs and the same
		// nonce still refuses the first store's image, and nothing is written.
		twin := rich_setup("copy-twin")
		defer finish(&twin)
		expect(step(&twin, &twin.owner, .Assign, &twin.worker, &twin.review), .None, "twin assign")
		own := read_image(twin.dir)
		defer delete(own)
		write_file(twin.dir, "board.img", managed, 0o600)
		check(reason_for_open(twin.dir) == .Foreign_Store, "copy over a twin store")
		h := open_handle(twin.dir)
		req := prepare(&e, &e.worker, .Deliver)
		req.payload = PAYLOAD_2
		r := store.handover_apply(h, req.version, req, sign(&e.worker, &req))
		check(r.reason == .Foreign_Store, "edit refused on the copied image")
		store.close(h)
		check(image_is(twin.dir, managed), "copied image untouched by the refusal")
		write_file(twin.dir, "board.img", own, 0o600)
	}
}

// Reason for a read, a handover edit and an ordinary edit on one directory.
// All three must agree. Used where the image itself is the fault.
reason_for_open :: proc(dir: i32) -> wb.Reason {
	h, why := store.open(dir)
	if why != .None {return why}
	defer store.close(h)
	state, swhy := store.snapshot(h)
	if swhy == .None {wb.state_release(&state)}
	hr := store.handover_apply(h, 0, wb.Request{}, wb.Signature{})
	ar := store.apply(h, 0, wb.Register_Topic{wb.Topic_ID{}})
	rep := store.read(h, store.List_Query{nil, nil})
	defer store.reply_release(&rep)
	if hr.reason != swhy || ar.reason != swhy || rep.reason != swhy {return .Invalid}
	return swhy
}

case_limits :: proc() {
	e := rich_setup("limits")
	defer finish(&e)
	expect(step(&e, &e.owner, .Assign, &e.worker, &e.review), .None, "assign")
	long := make([]u8, wb.MAX_TEXT + 1)
	defer delete(long)
	for i in 0 ..< len(long) {long[i] = 'x'}
	before := read_image(e.dir)
	expect(step(&e, &e.worker, .Deliver, nil, nil, long), .Invalid_Text, "evidence over the limit")
	check(image_is(e.dir, before), "oversize evidence changes nothing")
	delete(before)
	expect(step(&e, &e.worker, .Deliver, nil, nil, long[:wb.MAX_TEXT]), .None, "evidence at the limit")
	before = read_image(e.dir)
	text := string(long)
	expect(step(&e, &e.review, .Reject, nil, nil, nil, text), .Invalid_Text, "finding over the limit")
	check(image_is(e.dir, before), "oversize finding changes nothing")
	delete(before)
	expect(step(&e, &e.review, .Reject, nil, nil, nil, text[:wb.MAX_TEXT]), .None, "finding at the limit")
	restart(&e)
	state := snap(&e)
	check(len(state.handover.log) == 3, "limits round trip")
	wb.state_release(&state)

	// A board at its version limit refuses with Overflow and writes nothing.
	image := read_image(e.dir)
	defer delete(image)
	capped := with_u64(image, 8, max(u64))
	defer delete(capped)
	write_file(e.dir, "board.img", capped, 0o600)
	h := open_handle(e.dir)
	expect(store.handover_apply(h, max(u64), wb.Request{}, wb.Signature{}), .Overflow, "handover at the version limit")
	expect(store.apply(h, max(u64), wb.Create{e.topic, .Task, "more", 0}), .Overflow, "ordinary edit at the version limit")
	store.close(h)
	check(image_is(e.dir, capped), "version limit changes nothing")
}

// ---- ordinary writes after the upgrade -------------------------------------

// A twin board takes the same ordinary status edit instead of the signed
// assignment. Every later ordinary write must then give the same result,
// image rows, graph reads, operator rows and work list rows on both boards.
case_ordinary :: proc() {
	w := rich_setup("ordinary-managed")
	defer finish(&w)
	t := rich_setup("ordinary-twin")
	defer finish(&t)
	check(w.task == t.task && w.loose == t.loose && w.remote == t.remote, "twin IDs agree")
	first := snap(&w)
	ti := wb.find_task(&first, w.task)
	rev0, ver0 := first.tasks[ti].revision, first.version
	wb.state_release(&first)
	expect(step(&w, &w.owner, .Assign, &w.worker, &w.review), .None, "assign")
	expect(store.apply(t.h, ver0, wb.Set_Status{t.task, .In_Progress, rev0}), .None, "twin status")
	{
		a, b := snap(&w), snap(&t)
		defer wb.state_release(&a)
		defer wb.state_release(&b)
		wi := wb.find_task(&a, w.task)
		check(a.tasks[wi].revision == rev0 + 1 && a.tasks[wi].edit_version == ver0 + 1, "assignment advances revision and edit version once")
		check(a.version == b.version && states_same(&a, &b, 0), "the upgrade changes the task like an ordinary edit")
		check(views_same(&a, &b), "reads after the upgrade")
	}
	cmds := [?]wb.Command {
		wb.Add_Comment{w.task, "after upgrade", 0},
		wb.Retitle{w.loose, "renamed loose"},
		wb.Create{w.topic, .Task, "new child", w.folder},
		wb.Create{w.topic_b, .Task, "second remote", 0},
		wb.Add_Link{w.topic, w.task, w.child},
		wb.Set_Status{w.remote, .Todo, 0},
	}
	for cmd in cmds {
		rw := store.apply(w.h, ver_of(w.h), cmd)
		rt := store.apply(t.h, ver_of(t.h), cmd)
		check(rw.reason == .None && rt.reason == .None, "ordinary write after upgrade")
		check(rw.version == rt.version && rw.task == rt.task && rw.comment == rt.comment && rw.link == rt.link && rw.revision == rt.revision, "same ordinary result")
		restart(&w)
		restart(&t)
		a, b := snap(&w), snap(&t)
		check(a.version == b.version && states_same(&a, &b, 0), "same rows after an ordinary write")
		check(views_same(&a, &b), "same reads after an ordinary write")
		check(a.handover.bound && len(a.handover.log) == 1, "extension kept by the old command")
		wb.state_release(&a)
		wb.state_release(&b)
	}
	check(schema_digit(w.dir) == '2', "still managed")
	// Generic edits of the managed task are refused and change nothing.
	image := read_image(w.dir)
	defer delete(image)
	state := snap(&w)
	rev := state.tasks[wb.find_task(&state, w.task)].revision
	ver := state.version
	wb.state_release(&state)
	expect(store.apply(w.h, ver, wb.Retitle{w.task, "other"}), .Managed_Task, "generic retitle")
	expect(store.apply(w.h, ver, wb.Move{w.task, w.folder}), .Managed_Task, "generic move")
	expect(store.apply(w.h, ver, wb.Locate{w.task, w.folder}), .Managed_Task, "generic locate")
	expect(store.apply(w.h, ver, wb.Unlocate{w.task, w.folder}), .Managed_Task, "generic unlocate")
	expect(store.apply(w.h, ver, wb.Set_Status{w.task, .Done, rev}), .Managed_Task, "generic status")
	check(image_is(w.dir, image), "generic edits change nothing")
	// The handover continues over the ordinary writes with fresh fences.
	expect(step(&w, &w.worker, .Deliver, nil, nil, PAYLOAD_1), .None, "deliver after ordinary writes")
	expect(step(&w, &w.review, .Accept, nil, nil), .None, "accept after ordinary writes")
}

// ---- allocation failure ----------------------------------------------------

Fail_State :: struct {
	backing: mem.Allocator,
	limit:   int,
	count:   int,
}

fail_alloc :: proc(allocator_data: rawptr, mode: mem.Allocator_Mode, old_size: int, alignment: int, old_memory: rawptr, new_size: int, location: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	fs := cast(^Fail_State)allocator_data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		fs.count += 1
		if fs.count > fs.limit {return nil, .Out_Of_Memory}
	}
	return fs.backing.procedure(fs.backing.data, mode, old_size, alignment, old_memory, new_size, location)
}

// Allow the first `limit` allocations. Every smaller limit must fail cleanly.
snapshot_sweep :: proc(e: ^Env, failing: mem.Allocator, fs: ^Fail_State) {
	first_ok := -1
	for limit in 0 ..< 4096 {
		fs.limit, fs.count = limit, 0
		state, why := store.snapshot(e.h, failing)
		if why == .None {
			wb.state_release(&state)
			first_ok = limit
			break
		}
		check(why == .Out_Of_Memory, "snapshot allocation failure reason")
	}
	check(first_ok > 0, "snapshot succeeds once allocations are allowed")
	for limit in 0 ..< 4096 {
		fs.limit, fs.count = limit, 0
		rep := store.read(e.h, store.Lanes_Query{e.topic}, failing)
		done := rep.reason == .None
		check(done || rep.reason == .Out_Of_Memory, "read allocation failure reason")
		store.reply_release(&rep)
		if done {break}
	}
}

edit_sweep :: proc(e: ^Env, failing: mem.Allocator, fs: ^Fail_State, req: wb.Request, sig: wb.Signature, name: string) {
	before := read_image(e.dir)
	defer delete(before)
	first_ok := -1
	for limit in 0 ..< 4096 {
		fs.limit, fs.count = limit, 0
		r := store.handover_apply(e.h, req.version, req, sig, failing)
		if r.reason == .None {
			first_ok = limit
			break
		}
		check(r.reason == .Out_Of_Memory, name)
		check(!r.changed, name)
		check(image_is(e.dir, before), name)
	}
	check(first_ok > 0, name)
}

case_alloc :: proc() {
	e := rich_setup("alloc")
	defer finish(&e)
	fs := Fail_State {
		backing = context.allocator,
	}
	failing := mem.Allocator {
		data      = &fs,
		procedure = fail_alloc,
	}
	_, why := store.open(e.dir, failing)
	check(why == .Out_Of_Memory, "open under allocation failure")
	snapshot_sweep(&e, failing, &fs)
	// The whole handover runs with a sweep before every step.
	Move_Step :: struct {
		who:      ^Actor,
		action:   wb.Action,
		assign:   bool,
		payload:  []u8,
		finding:  string,
		reassign: bool,
	}
	steps := [?]Move_Step {
		{who = &e.owner, action = .Assign, assign = true},
		{who = &e.worker, action = .Deliver, payload = PAYLOAD_1},
		{who = &e.review, action = .Reject, finding = "needs more"},
		{who = &e.worker, action = .Retry},
		{who = &e.worker, action = .Deliver, payload = PAYLOAD_2},
		{who = &e.owner, action = .Supersede, reassign = true},
		{who = &e.other, action = .Deliver, payload = PAYLOAD_1},
		{who = &e.spare, action = .Accept},
		{who = &e.owner, action = .Reopen, reassign = true},
	}
	for s, i in steps {
		req := prepare(&e, s.who, s.action)
		if s.assign {req.worker, req.reviewer = e.worker.key, e.review.key}
		if s.reassign {
			// Supersession and reopen name a fresh worker and reviewer pair.
			req.worker, req.reviewer = e.other.key, e.spare.key
			if s.action == .Reopen {req.worker, req.reviewer = e.worker.key, e.review.key}
		}
		req.payload, req.finding = s.payload, s.finding
		sig := sign(s.who, &req)
		edit_sweep(&e, failing, &fs, req, sig, fmt.tprintf("allocation sweep step %d", i))
		restart(&e)
		if i % 4 == 0 {snapshot_sweep(&e, failing, &fs)}
		after := snap(&e)
		check(after.version == req.version + 1 && len(after.handover.log) == i + 1, "committed once")
		wb.state_release(&after)
	}
	// An ordinary write on the managed board fails and succeeds the same way.
	before := read_image(e.dir)
	defer delete(before)
	first_ok := -1
	for limit in 0 ..< 4096 {
		fs.limit, fs.count = limit, 0
		r := store.apply(e.h, ver_of(e.h), wb.Add_Comment{e.loose, "late note", 0}, failing)
		if r.reason == .None {
			first_ok = limit
			break
		}
		check(r.reason == .Out_Of_Memory && image_is(e.dir, before), "ordinary write allocation failure")
	}
	check(first_ok > 0, "ordinary write succeeds once allocations are allowed")
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: publication <private scratch directory>")
		os.exit(2)
	}
	root = os.args[1]
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	context.allocator = mem.tracking_allocator(&tracking)

	case_cuts(false)
	case_cuts(true)
	case_stages()
	case_damage()
	case_unsafe()
	case_limits()
	case_ordinary()
	case_alloc()

	leaks, bad := len(tracking.allocation_map), len(tracking.bad_free_array)
	for _, leak in tracking.allocation_map {
		fmt.eprintln("leak", leak.size, "bytes at", leak.location)
	}
	check(leaks == 0 && bad == 0, "leaks or bad frees")
	fmt.println("workhandover publication ok cases", cases, "checks", passes)
}
