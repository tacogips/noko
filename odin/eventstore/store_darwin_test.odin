#+test
#+build darwin
package eventstore

// Native tests over real private directories. The gate passes the absolute
// private directory with -define:EVENTSTORE_TEST_ROOT. Without it every test
// fails closed. Each test makes its own store below that root, uses synthetic
// payloads only and removes nothing outside it.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import policy "./policy"

TEST_ROOT :: #config(EVENTSTORE_TEST_ROOT, "")

@(private = "file")
fixture_count: int

@(private = "file")
make_root :: proc(t: ^testing.T) -> string {
	testing.expect(t, TEST_ROOT != "", "EVENTSTORE_TEST_ROOT must name a private absolute directory")
	fixture_count += 1
	path := fmt.tprintf("%s/store%d", TEST_ROOT, fixture_count)
	made := ev_mkdirat(-2, strings.clone_to_cstring(path, context.temp_allocator), 0o700)
	testing.expect_value(t, made, 0)
	return path
}

@(private = "file")
fresh :: proc(t: ^testing.T) -> string {
	root := make_root(t)
	testing.expect_value(t, store_init(root, "local"), Error.None)
	return root
}

@(private = "file")
put_file :: proc(root, dir, name: string, data: []u8, mode: u16 = 0o600) -> bool {
	path := root if dir == "" else fmt.tprintf("%s/%s", root, dir)
	fd, _, res := walk_dir(path)
	if res != .Ok {
		return false
	}
	defer ev_close(fd)
	file, made := create_leaf(fd, name)
	if !made {
		return false
	}
	defer ev_close(file)
	ev_fchmod(file, mode)
	return write_all(file, data)
}

@(private = "file")
read_file :: proc(root, dir, name: string) -> (data: []u8, found: bool) {
	path := root if dir == "" else fmt.tprintf("%s/%s", root, dir)
	fd, _, res := walk_dir(path)
	if res != .Ok {
		return nil, false
	}
	defer ev_close(fd)
	file, _ := open_leaf(fd, name, O_RDONLY)
	if file < 0 {
		return nil, false
	}
	defer ev_close(file)
	buf := make([]u8, 70000, context.temp_allocator)
	n, big, ok := read_all(file, buf)
	return buf[:n], ok && !big
}

@(private = "file")
envelope :: proc(instance, source, event: string, position: int, payload: string) -> []u8 {
	text := fmt.tprintf("noko-event 1\ninstance %s\nsource %s\nevent %s\ncursor %d\nlength %d\n%s", instance, source, event, position, len(payload), payload)
	return transmute([]u8)text
}

@(private = "file")
ident :: proc(source, event: string) -> Ident {
	return Ident{instance = "local", source = source, event = event}
}

@(private = "file")
file_count: int
@(private = "file")
last_file: string

// Writes a fresh envelope file and receives it. Every call uses a new leaf.
@(private = "file")
receive_one :: proc(t: ^testing.T, root, source, event: string, position: int, payload: string) -> (snap: Snapshot, err: Error) {
	file_count += 1
	last_file = fmt.tprintf("n%d.env", file_count)
	testing.expect(t, put_file(root, "inbox", last_file, envelope("local", source, event, position, payload)))
	return receive(root, Receive_Request{ident = ident(source, event), position = i64(position), file = last_file})
}

@(private = "file")
authority :: proc(source, event: string, snap: ^Snapshot) -> Authority_Request {
	return Authority_Request{ident = ident(source, event), position = snap.position, token = snap.token}
}

@(private = "file")
expect_phase :: proc(t: ^testing.T, root, source, event: string, phase: Phase, committed: i64) {
	snap, err := replay(root, ident(source, event))
	defer snapshot_destroy(&snap)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, snap.phase, phase)
	testing.expect_value(t, snap.committed, committed)
}

@(private = "file")
sink_count :: proc(root: string) -> int {
	fd, _, res := walk_dir(fmt.tprintf("%s/sink", root))
	if res != .Ok {
		return -1
	}
	defer ev_close(fd)
	dup := posix.dup(posix.FD(fd))
	dir := posix.fdopendir(dup)
	if dir == nil {
		return -1
	}
	defer _ = posix.closedir(dir)
	posix.rewinddir(dir)
	n := 0
	for {
		item := posix.readdir(dir)
		if item == nil {
			break
		}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf != "." && leaf != ".." {
			n += 1
		}
	}
	return n
}

// Runs one raw statement against the store the way a damaged or interrupted
// writer would leave it.
@(private = "file")
raw_sql :: proc(t: ^testing.T, root, sql: string) {
	h: Handle
	testing.expect_value(t, open_handle(&h, root, "local", .Write), Error.None)
	defer close_handle(&h)
	for statement in strings.split(sql, ";", context.temp_allocator) {
		testing.expect_value(t, sql_execute(h.db, strings.clone_to_cstring(statement, context.temp_allocator)), Error.None)
	}
}

@(test)
init_binds_the_instance_in_an_empty_private_directory :: proc(t: ^testing.T) {
	root := make_root(t)
	testing.expect_value(t, store_init(root, "local"), Error.None)
	testing.expect_value(t, store_init(root, "local"), Error.Unsafe_Store)
	_, dbfound := read_file(root, "", "events.db")
	testing.expect(t, dbfound)
	snap, err := replay(root, Ident{instance = "other", source = "s", event = "e"})
	testing.expect_value(t, err, Error.Wrong_Instance)
	snapshot_destroy(&snap)
	testing.expect_value(t, store_init(fmt.tprintf("%s/missing", TEST_ROOT), "local"), Error.Missing_Store)
	testing.expect_value(t, store_init("relative", "local"), Error.Unsafe_Store)
	testing.expect_value(t, store_init(root, "bad id"), Error.Invalid_Input)
}

