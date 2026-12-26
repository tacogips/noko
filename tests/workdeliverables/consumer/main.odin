// Public API consumer of the local work deliverables in a separate package.
// Every case uses real private directories under the scratch root given as the
// first argument, a real signed handover history with synthetic keys, fresh
// handles after each step and the real SQLite store. The run ends with a leak
// check of every allocation made through the tracking allocator. Nothing here
// uses the network, a provider or user state.
package main

import libc "core:c"
import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import wb "../../../odin/workboard"
import wbs "../../../odin/workboard/store"
import wd "../../../odin/workdeliverables"
import wds "../../../odin/workdeliverables/store"

root: string
passes: int

check :: proc(ok: bool, name: string, loc := #caller_location) {
	passes += 1
	if !ok {
		fmt.eprintln("workdeliverables consumer failed:", name, "line", loc.line)
		os.exit(1)
	}
}

want :: proc(got, expected: wd.Reason, name: string, loc := #caller_location) {
	passes += 1
	if got != expected {
		fmt.eprintln("workdeliverables consumer failed:", name, "got", got, "want", expected, "line", loc.line)
		os.exit(1)
	}
}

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
PAYLOAD := []u8{'r', 'e', 'p', 'o', 'r', 't', ' ', 'v', '1', 0, 255}
SAME_SIZE := []u8{'r', 'e', 'p', 'o', 'r', 't', ' ', 'v', '2', 0, 255}

Env :: struct {
	name:   string,
	dir:    i32,
	board:  ^wbs.Store,
	store:  ^wds.Handle,
	topic:  wb.Topic_ID,
	task:   wb.Task_ID,
	owner:  Actor,
	worker: Actor,
	review: Actor,
	other:  Actor,
	spare:  Actor,
}