@(test)
init_refuses_a_directory_that_is_not_empty_or_not_private :: proc(t: ^testing.T) {
	root := make_root(t)
	testing.expect(t, put_file(root, "", "stray", transmute([]u8)string("x")))
	testing.expect_value(t, store_init(root, "local"), Error.Unsafe_Store)
	loose := make_root(t)
	fd, _, res := walk_dir(loose)
	testing.expect_value(t, res, Walk_Result.Ok)
	ev_fchmod(fd, 0o755)
	ev_close(fd)
	testing.expect_value(t, store_init(loose, "local"), Error.Unsafe_Store)
}

@(test)
receive_stores_pending_and_replay_returns_it_without_writes :: proc(t: ^testing.T) {
	root := fresh(t)
	snap, err := receive_one(t, root, "feed", "e1", 1, "hello")
	defer snapshot_destroy(&snap)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !snap.duplicate && snap.phase == .Pending && snap.committed == 0 && snap.position == 1)
	testing.expect(t, policy.valid_token(snap.token) && string(snap.payload) == "hello" && !snap.has_receipt)

	before, _ := read_file(root, "", "events.db")
	saved := make([]u8, len(before), context.temp_allocator)
	copy(saved, before)
	again, rerr := replay(root, ident("feed", "e1"))
	defer snapshot_destroy(&again)
	testing.expect_value(t, rerr, Error.None)
	testing.expect(t, again.token == snap.token && string(again.payload) == "hello" && again.phase == .Pending)
	after, _ := read_file(root, "", "events.db")
	testing.expect(t, string(after) == string(saved))
	testing.expect_value(t, sink_count(root), 0)
	_, missing := replay(root, ident("feed", "nope"))
	testing.expect_value(t, missing, Error.Unknown_Event)
}

@(test)
exact_duplicates_return_the_stored_result_and_changes_conflict :: proc(t: ^testing.T) {
	root := fresh(t)
	first, e1 := receive_one(t, root, "feed", "e1", 1, "one")
	defer snapshot_destroy(&first)
	testing.expect_value(t, e1, Error.None)
	dup, e2 := receive_one(t, root, "feed", "e1", 1, "one")
	defer snapshot_destroy(&dup)
	testing.expect_value(t, e2, Error.None)
	testing.expect(t, dup.duplicate && dup.token == first.token)

	// Changed payload, another position for the same ID and another ID at the same position.
	_, changed := receive_one(t, root, "feed", "e1", 1, "ONE")
	testing.expect_value(t, changed, Error.Conflict)
	_, moved := receive_one(t, root, "feed", "e1", 2, "one")
	testing.expect_value(t, moved, Error.Conflict)
	_, taken := receive_one(t, root, "feed", "e2", 1, "one")
	testing.expect_value(t, taken, Error.Conflict)
	// The stored row is unchanged by every refusal.
	stored, rerr := replay(root, ident("feed", "e1"))
	defer snapshot_destroy(&stored)
	testing.expect(t, rerr == .None && string(stored.payload) == "one" && stored.token == first.token)
}

@(test)
overlap_and_gaps_are_refused_and_independent_sources_are_free :: proc(t: ^testing.T) {
	root := fresh(t)
	a, ea := receive_one(t, root, "feed", "e1", 1, "a")
	defer snapshot_destroy(&a)
	testing.expect_value(t, ea, Error.None)
	_, overlap := receive_one(t, root, "feed", "e2", 2, "b")
	testing.expect_value(t, overlap, Error.Overlap)
	_, again := receive_one(t, root, "feed", "e2", 2, "b")
	testing.expect_value(t, again, Error.Overlap)
	_, unknown := replay(root, ident("feed", "e2"))
	testing.expect_value(t, unknown, Error.Unknown_Event)
	// A gap on a source with nothing pending.
	_, gap := receive_one(t, root, "other", "e1", 2, "x")
	testing.expect_value(t, gap, Error.Gap)
	// Another source may reuse the event ID and the position.
	b, eb := receive_one(t, root, "other", "e1", 1, "x")
	defer snapshot_destroy(&b)
	testing.expect_value(t, eb, Error.None)
	testing.expect(t, b.token != a.token)
}

@(test)
envelopes_are_checked_before_any_mutation :: proc(t: ^testing.T) {
	root := fresh(t)
	cases := [?]struct {
		name: string,
		data: string,
		want: Error,
	} {
		{"truncated.env", "noko-event 1\ninstance local\nsource feed\nevent e1\ncursor 1\nlength 9\nabc", .Bad_Envelope},
		{"trailing.env", "noko-event 1\ninstance local\nsource feed\nevent e1\ncursor 1\nlength 1\nabc", .Bad_Envelope},
		{"wrongsource.env", "noko-event 1\ninstance local\nsource zzz\nevent e1\ncursor 1\nlength 1\na", .Envelope_Mismatch},
		{"wronginstance.env", "noko-event 1\ninstance zzz\nsource feed\nevent e1\ncursor 1\nlength 1\na", .Envelope_Mismatch},
		{"wrongcursor.env", "noko-event 1\ninstance local\nsource feed\nevent e1\ncursor 2\nlength 1\na", .Envelope_Mismatch},
		{"wrongevent.env", "noko-event 1\ninstance local\nsource feed\nevent e9\ncursor 1\nlength 1\na", .Envelope_Mismatch},
		{"unknown.env", "noko-event 1\ninstance local\nsource feed\nevent e1\ncursor 1\nextra 1\nlength 1\na", .Bad_Envelope},
	}
	for c in cases {
		testing.expect(t, put_file(root, "inbox", c.name, transmute([]u8)c.data))
		snap, err := receive(root, Receive_Request{ident = ident("feed", "e1"), position = 1, file = c.name})
		testing.expectf(t, err == c.want, "%s got %v", c.name, err)
		snapshot_destroy(&snap)
	}
	// Oversized and loosely permissioned files.
	big := make([]u8, policy.ENVELOPE_MAX + 1, context.temp_allocator)
	testing.expect(t, put_file(root, "inbox", "big.env", big))
	_, berr := receive(root, Receive_Request{ident = ident("feed", "e1"), position = 1, file = "big.env"})
	testing.expect_value(t, berr, Error.Bad_Envelope)
	testing.expect(t, put_file(root, "inbox", "loose.env", envelope("local", "feed", "e1", 1, "a"), 0o644))
	_, lerr := receive(root, Receive_Request{ident = ident("feed", "e1"), position = 1, file = "loose.env"})
	testing.expect_value(t, lerr, Error.Bad_Envelope)
	_, nerr := receive(root, Receive_Request{ident = ident("feed", "e1"), position = 1, file = "absent.env"})
	testing.expect_value(t, nerr, Error.Bad_Envelope)
	_, ierr := receive(root, Receive_Request{ident = ident("feed", "e1"), position = 1, file = "../x"})
	testing.expect_value(t, ierr, Error.Invalid_Input)
	_, zerr := replay(root, ident("feed", "e1"))
	testing.expect_value(t, zerr, Error.Unknown_Event)
	// A valid file is accepted afterwards.
	snap, err := receive_one(t, root, "feed", "e1", 1, "ok")
	defer snapshot_destroy(&snap)
	testing.expect_value(t, err, Error.None)
}

@(test)
deliver_publishes_one_frame_and_ack_confirms_it_once :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "payload")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	req := authority("feed", "e1", &rec)

	// Pending cannot be acknowledged and nothing is written to the sink.
	pend, pe := ack(root, req)
	snapshot_destroy(&pend)
	testing.expect_value(t, pe, Error.Not_Pending)
	testing.expect_value(t, sink_count(root), 0)

	del, de := deliver(root, req)
	defer snapshot_destroy(&del)
	testing.expect_value(t, de, Error.None)
	testing.expect(t, del.phase == .Issued && del.published && !del.has_receipt && del.committed == 0)
	frame, found := read_file(root, "sink", rec.token)
	testing.expect(t, found)
	want := fmt.tprintf("noko-delivery 1\ntoken %s\ninstance local\nsource feed\nevent e1\ncursor 1\nlength 7\npayload", rec.token)
	testing.expect_value(t, string(frame), want)
	testing.expect_value(t, sink_count(root), 1)

	// A retry reports the awaiting state and publishes nothing more.
	again, ae := deliver(root, req)
	defer snapshot_destroy(&again)
	testing.expect_value(t, ae, Error.None)
	testing.expect(t, again.duplicate && again.phase == .Issued)
	testing.expect_value(t, sink_count(root), 1)

	conf, ce := ack(root, req)
	defer snapshot_destroy(&conf)
	testing.expect_value(t, ce, Error.None)
	testing.expect(t, conf.phase == .Confirmed && conf.has_receipt && conf.receipt == 1 && conf.committed == 1 && !conf.duplicate)
	retry, re := ack(root, req)
	defer snapshot_destroy(&retry)
	testing.expect_value(t, re, Error.None)
	testing.expect(t, retry.duplicate && retry.receipt == 1 && retry.committed == 1)
	post, pde := deliver(root, req)
	defer snapshot_destroy(&post)
	testing.expect_value(t, pde, Error.None)
	testing.expect(t, post.phase == .Confirmed && post.duplicate)
	testing.expect_value(t, sink_count(root), 1)

	// The next position of the same source is now accepted.
	next, ne := receive_one(t, root, "feed", "e2", 2, "n")
	defer snapshot_destroy(&next)
	testing.expect_value(t, ne, Error.None)
	// Receipts and cursors of unrelated rows do not move.
	expect_phase(t, root, "feed", "e1", .Confirmed, 1)
}