fresh_dir :: proc(name: string) -> i32 {
	path := fmt.ctprintf("%s/%s", root, name)
	check(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open dir")
	return fd
}

reopen_store :: proc(e: ^Env) {
	if e.store != nil {wds.close(e.store)}
	h, why := wds.open(e.dir)
	want(why, .None, "open deliverable store")
	e.store = h
}

// Fresh board with one Todo task assigned to a worker and a reviewer.
setup :: proc(name: string) -> Env {
	e: Env
	e.name = name
	e.dir = fresh_dir(name)
	b, why := wbs.open(e.dir)
	check(why == .None, "open board")
	e.board = b
	topic, tok := wb.topic_make("topic:deliver")
	check(tok, "topic")
	e.topic = topic
	r := wbs.apply(e.board, 0, wb.Create{topic, .Task, "ship the report", 0})
	check(r.reason == .None, "create")
	e.task = r.task
	r = wbs.apply(e.board, r.version, wb.Set_Status{e.task, .Todo, r.revision})
	check(r.reason == .None, "todo")
	e.owner, e.worker, e.review, e.other, e.spare = actor_make(10), actor_make(50), actor_make(90), actor_make(130), actor_make(170)
	reopen_store(&e)
	return e
}

finish :: proc(e: ^Env) {
	wds.close(e.store)
	wbs.close(e.board)
	posix.close(posix.FD(e.dir))
}

prepare :: proc(e: ^Env, who: ^Actor, action: wb.Action) -> wb.Request {
	st, why := wbs.snapshot(e.board)
	check(why == .None, "snapshot")
	defer wb.state_release(&st)
	dev, ino := wbs.identity(e.board)
	req: wb.Request
	req.action, req.topic, req.task, req.actor = action, e.topic, e.task, who.key
	req.nonce = NONCE
	req.device, req.inode, req.version = dev, ino, st.version
	ti := wb.find_task(&st, e.task)
	req.revision = st.tasks[ti].revision
	req.content = wb.task_content(&st.tasks[ti])
	if mi := wb.managed_index(&st.handover, e.task); mi >= 0 {
		m := st.handover.tasks[mi]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
		if action == .Reject || action == .Accept {req.ref = m.delivery}
		if action == .Retry {req.ref_seq = m.finding}
	}
	return req
}

step :: proc(e: ^Env, who: ^Actor, action: wb.Action, worker, reviewer: ^Actor, payload: []u8 = nil) {
	req := prepare(e, who, action)
	if worker != nil {req.worker = worker.key}
	if reviewer != nil {req.reviewer = reviewer.key}
	req.payload = payload
	canon := wb.request_canonical(&req)
	defer delete(canon)
	sig: wb.Signature
	ed25519.sign(&who.priv, canon, sig[:])
	r := wbs.handover_apply(e.board, req.version, req, sig)
	check(r.reason == .None, "signed step")
}

assign_and_deliver :: proc(e: ^Env) {
	step(e, &e.owner, .Assign, &e.worker, &e.review)
	step(e, &e.worker, .Deliver, nil, nil, PAYLOAD)
}

accept :: proc(e: ^Env) {
	step(e, &e.review, .Accept, nil, nil)
}

fence_of :: proc(e: ^Env) -> wd.Fence {
	st, why := wbs.snapshot(e.board)
	check(why == .None, "fence snapshot")
	defer wb.state_release(&st)
	ti := wb.find_task(&st, e.task)
	mi := wb.managed_index(&st.handover, e.task)
	check(ti >= 0 && mi >= 0, "managed task")
	m := st.handover.tasks[mi]
	return wd.Fence{topic = e.topic, task = e.task, revision = st.tasks[ti].revision, generation = m.generation, attempt = m.attempt, delivery = m.delivery, accept = m.head}
}

board_version :: proc(e: ^Env) -> u64 {
	st, why := wbs.snapshot(e.board)
	check(why == .None, "version snapshot")
	defer wb.state_release(&st)
	return st.version
}

meta_for :: proc(i: int) -> []u8 {
	text := fmt.aprintf("%s%d%s", `{"kind":"localOnly","localOnly":{"kind":"scratch","path":"/p`, i, `"}}`)
	return transmute([]u8)text
}

record :: proc(e: ^Env, f: wd.Fence, i: int, payload: []u8 = nil, expected: u64 = max(u64)) -> wds.Record_Result {
	meta := meta_for(i)
	defer delete(meta)
	exp := expected == max(u64) ? board_version(e) : expected
	return wds.record(e.store, wds.Record_Request{fence = f, expected_version = exp, meta = meta, payload = payload == nil ? PAYLOAD : payload})
}

list_all :: proc(e: ^Env, f: wd.Fence) -> (items: [dynamic]wds.Item, why: wd.Reason) {
	after: u64
	for {
		r := wds.list(e.store, wds.List_Request{fence = f, after = after, limit = 2})
		if reason := r.reason; reason != .None {
			wds.list_release(&r, context.allocator)
			return items, reason
		}
		for it in r.items {append(&items, it)}
		more := r.more
		wds.list_release(&r, context.allocator)
		if !more {break}
		after = items[len(items) - 1].seq
	}
	return items, .None
}

dir_has :: proc(e: ^Env, name: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(posix.FD(e.dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK
}

// ---- cases -------------------------------------------------------------------

case_association_gate :: proc() {
	e := setup("gate")
	defer finish(&e)
	// A pending delivery is not a confirmed parent.
	assign_and_deliver(&e)
	pending := fence_of(&e)
	want(record(&e, pending, 1).reason, .Denied, "pending parent")
	items, why := list_all(&e, pending)
	want(why, .Denied, "list of a pending parent")
	delete(items)
	accept(&e)
	f := fence_of(&e)
	// Listing creates nothing and a missing store is empty.
	items, why = list_all(&e, f)
	want(why, .None, "empty list")
	check(len(items) == 0 && !dir_has(&e, "deliverables"), "reads create nothing")
	delete(items)
	v := wds.verify(e.store, wds.Verify_Request{fence = f, id = wd.Digest{0 = 1}})
	want(v.reason, .Absent, "absent id on missing storage")
	// Stale inputs are refused and never refreshed.
	want(record(&e, f, 1, expected = board_version(&e) + 1).reason, .Stale, "stale board version")
	g := f
	g.revision += 1
	want(record(&e, g, 1).reason, .Stale, "stale revision")
	g = f
	g.attempt += 1
	want(record(&e, g, 1).reason, .Stale, "wrong attempt")
	g = f
	g.generation += 1
	want(record(&e, g, 1).reason, .Stale, "wrong generation")
	g = f
	g.delivery[0] ~= 1
	want(record(&e, g, 1).reason, .Stale, "wrong delivery")
	g = f
	g.accept[0] ~= 1
	want(record(&e, g, 1).reason, .Stale, "wrong head")
	g = f
	g.task += 7
	want(record(&e, g, 1).reason, .Absent, "wrong task")
	g = f
	g.topic, _ = wb.topic_make("topic:elsewhere")
	want(record(&e, g, 1).reason, .Denied, "wrong topic")
	check(!dir_has(&e, "deliverables"), "refusals create nothing")
	// Equal metadata with other bytes of the same size fails.
	want(record(&e, f, 1, SAME_SIZE).reason, .Invalid, "same size substitution")
	want(record(&e, f, 1, PAYLOAD[:5]).reason, .Invalid, "short payload")
	want(record(&e, f, 1, make([]u8, wd.MAX_PAYLOAD + 1, context.temp_allocator)).reason, .Limit, "payload cap plus one")
	bad := wds.record(e.store, wds.Record_Request{fence = f, expected_version = board_version(&e), meta = transmute([]u8)string(`{"kind":"localOnly"}`), payload = PAYLOAD})
	want(bad.reason, .Invalid, "malformed metadata")
	check(!dir_has(&e, "deliverables"), "invalid input creates nothing")
}

case_record_list_verify :: proc() {
	e := setup("flow")
	defer finish(&e)
	assign_and_deliver(&e)
	accept(&e)
	f := fence_of(&e)
	r1 := record(&e, f, 1)
	want(r1.reason, .None, "record")
	check(r1.seq == 1 && !r1.duplicate && r1.length == u64(len(PAYLOAD)) && r1.digest == wd.sha256_of(PAYLOAD), "first row")
	// Exact repeat returns the original row.
	again := record(&e, f, 1)
	want(again.reason, .None, "repeat")
	check(again.duplicate && again.id == r1.id && again.seq == 1, "repeat is the same row")
	// A different value is a different immutable row.
	r2 := record(&e, f, 2)
	r3 := record(&e, f, 3)
	check(r2.reason == .None && r3.reason == .None && r2.seq == 2 && r3.seq == 3, "ascending sequence")
	check(r1.id != r2.id && r2.id != r3.id, "distinct ids")
	// Fresh handles and paging in ascending order.
	reopen_store(&e)
	items, why := list_all(&e, f)
	want(why, .None, "list")
	check(len(items) == 3 && items[0].id == r1.id && items[1].id == r2.id && items[2].id == r3.id, "paged order")
	delete(items)
	page := wds.list(e.store, wds.List_Request{fence = f, after = 1, limit = 1})
	check(page.reason == .None && len(page.items) == 1 && page.items[0].seq == 2 && page.more && page.high == 3, "cursor page")
	wds.list_release(&page, context.allocator)
	bad := wds.list(e.store, wds.List_Request{fence = f, limit = wd.MAX_PAGE + 1})
	want(bad.reason, .Invalid, "page cap")
	// Verify and byte exact export.
	v := wds.verify(e.store, wds.Verify_Request{fence = f, id = r2.id, export = true})
	want(v.reason, .None, "verify")
	check(mem.compare(v.payload, PAYLOAD) == 0 && v.item.kind == .Local_Only && v.item.seq == 2, "export bytes")
	wds.verify_release(&v, context.allocator)
	v = wds.verify(e.store, wds.Verify_Request{fence = f, id = r2.id})
	check(v.reason == .None && v.payload == nil, "no bytes without export")
	wds.verify_release(&v, context.allocator)
	other := f
	other.revision += 1
	v = wds.verify(e.store, wds.Verify_Request{fence = other, id = r2.id})
	want(v.reason, .Stale, "verify under a stale fence")
	v = wds.verify(e.store, wds.Verify_Request{fence = f, id = wd.Digest{0 = 9}})
	want(v.reason, .Absent, "unknown id")
	// A later unrelated board edit does not retire the association.
	old_version := board_version(&e)
	r := wbs.apply(e.board, old_version, wb.Create{e.topic, .Task, "unrelated", 0})
	check(r.reason == .None, "unrelated edit")
	items, why = list_all(&e, f)
	check(why == .None && len(items) == 3, "association survives unrelated edits")
	delete(items)
	want(record(&e, f, 1, expected = old_version).reason, .Stale, "write still needs the current version")
	fresh := record(&e, f, 1, expected = board_version(&e))
	check(fresh.reason == .None && fresh.duplicate && fresh.seq == 1, "retry with the current version")
	// Reopening the work retires the old parent. Rows are kept but never served.
	step(&e, &e.owner, .Reopen, &e.other, &e.spare)
	items, why = list_all(&e, f)
	want(why, .Denied, "reopened parent is not current")
	delete(items)
	want(record(&e, f, 4).reason, .Denied, "no write under a reopened parent")
	v = wds.verify(e.store, wds.Verify_Request{fence = f, id = r1.id})
	want(v.reason, .Denied, "verify under a reopened parent")
}

case_retired_by_new_attempt :: proc() {
	e := setup("attempt")
	defer finish(&e)
	assign_and_deliver(&e)
	accept(&e)
	old := fence_of(&e)
	want(record(&e, old, 1).reason, .None, "record before reopen")
	step(&e, &e.owner, .Reopen, &e.other, &e.spare)
	step(&e, &e.other, .Deliver, nil, nil, SAME_SIZE)
	step(&e, &e.spare, .Accept, nil, nil)
	cur := fence_of(&e)
	check(cur.attempt != old.attempt && cur.generation != old.generation && cur.delivery != old.delivery, "new fences")
	want(record(&e, old, 2).reason, .Stale, "old attempt cannot record")
	want(record(&e, cur, 1, SAME_SIZE).reason, .None, "new attempt records")
	items, why := list_all(&e, old)
	want(why, .Stale, "old fence is retired")
	delete(items)
	items, why = list_all(&e, cur)
	check(why == .None && len(items) == 1 && items[0].seq == 2, "retired rows keep their sequence")
	delete(items)
	// The old payload cannot be recorded for the new parent.
	want(record(&e, cur, 5, PAYLOAD).reason, .Invalid, "old bytes under the new parent")
}

// Cut points of the real record path.
case_cuts_and_uncertainty :: proc() {
	e := setup("cuts")
	defer finish(&e)
	assign_and_deliver(&e)
	accept(&e)
	f := fence_of(&e)
	// A rollback on the first write leaves a valid empty store after reopen.
	e.store.cut = 4
	first := record(&e, f, 99)
	want(first.reason, .Indeterminate, "first write loses rollback acknowledgement")
	check(first.has_id, "the first candidate id is reported")
	reopen_store(&e)
	empty, empty_why := list_all(&e, f)
	check(empty_why == .None && len(empty) == 0, "no rows after the first rollback")
	delete(empty)
	first_lookup := wds.verify(e.store, wds.Verify_Request{fence = f, id = first.id})
	want(first_lookup.reason, .Absent, "the first candidate did not land")
	baseline := record(&e, f, 0)
	check(baseline.reason == .None && baseline.seq == 1, "the first commit uses sequence one")
	// One and two are proven rollbacks with no new row and no sequence advance.
	for cut in 1 ..= 2 {
		e.store.cut = cut
		want(record(&e, f, 10 + cut).reason, .IO, "cut before commit")
		e.store.cut = 0
		items, why := list_all(&e, f)
		check(why == .None && len(items) == 1, "no new row after a proven rollback")
		delete(items)
	}
	// Three commits and loses the acknowledgement. Reconcile by exact retry.
	e.store.cut = 3
	lost := record(&e, f, 20)
	e.store.cut = 0
	want(lost.reason, .Indeterminate, "committed then lost")
	check(lost.has_id, "candidate id is reported")
	reopen_store(&e)
	items, why := list_all(&e, f)
	check(why == .None && len(items) == 2 && items[1].id == lost.id && items[1].seq == 2, "the lost write is visible by reopen")
	delete(items)
	retry := record(&e, f, 20)
	check(retry.reason == .None && retry.duplicate && retry.seq == 2 && retry.id == lost.id, "retry finds the first row")
	// Four rolls back and also loses the acknowledgement.
	e.store.cut = 4
	unknown := record(&e, f, 30)
	e.store.cut = 0
	want(unknown.reason, .Indeterminate, "unknown outcome")
	reopen_store(&e)
	items, why = list_all(&e, f)
	check(why == .None && len(items) == 2, "the unknown write did not land")
	delete(items)
	retry = record(&e, f, 30)
	check(retry.reason == .None && !retry.duplicate && retry.seq == 3 && retry.id == unknown.id, "retry commits with the next sequence")
}

// Allocation failure at every allocation made by one call.
Fail_Nth :: struct {
	inner: mem.Allocator,
	nth:   int,
	count: int,
	fired: bool,
}

fail_nth_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Fail_Nth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.nth {
			f.fired = true
			return nil, .Out_Of_Memory
		}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

case_allocation_failures :: proc() {
	e := setup("oom")
	defer finish(&e)
	assign_and_deliver(&e)
	accept(&e)
	f := fence_of(&e)
	good := record(&e, f, 1)
	want(good.reason, .None, "oom baseline")
	for op in 0 ..< 3 {
		for nth in 1 ..= 400 {
			fn := Fail_Nth{inner = context.allocator, nth = nth}
			h, why := wds.open(e.dir, mem.Allocator{procedure = fail_nth_proc, data = &fn})
			if why != .None {
				want(why, .Out_Of_Memory, "open under failure")
				check(fn.fired, "open failed without injection")
				continue
			}
			switch op {
			case 0:
				r := wds.list(h, wds.List_Request{fence = f, limit = 4})
				// A failure is allowed only when an allocation was refused.
				check(r.reason == .None || fn.fired, "list under failure")
				wds.list_release(&r, fn.inner)
			case 1:
				v := wds.verify(h, wds.Verify_Request{fence = f, id = good.id, export = true})
				check(v.reason == .None || fn.fired, "verify under failure")
				wds.verify_release(&v, fn.inner)
			case 2:
				meta := meta_for(100 + nth)
				r := wds.record(h, wds.Record_Request{fence = f, expected_version = board_version(&e), meta = meta, payload = PAYLOAD})
				delete(meta)
				check(r.reason == .None || fn.fired, "record under failure")
			}
			wds.close(h)
			if !fn.fired {break}
		}
	}
	// Whatever the failures left behind is consistent and fully verifiable.
	items, why := list_all(&e, f)
	want(why, .None, "list after failures")
	for it in items {
		v := wds.verify(e.store, wds.Verify_Request{fence = f, id = it.id})
		want(v.reason, .None, "verify after failures")
	}
	for i in 1 ..< len(items) {check(items[i].seq > items[i - 1].seq, "sequence stays increasing")}
	delete(items)
}

// Damage to the persisted bytes and the directory.
case_damage :: proc() {
	e := setup("damage")
	defer finish(&e)
	assign_and_deliver(&e)
	accept(&e)
	f := fence_of(&e)
	r1 := record(&e, f, 1)
	want(r1.reason, .None, "damage baseline")
	db := fmt.ctprintf("%s/damage/deliverables/deliverables.db", root)
	fd := i32(posix.open(db, {.RDWR, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open database")
	st: posix.stat_t
	check(posix.fstat(posix.FD(fd), &st) == .OK, "stat database")
	buf := make([]u8, int(st.st_size))
	defer delete(buf)
	got := posix.pread(posix.FD(fd), raw_data(buf), libc.size_t(len(buf)), 0)
	check(int(got) == len(buf), "read database")
	at := -1
	for i in 0 ..< len(buf) - len(PAYLOAD) {
		if mem.compare(buf[i:i + len(PAYLOAD)], PAYLOAD) == 0 {
			at = i
			break
		}
	}
	check(at >= 0, "payload bytes are stored inline")
	flipped := []u8{buf[at] ~ 1}
	check(int(posix.pwrite(posix.FD(fd), raw_data(flipped), 1, posix.off_t(at))) == 1, "tamper")
	posix.close(posix.FD(fd))
	reopen_store(&e)
	items, why := list_all(&e, f)
	want(why, .Corrupt, "list reports corruption")
	delete(items)
	v := wds.verify(e.store, wds.Verify_Request{fence = f, id = r1.id})
	want(v.reason, .Corrupt, "verify reports corruption")
	want(record(&e, f, 1).reason, .Corrupt, "an exact repeat never repairs a damaged row")
	// Swapping the child directory for a link is refused before it is followed.
	e2 := setup("link")
	defer finish(&e2)
	assign_and_deliver(&e2)
	accept(&e2)
	f2 := fence_of(&e2)
	want(record(&e2, f2, 1).reason, .None, "link baseline")
	from := fmt.ctprintf("%s/link/deliverables", root)
	moved := fmt.ctprintf("%s/link/elsewhere", root)
	check(posix.rename(from, moved) == 0, "move child")
	check(posix.symlink("elsewhere", from) == .OK, "link child")
	items, why = list_all(&e2, f2)
	want(why, .Unsafe, "linked child directory")
	delete(items)
	want(record(&e2, f2, 2).reason, .Unsafe, "record through a link")
}

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: consumer SCRATCH")
		os.exit(2)
	}
	root = os.args[1]
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	case_association_gate()
	case_record_list_verify()
	case_retired_by_new_attempt()
	case_cuts_and_uncertainty()
	case_allocation_failures()
	case_damage()
	if len(track.bad_free_array) > 0 {
		fmt.eprintln("workdeliverables consumer failed: bad frees", len(track.bad_free_array))
		os.exit(1)
	}
	if len(track.allocation_map) > 0 {
		for _, a in track.allocation_map {
			fmt.eprintln("leak", a.size, "bytes at", a.location)
		}
		fmt.eprintln("workdeliverables consumer failed: leaked allocations")
		os.exit(1)
	}
	fmt.println("workdeliverables consumer ok", passes)
}