@(test)
wrong_authority_changes_nothing :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	good := authority("feed", "e1", &rec)
	bad_token := good
	bad_token.token = "00000000000000000000000000000000"
	bad_cursor := good
	bad_cursor.position = 2
	wrong_instance := good
	wrong_instance.instance = "other"
	wrong_source := good
	wrong_source.source = "nope"
	wants := [4]Error{.Wrong_Token, .Wrong_Cursor, .Wrong_Instance, .Unknown_Event}
	for req, i in ([?]Authority_Request{bad_token, bad_cursor, wrong_instance, wrong_source}) {
		want := wants[i]
		s1, d1 := deliver(root, req)
		snapshot_destroy(&s1)
		testing.expectf(t, d1 == want, "deliver %d got %v", i, d1)
		s2, d2 := ack(root, req)
		snapshot_destroy(&s2)
		testing.expectf(t, d2 == want, "ack %d got %v", i, d2)
	}
	expect_phase(t, root, "feed", "e1", .Pending, 0)
	testing.expect_value(t, sink_count(root), 0)
	// After a real confirmation a mismatched retry is refused as well.
	done1, ds := deliver(root, good)
	snapshot_destroy(&done1)
	testing.expect_value(t, ds, Error.None)
	done2, acked := ack(root, good)
	snapshot_destroy(&done2)
	testing.expect_value(t, acked, Error.None)
	_, late := ack(root, bad_token)
	testing.expect_value(t, late, Error.Wrong_Token)
	expect_phase(t, root, "feed", "e1", .Confirmed, 1)
}

@(test)
a_lost_owner_is_uncertain_and_never_publishes_again :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	req := authority("feed", "e1", &rec)
	// The state a killed owner leaves after the issue commit and nothing else.
	raw_sql(t, root, "UPDATE meta SET next_generation=2; UPDATE events SET phase=1, generation=1")
	snap, err := deliver(root, req)
	defer snapshot_destroy(&snap)
	testing.expect_value(t, err, Error.Uncertain)
	testing.expect_value(t, snap.phase, Phase.Uncertain)
	testing.expect_value(t, sink_count(root), 0)
	for _ in 0 ..< 3 {
		s2, again := deliver(root, req)
		snapshot_destroy(&s2)
		testing.expect_value(t, again, Error.Uncertain)
	}
	testing.expect_value(t, sink_count(root), 0)
	// Without evidence the event stays unresolved and the cursor does not move.
	s3, ae := ack(root, req)
	snapshot_destroy(&s3)
	testing.expect_value(t, ae, Error.Evidence_Missing)
	expect_phase(t, root, "feed", "e1", .Uncertain, 0)
	_, overlap := receive_one(t, root, "feed", "e2", 2, "y")
	testing.expect_value(t, overlap, Error.Overlap)
	// A matching published frame recovers it without another publication.
	frame := fmt.tprintf("noko-delivery 1\ntoken %s\ninstance local\nsource feed\nevent e1\ncursor 1\nlength 1\nx", rec.token)
	testing.expect(t, put_file(root, "sink", rec.token, transmute([]u8)frame))
	s4, ok := ack(root, req)
	defer snapshot_destroy(&s4)
	testing.expect_value(t, ok, Error.None)
	testing.expect(t, s4.phase == .Confirmed && s4.committed == 1 && s4.receipt == 1)
	testing.expect_value(t, sink_count(root), 1)
}

@(test)
altered_or_deleted_evidence_blocks_the_cursor :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	req := authority("feed", "e1", &rec)
	s1, d1 := deliver(root, req)
	snapshot_destroy(&s1)
	testing.expect_value(t, d1, Error.None)
	// Replace the published bytes with a frame of another payload, same size.
	fd, _, res := walk_dir(fmt.tprintf("%s/sink", root))
	testing.expect_value(t, res, Walk_Result.Ok)
	l: Leaf
	testing.expect_value(t, ev_unlinkat(fd, leaf_of(&l, rec.token), 0), 0)
	ev_close(fd)
	altered := fmt.tprintf("noko-delivery 1\ntoken %s\ninstance local\nsource feed\nevent e1\ncursor 1\nlength 1\ny", rec.token)
	testing.expect(t, put_file(root, "sink", rec.token, transmute([]u8)altered))
	s2, e2 := ack(root, req)
	snapshot_destroy(&s2)
	testing.expect_value(t, e2, Error.Evidence_Mismatch)
	expect_phase(t, root, "feed", "e1", .Issued, 0)
	// Delete it altogether.
	fd2, _, res2 := walk_dir(fmt.tprintf("%s/sink", root))
	testing.expect_value(t, res2, Walk_Result.Ok)
	testing.expect_value(t, ev_unlinkat(fd2, leaf_of(&l, rec.token), 0), 0)
	ev_close(fd2)
	s3, e3 := ack(root, req)
	snapshot_destroy(&s3)
	testing.expect_value(t, e3, Error.Evidence_Missing)
	s4, e4 := deliver(root, req)
	snapshot_destroy(&s4)
	testing.expect_value(t, e4, Error.None)
	expect_phase(t, root, "feed", "e1", .Issued, 0)
	testing.expect_value(t, sink_count(root), 0)
}

@(test)
an_occupied_sink_leaf_is_never_replaced :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	planted := transmute([]u8)string("planted")
	testing.expect(t, put_file(root, "sink", rec.token, planted))
	snap, err := deliver(root, authority("feed", "e1", &rec))
	defer snapshot_destroy(&snap)
	testing.expect_value(t, err, Error.Uncertain)
	testing.expect_value(t, snap.phase, Phase.Uncertain)
	kept, _ := read_file(root, "sink", rec.token)
	testing.expect_value(t, string(kept), "planted")
	s2, ae := ack(root, authority("feed", "e1", &rec))
	snapshot_destroy(&s2)
	testing.expect_value(t, ae, Error.Evidence_Mismatch)
	expect_phase(t, root, "feed", "e1", .Uncertain, 0)
}

@(test)
cancellation_before_issue_leaves_pending_and_before_ack_leaves_the_cursor :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	req := authority("feed", "e1", &rec)
	request_cancel()
	s1, e1 := deliver(root, req)
	snapshot_destroy(&s1)
	clear_cancel()
	testing.expect_value(t, e1, Error.Cancelled)
	expect_phase(t, root, "feed", "e1", .Pending, 0)
	testing.expect_value(t, sink_count(root), 0)
	s2, e2 := deliver(root, req)
	snapshot_destroy(&s2)
	testing.expect_value(t, e2, Error.None)
	request_cancel()
	s3, e3 := ack(root, req)
	snapshot_destroy(&s3)
	clear_cancel()
	testing.expect_value(t, e3, Error.Cancelled)
	expect_phase(t, root, "feed", "e1", .Issued, 0)
	s4, e4 := ack(root, req)
	snapshot_destroy(&s4)
	testing.expect_value(t, e4, Error.None)
}

@(test)
the_store_lock_is_exclusive_and_busy_is_reported :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	holder: Handle
	testing.expect_value(t, open_handle(&holder, root, "local", .Write), Error.None)
	req := authority("feed", "e1", &rec)
	s1, d := deliver(root, req)
	snapshot_destroy(&s1)
	testing.expect_value(t, d, Error.Busy)
	s2, a := ack(root, req)
	snapshot_destroy(&s2)
	testing.expect_value(t, a, Error.Busy)
	s3, r := replay(root, ident("feed", "e1"))
	snapshot_destroy(&s3)
	testing.expect_value(t, r, Error.Busy)
	_, rv := receive_one(t, root, "feed", "e2", 2, "y")
	testing.expect_value(t, rv, Error.Busy)
	close_handle(&holder)
	expect_phase(t, root, "feed", "e1", .Pending, 0)
}

@(test)
a_missing_replaced_or_loosened_store_is_refused_without_recreation :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	req := authority("feed", "e1", &rec)
	// Loosen the permission of the root.
	fd, _, res := walk_dir(root)
	testing.expect_value(t, res, Walk_Result.Ok)
	ev_fchmod(fd, 0o750)
	s1, d1 := deliver(root, req)
	snapshot_destroy(&s1)
	testing.expect_value(t, d1, Error.Unsafe_Store)
	ev_fchmod(fd, 0o700)
	ev_close(fd)
	// Move the store aside and put an empty directory in its place.
	moved := fmt.tprintf("%s.moved", root)
	moved_ok := posix.rename(strings.clone_to_cstring(root, context.temp_allocator), strings.clone_to_cstring(moved, context.temp_allocator)) == 0
	testing.expect(t, moved_ok)
	s2, d2 := deliver(root, req)
	snapshot_destroy(&s2)
	testing.expect_value(t, d2, Error.Missing_Store)
	testing.expect_value(t, ev_mkdirat(-2, strings.clone_to_cstring(root, context.temp_allocator), 0o700), 0)
	s3, d3 := deliver(root, req)
	snapshot_destroy(&s3)
	testing.expect_value(t, d3, Error.Missing_Store)
	s4, d4 := replay(root, ident("feed", "e1"))
	snapshot_destroy(&s4)
	testing.expect_value(t, d4, Error.Missing_Store)
	// The moved original is intact and still answers.
	s5, d5 := replay(moved, ident("feed", "e1"))
	defer snapshot_destroy(&s5)
	testing.expect_value(t, d5, Error.None)
	testing.expect_value(t, s5.phase, Phase.Pending)
	// A symlink root is refused.
	link := fmt.tprintf("%s/link%d", TEST_ROOT, fixture_count)
	testing.expect_value(t, posix.symlink(strings.clone_to_cstring(moved, context.temp_allocator), strings.clone_to_cstring(link, context.temp_allocator)), posix.result.OK)
	s6, d6 := replay(link, ident("feed", "e1"))
	snapshot_destroy(&s6)
	testing.expect(t, d6 == .Unsafe_Store || d6 == .Missing_Store)
}

@(test)
a_corrupt_cursor_or_foreign_database_is_refused :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	raw_sql(t, root, "UPDATE sources SET cursor=5")
	s1, e1 := replay(root, ident("feed", "e1"))
	snapshot_destroy(&s1)
	testing.expect_value(t, e1, Error.Corrupt)
	_, e2 := receive_one(t, root, "feed", "e1", 1, "x")
	testing.expect_value(t, e2, Error.Corrupt)
}

@(test)
a_confirmed_row_without_a_receipt_is_corruption :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	raw_sql(t, root, "UPDATE events SET phase=3, generation=1; UPDATE sources SET cursor=1")
	s1, e1 := replay(root, ident("feed", "e1"))
	snapshot_destroy(&s1)
	testing.expect_value(t, e1, Error.Corrupt)
}

@(test)
the_input_file_may_change_after_receive_without_changing_the_stored_event :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "original")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	fd, _, res := walk_dir(fmt.tprintf("%s/inbox", root))
	testing.expect_value(t, res, Walk_Result.Ok)
	l: Leaf
	consumed := last_file
	testing.expect_value(t, ev_unlinkat(fd, leaf_of(&l, consumed), 0), 0)
	ev_close(fd)
	testing.expect(t, put_file(root, "inbox", consumed, envelope("local", "feed", "e1", 1, "replaced")))
	snap, err := replay(root, ident("feed", "e1"))
	defer snapshot_destroy(&snap)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, string(snap.payload), "original")
	s2, e2 := deliver(root, authority("feed", "e1", &snap))
	defer snapshot_destroy(&s2)
	testing.expect_value(t, e2, Error.None)
	frame, _ := read_file(root, "sink", snap.token)
	testing.expect(t, strings.has_suffix(string(frame), "original"))
	// Receiving the replaced file is a conflict, never an overwrite.
	s3, e3 := receive(root, Receive_Request{ident = ident("feed", "e1"), position = 1, file = consumed})
	snapshot_destroy(&s3)
	testing.expect_value(t, e3, Error.Conflict)
}

@(test)
old_identities_and_receipts_survive_ten_thousand_later_confirmations :: proc(t: ^testing.T) {
	root := fresh(t)
	first, e0 := receive_one(t, root, "feed", "e1", 1, "first")
	defer snapshot_destroy(&first)
	testing.expect_value(t, e0, Error.None)
	req := authority("feed", "e1", &first)
	s1, d1 := deliver(root, req)
	snapshot_destroy(&s1)
	testing.expect_value(t, d1, Error.None)
	s2, a1 := ack(root, req)
	snapshot_destroy(&s2)
	testing.expect_value(t, a1, Error.None)
	// Bulk-seed 10050 later confirmed rows with receipts in one transaction.
	h: Handle
	testing.expect_value(t, open_handle(&h, root, "local", .Write), Error.None)
	testing.expect_value(t, begin(&h), Error.None)
	testing.expect_value(t, sql_execute(h.db, "WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i+1 FROM n WHERE i<10051) INSERT INTO events(row_id,source,event_id,position,payload,binding,token,phase,published,generation) SELECT 100+i,'feed','bulk'||i,i,x'00','local-sink-1',printf('%032x',i),3,1,1 FROM n"), Error.None)
	testing.expect_value(t, sql_execute(h.db, "INSERT INTO receipts(row_id) SELECT row_id FROM events WHERE phase=3 AND row_id>100"), Error.None)
	testing.expect_value(t, sql_execute(h.db, "UPDATE sources SET cursor=10051"), Error.None)
	testing.expect_value(t, sql_execute(h.db, "COMMIT"), Error.None)
	close_handle(&h)
	// The first identity still answers with its bytes and receipt, and its duplicate still dedupes.
	old, oe := replay(root, ident("feed", "e1"))
	defer snapshot_destroy(&old)
	testing.expect(t, oe == .None && old.phase == .Confirmed && old.receipt == 1 && string(old.payload) == "first" && old.committed == 10051)
	dup, de := receive_one(t, root, "feed", "e1", 1, "first")
	defer snapshot_destroy(&dup)
	testing.expect(t, de == .None && dup.duplicate)
	_, ce := receive_one(t, root, "feed", "e1", 1, "other")
	testing.expect_value(t, ce, Error.Conflict)
	next, ne := receive_one(t, root, "feed", "e10052", 10052, "next")
	defer snapshot_destroy(&next)
	testing.expect_value(t, ne, Error.None)
}

@(test)
a_position_at_the_signed_limit_is_a_gap_not_a_wrap :: proc(t: ^testing.T) {
	root := fresh(t)
	text := "noko-event 1\ninstance local\nsource feed\nevent e2\ncursor 9223372036854775807\nlength 0\n"
	testing.expect(t, put_file(root, "inbox", "max.env", transmute([]u8)text))
	snap, err := receive(root, Receive_Request{ident = ident("feed", "e2"), position = max(i64), file = "max.env"})
	snapshot_destroy(&snap)
	testing.expect_value(t, err, Error.Gap)
	_, unknown := replay(root, ident("feed", "e2"))
	testing.expect_value(t, unknown, Error.Unknown_Event)
}

@(test)
every_allocation_failure_is_reported_and_never_leaks_or_half_settles :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	req := authority("feed", "e1", &rec)
	for budget in 0 ..< 7 {
		failing := Fail_After{remaining = budget}
		allocator := runtime.Allocator{procedure = fail_after_proc, data = &failing}
		snap, err := replay(root, ident("feed", "e1"), allocator)
		if err == .None {
			testing.expect(t, failing.remaining >= 0)
			snapshot_destroy(&snap)
			break
		}
		testing.expect_value(t, err, Error.Out_Of_Memory)
		testing.expect_value(t, snap.token, "")
	}
	// A failed copy after an effect never undoes the committed state.
	failing := Fail_After{remaining = 0}
	allocator := runtime.Allocator{procedure = fail_after_proc, data = &failing}
	_, derr := deliver(root, req, allocator)
	testing.expect_value(t, derr, Error.Out_Of_Memory)
	expect_phase(t, root, "feed", "e1", .Issued, 0)
	s3, ae := ack(root, req)
	snapshot_destroy(&s3)
	testing.expect_value(t, ae, Error.None)
}

@(private = "file")
Fail_After :: struct {
	remaining: int,
}

@(private = "file")
fail_after_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := (^Fail_After)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if state.remaining <= 0 {
			return nil, .Out_Of_Memory
		}
		state.remaining -= 1
		return runtime.default_allocator_proc(runtime.default_allocator().data, mode, size, alignment, old_memory, old_size, loc)
	case:
		return runtime.default_allocator_proc(runtime.default_allocator().data, mode, size, alignment, old_memory, old_size, loc)
	}
}

@(test)
tokens_are_unique_across_events_and_stores :: proc(t: ^testing.T) {
	a := fresh(t)
	b := fresh(t)
	s1, e1 := receive_one(t, a, "feed", "e1", 1, "x")
	defer snapshot_destroy(&s1)
	s2, e2 := receive_one(t, b, "feed", "e1", 1, "x")
	defer snapshot_destroy(&s2)
	s3, e3 := receive_one(t, a, "other", "e1", 1, "x")
	defer snapshot_destroy(&s3)
	testing.expect(t, e1 == .None && e2 == .None && e3 == .None)
	testing.expect(t, s1.token != s2.token && s1.token != s3.token && s2.token != s3.token)
	// A token from another store never authorizes this store.
	wrong := Authority_Request{ident = ident("feed", "e1"), position = 1, token = s2.token}
	s4, e4 := deliver(a, wrong)
	snapshot_destroy(&s4)
	testing.expect_value(t, e4, Error.Wrong_Token)
}

@(test)
database_application_id_matches_the_pragma :: proc(t: ^testing.T) {
	testing.expect_value(t, APPLICATION_ID, 1313555798)
}

@(test)
legacy_reconciliation_is_refused_and_changes_nothing :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	good := authority("feed", "e1", &rec)
	raw_sql(t, root, "UPDATE meta SET next_generation=2; UPDATE events SET phase=2, generation=1")
	actions := [2]Reconcile_Action{.Retry, .Quarantine}
	for action in actions {
		req := Reconcile_Request {
			auth     = good,
			sink     = SINK_BINDING,
			revision = 1,
			action   = action,
		}
		s, err := reconcile(root, req)
		snapshot_destroy(&s)
		testing.expect_value(t, err, Error.Unsupported)
	}
	// A wrong token never reaches the legacy refusal.
	bad := good
	bad.token = "00000000000000000000000000000000"
	s2, err2 := reconcile(root, Reconcile_Request{auth = bad, sink = SINK_BINDING, revision = 1, action = .Retry})
	snapshot_destroy(&s2)
	testing.expect_value(t, err2, Error.Wrong_Token)
	// Malformed requests are invalid input.
	s3, err3 := reconcile(root, Reconcile_Request{auth = good, sink = SINK_BINDING, revision = 0, action = .Retry})
	snapshot_destroy(&s3)
	testing.expect_value(t, err3, Error.Invalid_Input)
	// Nothing was sent, confirmed or advanced.
	testing.expect_value(t, sink_count(root), 0)
	expect_phase(t, root, "feed", "e1", .Uncertain, 0)
}

// An issued event whose frame is at its final name, as a killed publisher
// leaves it, with the request that acknowledges it.
@(private = "file")
issued_frame :: proc(t: ^testing.T, root: string, rec: ^Snapshot) -> string {
	raw_sql(t, root, "UPDATE meta SET next_generation=2; UPDATE events SET phase=1, generation=1")
	frame := fmt.tprintf("noko-delivery 1\ntoken %s\ninstance local\nsource feed\nevent e1\ncursor 1\nlength 1\nx", rec.token)
	testing.expect(t, put_file(root, "sink", rec.token, transmute([]u8)frame))
	return frame
}

@(private = "file")
link_leaf :: proc(t: ^testing.T, root, from, to: string) {
	a := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, from), context.temp_allocator)
	b := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, to), context.temp_allocator)
	testing.expect_value(t, posix.link(a, b), posix.result.OK)
}

@(test)
ack_removes_only_the_verified_staging_twin :: proc(t: ^testing.T) {
	root := fresh(t)
	rec, e0 := receive_one(t, root, "feed", "e1", 1, "x")
	defer snapshot_destroy(&rec)
	testing.expect_value(t, e0, Error.None)
	req := authority("feed", "e1", &rec)
	frame := issued_frame(t, root, &rec)
	final_name := fmt.tprintf("sink/%s", rec.token)
	stage := fmt.tprintf(".stage-%s", rec.token)

	// The second link is elsewhere and the staging name holds an unrelated file.
	link_leaf(t, root, final_name, "inbox/elsewhere")
	testing.expect(t, put_file(root, "sink", stage, transmute([]u8)string("unrelated")))
	refused, re := ack(root, req)
	snapshot_destroy(&refused)
	testing.expect_value(t, re, Error.Evidence_Mismatch)
	kept, found := read_file(root, "sink", stage)
	testing.expect(t, found && string(kept) == "unrelated")
	for leaf in ([2][2]string{{"sink", rec.token}, {"inbox", "elsewhere"}}) {
		data, there := read_file(root, leaf[0], leaf[1])
		testing.expect(t, there && string(data) == frame)
	}
	expect_phase(t, root, "feed", "e1", .Issued, 0)

	// A symbolic link at the staging name is no twin either.
	stage_path := strings.clone_to_cstring(fmt.tprintf("%s/sink/%s", root, stage), context.temp_allocator)
	target := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, final_name), context.temp_allocator)
	testing.expect_value(t, posix.unlink(stage_path), posix.result.OK)
	testing.expect_value(t, posix.symlink(target, stage_path), posix.result.OK)
	refused2, re2 := ack(root, req)
	snapshot_destroy(&refused2)
	testing.expect_value(t, re2, Error.Evidence_Mismatch)
	info: posix.stat_t
	testing.expect(t, posix.lstat(stage_path, &info) == .OK && posix.S_ISLNK(info.st_mode))
	testing.expect_value(t, posix.unlink(stage_path), posix.result.OK)
	testing.expect_value(t, posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/inbox/elsewhere", root), context.temp_allocator)), posix.result.OK)

	// A twin with another frame stays untouched.
	wrong := "not the frame"
	testing.expect_value(t, posix.unlink(target), posix.result.OK)
	testing.expect(t, put_file(root, "sink", rec.token, transmute([]u8)wrong))
	link_leaf(t, root, final_name, fmt.tprintf("sink/%s", stage))
	refused3, re3 := ack(root, req)
	snapshot_destroy(&refused3)
	testing.expect_value(t, re3, Error.Evidence_Mismatch)
	testing.expect_value(t, sink_count(root), 2)

	// The genuine interrupted publication is repaired and confirmed once.
	testing.expect_value(t, posix.unlink(stage_path), posix.result.OK)
	testing.expect_value(t, posix.unlink(target), posix.result.OK)
	testing.expect(t, put_file(root, "sink", rec.token, transmute([]u8)frame))
	link_leaf(t, root, final_name, fmt.tprintf("sink/%s", stage))
	done, de := ack(root, req)
	defer snapshot_destroy(&done)
	testing.expect_value(t, de, Error.None)
	testing.expect(t, done.phase == .Confirmed && done.committed == 1 && done.receipt == 1)
	testing.expect_value(t, sink_count(root), 1)
	again, ae := ack(root, req)
	defer snapshot_destroy(&again)
	testing.expect_value(t, ae, Error.None)
	testing.expect(t, again.duplicate && again.receipt == 1)
}

// The fault build reads the action for one point from the environment.
when EVENTSTORE_FAULTS {
	@(private)
	set_fault :: proc(text: string) {
		posix.setenv("NOKO_EVENTS_FAULT", strings.clone_to_cstring(text, context.temp_allocator), true)
	}

	@(private)
	clear_fault :: proc() {
		posix.unsetenv("NOKO_EVENTS_FAULT")
		clear_cancel()
	}

	@(test)
	a_legacy_commit_that_cannot_be_ended_reports_no_success_and_retries_once :: proc(t: ^testing.T) {
		defer clear_fault()
		root := fresh(t)
		set_fault("stuck@commit-receive")
		none, e0 := receive_one(t, root, "feed", "e1", 1, "payload")
		clear_fault()
		testing.expect_value(t, e0, Error.Storage)
		testing.expect(t, !none.found && none.token == "")
		snapshot_destroy(&none)
		gone, ge := replay(root, ident("feed", "e1"))
		snapshot_destroy(&gone)
		testing.expect_value(t, ge, Error.Unknown_Event)
		rec, e1 := receive_one(t, root, "feed", "e1", 1, "payload")
		defer snapshot_destroy(&rec)
		testing.expect_value(t, e1, Error.None)
		testing.expect(t, !rec.duplicate)
		req := authority("feed", "e1", &rec)

		// Nothing may be published on a row that only this connection sees.
		set_fault("stuck@commit-issue")
		d0, de := deliver(root, req)
		clear_fault()
		snapshot_destroy(&d0)
		testing.expect_value(t, de, Error.Storage)
		testing.expect_value(t, sink_count(root), 0)
		expect_phase(t, root, "feed", "e1", .Pending, 0)
		d1, de1 := deliver(root, req)
		defer snapshot_destroy(&d1)
		testing.expect_value(t, de1, Error.None)
		testing.expect(t, d1.phase == .Issued && d1.published)
		testing.expect_value(t, sink_count(root), 1)

		set_fault("stuck@commit-ack")
		a0, ae := ack(root, req)
		clear_fault()
		snapshot_destroy(&a0)
		testing.expect_value(t, ae, Error.Storage)
		expect_phase(t, root, "feed", "e1", .Issued, 0)
		a1, ae1 := ack(root, req)
		defer snapshot_destroy(&a1)
		testing.expect_value(t, ae1, Error.None)
		testing.expect(t, a1.phase == .Confirmed && a1.committed == 1 && !a1.duplicate)
	}

	@(test)
	a_durable_legacy_commit_reported_failed_recovers_once :: proc(t: ^testing.T) {
		defer clear_fault()
		root := fresh(t)
		set_fault("lost@commit-receive")
		rec, e0 := receive_one(t, root, "feed", "e1", 1, "payload")
		clear_fault()
		defer snapshot_destroy(&rec)
		testing.expect_value(t, e0, Error.None)
		testing.expect(t, !rec.duplicate && rec.phase == .Pending)
		req := authority("feed", "e1", &rec)

		set_fault("lost@commit-issue")
		d0, de := deliver(root, req)
		clear_fault()
		defer snapshot_destroy(&d0)
		testing.expect_value(t, de, Error.None)
		testing.expect(t, d0.phase == .Issued && d0.published)
		d1, de1 := deliver(root, req)
		defer snapshot_destroy(&d1)
		testing.expect_value(t, de1, Error.None)
		testing.expect(t, d1.duplicate)
		testing.expect_value(t, sink_count(root), 1)

		set_fault("lost@commit-ack")
		a0, ae := ack(root, req)
		clear_fault()
		defer snapshot_destroy(&a0)
		testing.expect_value(t, ae, Error.None)
		testing.expect(t, a0.phase == .Confirmed && a0.committed == 1)
		a1, ae1 := ack(root, req)
		defer snapshot_destroy(&a1)
		testing.expect_value(t, ae1, Error.None)
		testing.expect(t, a1.duplicate && a1.receipt == 1 && a1.committed == 1)
	}
}
