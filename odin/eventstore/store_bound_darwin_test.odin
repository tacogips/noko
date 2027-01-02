#+test
#+build darwin
package eventstore

// Native tests of the version 2 ledger over real private directories. The gate
// passes the absolute private directory with -define:EVENTSTORE_TEST_ROOT. Without
// it every test fails closed. Each test makes its own store below that root and
// uses synthetic payloads only.
//
// A process cannot be killed inside a unit test, so every interruption cut is
// built from the durable state that cut leaves: the exact rows and files a
// crash at that point would have written. The real crash points run in
// tests/event_reconcile/native/check.py against a fault-enabled executable.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import policy "./policy"

@(private = "file")
BOUND_INSTANCE :: "local"
@(private = "file")
FEED :: "feed"
@(private = "file")
QUEUE_SRC :: "queue"
@(private = "file")
OTHER :: "other"
@(private = "file")
SINK_ONE :: "local-sink-1"
@(private = "file")
SINK_TWO :: "local-sink-2"
@(private = "file")
SINK_ONE_DIR :: "sink/sink-1"
@(private = "file")
SINK_TWO_DIR :: "sink/sink-2"
@(private = "file")
OPEN_TRUNCATE :: 0x400
@(private = "file")
REVISION_LIMIT :: "9223372036854775807"
@(private = "file")
DB_READ_LIMIT :: 1 << 19
@(private = "file")
NO_TOKEN :: "00000000000000000000000000000000"

@(private = "file")
b_counter: int
@(private = "file")
b_files: int

// What a crash leaves behind, from the earliest cut to the latest.
@(private = "file")
Cut :: enum u8 {
	Issued, // issue committed, nothing staged
	Staged, // staged and synced, not armed
	Armed, // armed, staged, not linked
	Armed_Bare, // armed, and neither stage nor final exists
	Linked, // final linked, staging name still present
	Synced, // final linked and synced, not yet marked published
}

@(private = "file")
ALL_CUTS := [?]Cut{.Issued, .Staged, .Armed, .Armed_Bare, .Linked, .Synced}

// Owned copy of every field of a snapshot. The snapshot is released at once.
@(private = "file")
View :: struct {
	err:             Error,
	found:           bool,
	duplicate:       bool,
	bound:           bool,
	phase:           Phase,
	published:       bool,
	armed:           bool,
	quarantined:     bool,
	waiting:         bool,
	reconciled:      bool,
	has_receipt:     bool,
	outcome:         Attempt_Outcome,
	fault:           Error,
	action:          Reconcile_Action,
	evidence:        policy.Evidence,
	position:        i64,
	committed:       i64,
	receipt:         i64,
	revision:        i64,
	generation:      i64,
	input_revision:  i64,
	result_revision: i64,
	sink:            string,
	token:           string,
	payload:         string,
}

@(private = "file")
view_of :: proc(snap: ^Snapshot, err: Error) -> View {
	v := View {
		err             = err,
		found           = snap.found,
		duplicate       = snap.duplicate,
		bound           = snap.bound,
		phase           = snap.phase,
		published       = snap.published,
		armed           = snap.armed,
		quarantined     = snap.quarantined,
		waiting         = snap.waiting,
		reconciled      = snap.reconciled,
		has_receipt     = snap.has_receipt,
		outcome         = snap.outcome,
		fault           = snap.fault,
		action          = snap.action,
		evidence        = snap.evidence,
		position        = snap.position,
		committed       = snap.committed,
		receipt         = snap.receipt,
		revision        = snap.revision,
		generation      = snap.generation,
		input_revision  = snap.input_revision,
		result_revision = snap.result_revision,
		sink            = snap.sink,
	}
	v.token = strings.clone(snap.token, context.temp_allocator)
	v.payload = strings.clone(string(snap.payload), context.temp_allocator)
	snapshot_destroy(snap)
	return v
}

// Names one event and the token that authorizes it.
@(private = "file")
Target :: struct {
	source:   string,
	event:    string,
	token:    string,
	position: i64,
}

@(private = "file")
Scene :: struct {
	root:     string,
	tg:       Target,
	revision: i64,
}

@(private = "file")
b_ident :: proc(source, event: string) -> Ident {
	return Ident{instance = BOUND_INSTANCE, source = source, event = event}
}

@(private = "file")
b_target :: proc(v: View, source, event: string) -> Target {
	return Target{source = source, event = event, token = v.token, position = v.position}
}

@(private = "file")
b_auth :: proc(tg: Target) -> Authority_Request {
	return Authority_Request{ident = b_ident(tg.source, tg.event), position = tg.position, token = tg.token}
}

@(private = "file")
b_root :: proc(t: ^testing.T) -> string {
	testing.expect(t, TEST_ROOT != "", "EVENTSTORE_TEST_ROOT must name a private absolute directory")
	b_counter += 1
	path := fmt.tprintf("%s/bound%d", TEST_ROOT, b_counter)
	made := ev_mkdirat(-2, strings.clone_to_cstring(path, context.temp_allocator), 0o700)
	testing.expect_value(t, made, 0)
	return path
}

@(private = "file")
b_default :: proc(t: ^testing.T) -> string {
	list := [3]policy.Binding {
		{source = FEED, sink = .Local_Sink_1, mode = .Skip},
		{source = QUEUE_SRC, sink = .Local_Sink_1, mode = .Queue},
		{source = OTHER, sink = .Local_Sink_2, mode = .Skip},
	}
	root := b_root(t)
	testing.expect_value(t, store_init_bound(root, BOUND_INSTANCE, list[:]), Error.None)
	return root
}

@(private = "file")
b_path :: proc(root, dir: string) -> string {
	return root if dir == "" else fmt.tprintf("%s/%s", root, dir)
}

@(private = "file")
b_put :: proc(root, dir, name: string, data: []u8, mode: u16 = 0o600) -> bool {
	fd, _, res := walk_dir(b_path(root, dir))
	if res != .Ok {
		return false
	}
	defer ev_close(fd)
	file, made := create_leaf(fd, name)
	if !made {
		return false
	}
	defer ev_close(file)
	_ = ev_fchmod(file, mode)
	return write_all(file, data)
}

@(private = "file")
b_read :: proc(root, dir, name: string, limit := 1 << 16) -> (data: string, found: bool) {
	fd, _, res := walk_dir(b_path(root, dir))
	if res != .Ok {
		return "", false
	}
	defer ev_close(fd)
	file, _ := open_leaf(fd, name, O_RDONLY)
	if file < 0 {
		return "", false
	}
	defer ev_close(file)
	buf := make([]u8, limit, context.temp_allocator)
	n, big, ok := read_all(file, buf)
	return string(buf[:n]), ok && !big
}

@(private = "file")
b_has :: proc(root, dir, name: string) -> bool {
	fd, _, res := walk_dir(b_path(root, dir))
	if res != .Ok {
		return false
	}
	defer ev_close(fd)
	exists, ok := leaf_exists(fd, name)
	return exists && ok
}

@(private = "file")
b_entries :: proc(root, dir: string) -> int {
	fd, _, res := walk_dir(b_path(root, dir))
	if res != .Ok {
		return -1
	}
	defer ev_close(fd)
	dup := posix.dup(posix.FD(fd))
	handle := posix.fdopendir(dup)
	if handle == nil {
		return -1
	}
	defer _ = posix.closedir(handle)
	posix.rewinddir(handle)
	n := 0
	for {
		item := posix.readdir(handle)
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

@(private = "file")
b_link :: proc(root, dir, from, to: string) -> bool {
	fd, _, res := walk_dir(b_path(root, dir))
	if res != .Ok {
		return false
	}
	defer ev_close(fd)
	a, b: Leaf
	return ev_linkat(fd, leaf_of(&a, from), fd, leaf_of(&b, to), 0) == 0
}

@(private = "file")
b_unlink :: proc(root, dir, name: string) -> bool {
	fd, _, res := walk_dir(b_path(root, dir))
	if res != .Ok {
		return false
	}
	defer ev_close(fd)
	l: Leaf
	return ev_unlinkat(fd, leaf_of(&l, name), 0) == 0
}

@(private = "file")
b_chmod :: proc(path: string, mode: u16, directory: bool) -> bool {
	flags: i32 = O_RDONLY | O_CLOEXEC
	if directory {
		flags |= O_DIRECTORY
	}
	fd := ev_openat(-2, strings.clone_to_cstring(path, context.temp_allocator), flags)
	if fd < 0 {
		return false
	}
	defer ev_close(fd)
	return ev_fchmod(fd, mode) == 0
}

@(private = "file")
b_stat :: proc(path: string) -> (mode: u16, ino: u64, ok: bool) {
	s: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &s) != .OK {
		return 0, 0, false
	}
	raw_mode := transmute(u16)s.st_mode
	return raw_mode & 0o7777, u64(s.st_ino), true
}

// Replaces the whole database file, as damage or a foreign file would.
@(private = "file")
b_rewrite_db :: proc(root: string, data: []u8) -> bool {
	path := fmt.tprintf("%s/%s", root, DB_LEAF)
	fd := ev_openat(-2, strings.clone_to_cstring(path, context.temp_allocator), O_WRONLY | OPEN_TRUNCATE | O_CLOEXEC)
	if fd < 0 {
		return false
	}
	defer ev_close(fd)
	return write_all(fd, data)
}

// The lowest free descriptor number. Equal before and after means no leak.
@(private = "file")
b_next_fd :: proc() -> i32 {
	fd := ev_openat(-2, "/dev/null", O_RDONLY | O_CLOEXEC)
	if fd >= 0 {
		ev_close(fd)
	}
	return fd
}

// Runs raw statements against a valid store the way damage or an interrupted
// writer would leave it. The first failure is returned.
@(private = "file")
b_sql :: proc(root, sql: string) -> Error {
	h: Handle
	if e := open_handle(&h, root, BOUND_INSTANCE, .Write); e != .None {
		return e
	}
	defer close_handle(&h)
	for statement in strings.split(sql, ";", context.temp_allocator) {
		if e := sql_execute(h.db, strings.clone_to_cstring(statement, context.temp_allocator)); e != .None {
			return e
		}
	}
	return .None
}

@(private = "file")
b_count :: proc(t: ^testing.T, root, sql: string) -> i64 {
	h: Handle
	testing.expect_value(t, open_handle(&h, root, BOUND_INSTANCE, .Read), Error.None)
	defer close_handle(&h)
	v, found, err := sql_int(h.db, strings.clone_to_cstring(sql, context.temp_allocator), nil)
	testing.expect(t, found && err == .None)
	return v
}

// The exact version 2 frame of one generation. The generation and sink are
// replaceable so a test can build a frame that is deliberately wrong.
@(private = "file")
b_frame :: proc(t: ^testing.T, root, source, event: string, generation: i64, sink: policy.Sink = .Local_Sink_1) -> []u8 {
	h: Handle
	testing.expect_value(t, open_handle(&h, root, BOUND_INSTANCE, .Read), Error.None)
	defer close_handle(&h)
	row: Row
	payload: [PAYLOAD_MAX]u8
	testing.expect_value(t, load_bound_row(&h, source, event, &row, payload[:]), Error.None)
	row.generation = generation
	row.sink = sink
	buf := make([]u8, policy.FRAME_MAX, context.temp_allocator)
	n, framed := bound_frame(&h, b_ident(source, event), &row, payload[:], buf)
	testing.expect(t, framed)
	return buf[:n]
}

@(private = "file")
b_receive :: proc(t: ^testing.T, root, source, event: string, position: i64, payload: string) -> View {
	b_files += 1
	leaf := fmt.tprintf("b%d.env", b_files)
	text := fmt.tprintf("noko-event 1\ninstance %s\nsource %s\nevent %s\ncursor %d\nlength %d\n%s", BOUND_INSTANCE, source, event, position, len(payload), payload)
	testing.expect(t, b_put(root, "inbox", leaf, transmute([]u8)text))
	snap, err := receive(root, Receive_Request{ident = b_ident(source, event), position = position, file = leaf})
	return view_of(&snap, err)
}

@(private = "file")
b_replay :: proc(root, source, event: string) -> View {
	snap, err := replay(root, b_ident(source, event))
	return view_of(&snap, err)
}

@(private = "file")
b_deliver :: proc(root: string, tg: Target, revision: i64, sink: string = SINK_ONE) -> View {
	snap, err := deliver_bound(root, Bound_Request{auth = b_auth(tg), sink = sink, revision = revision})
	return view_of(&snap, err)
}

@(private = "file")
b_ack :: proc(root: string, tg: Target, revision: i64, sink: string = SINK_ONE) -> View {
	snap, err := ack_bound(root, Bound_Request{auth = b_auth(tg), sink = sink, revision = revision})
	return view_of(&snap, err)
}

@(private = "file")
b_reconcile :: proc(root: string, tg: Target, revision: i64, action: Reconcile_Action, sink: string = SINK_ONE) -> View {
	snap, err := reconcile(root, Reconcile_Request{auth = b_auth(tg), sink = sink, revision = revision, action = action})
	return view_of(&snap, err)
}

// A fresh default store holding one pending event of the skip source.
@(private = "file")
b_pending :: proc(t: ^testing.T) -> (root: string, tg: Target) {
	root = b_default(t)
	rec := b_receive(t, root, FEED, "e1", 1, "hello")
	testing.expect_value(t, rec.err, Error.None)
	return root, b_target(rec, FEED, "e1")
}

@(private = "file")
b_owner_hex :: proc(generation: i64) -> string {
	return fmt.tprintf("0000000000000000%016x", u64(generation))
}

// Writes the durable state that a crash at the cut leaves for generation of
// the pending event with row_id.
@(private = "file")
b_simulate :: proc(t: ^testing.T, root: string, tg: Target, row_id, generation: i64, cut: Cut) {
	armed: i64 = 0
	if cut >= .Armed {
		armed = 1
	}
	sql := fmt.tprintf(
		"UPDATE meta SET next_generation=%d; INSERT INTO attempts(generation,row_id,owner,armed,outcome,closed,fault) VALUES(%d,%d,x'%s',%d,0,0,0); UPDATE events SET phase=1, generation=%d, revision=revision+%d WHERE row_id=%d",
		generation + 1,
		generation,
		row_id,
		b_owner_hex(generation),
		armed,
		generation,
		1 + armed,
		row_id,
	)
	testing.expect_value(t, b_sql(root, sql), Error.None)
	stage := fmt.tprintf(".stage-%s", tg.token)
	frame := b_frame(t, root, tg.source, tg.event, generation)
	switch cut {
	case .Issued, .Armed_Bare:
	case .Staged, .Armed:
		testing.expect(t, b_put(root, SINK_ONE_DIR, stage, frame))
	case .Linked:
		testing.expect(t, b_put(root, SINK_ONE_DIR, stage, frame))
		testing.expect(t, b_link(root, SINK_ONE_DIR, stage, tg.token))
	case .Synced:
		testing.expect(t, b_put(root, SINK_ONE_DIR, tg.token, frame))
	}
}

// A pending event whose first owner was lost at the cut. The next locked writer
// classifies the abandoned issue as uncertain, which is the state an operator sees.
@(private = "file")
b_scene :: proc(t: ^testing.T, cut: Cut) -> Scene {
	root, tg := b_pending(t)
	b_simulate(t, root, tg, 1, 1, cut)
	now := b_replay(root, tg.source, tg.event)
	testing.expect_value(t, now.err, Error.None)
	testing.expect_value(t, now.phase, Phase.Issued)
	lost := b_deliver(root, tg, now.revision)
	testing.expect_value(t, lost.err, Error.Uncertain)
	testing.expect_value(t, lost.phase, Phase.Uncertain)
	testing.expect_value(t, lost.fault, Error.Owner_Lost)
	testing.expect_value(t, lost.revision, now.revision + 1)
	return Scene{root = root, tg = tg, revision = lost.revision}
}

@(private = "file")
b_want :: proc(t: ^testing.T, v: View, err: Error, phase: Phase, loc := #caller_location) {
	testing.expect_value(t, v.err, err, loc)
	testing.expect_value(t, v.phase, phase, loc)
}

@(private = "file")
b_db :: proc(root: string) -> string {
	data, _ := b_read(root, "", DB_LEAF, DB_READ_LIMIT)
	return strings.clone(data, context.temp_allocator)
}

// Init and binding validation

@(test)
bound_init_validates_the_whole_binding_list_before_creating_anything :: proc(t: ^testing.T) {
	one := [1]policy.Binding{{source = FEED, sink = .Local_Sink_1, mode = .Skip}}
	duplicate := [2]policy.Binding{{source = FEED, sink = .Local_Sink_1, mode = .Skip}, {source = FEED, sink = .Local_Sink_2, mode = .Queue}}
	spaced := [1]policy.Binding{{source = "bad id", sink = .Local_Sink_1, mode = .Skip}}
	many: [policy.BINDINGS_MAX + 1]policy.Binding
	for i in 0 ..< len(many) {
		many[i] = policy.Binding {
			source = fmt.tprintf("s%02d", i),
			sink   = .Local_Sink_1,
			mode   = .Skip,
		}
	}
	lists := [?][]policy.Binding{one[:0], duplicate[:], spaced[:], many[:]}
	for list in lists {
		root := b_root(t)
		testing.expect_value(t, store_init_bound(root, BOUND_INSTANCE, list), Error.Invalid_Input)
		testing.expect_value(t, b_entries(root, ""), 0)
	}
	// The full allowed list is accepted.
	root := b_root(t)
	testing.expect_value(t, store_init_bound(root, BOUND_INSTANCE, many[:policy.BINDINGS_MAX]), Error.None)
	// A second init, an invalid instance and a missing store change nothing.
	testing.expect_value(t, store_init_bound(root, BOUND_INSTANCE, one[:]), Error.Unsafe_Store)
	testing.expect_value(t, store_init_bound(b_root(t), "bad id", one[:]), Error.Invalid_Input)
	testing.expect_value(t, store_init_bound(fmt.tprintf("%s/missing", TEST_ROOT), BOUND_INSTANCE, one[:]), Error.Missing_Store)
	testing.expect_value(t, store_init_bound("relative", BOUND_INSTANCE, one[:]), Error.Unsafe_Store)
}

@(test)
bound_init_pins_only_the_sinks_a_source_uses :: proc(t: ^testing.T) {
	one := [1]policy.Binding{{source = FEED, sink = .Local_Sink_1, mode = .Skip}}
	root := b_root(t)
	testing.expect_value(t, store_init_bound(root, BOUND_INSTANCE, one[:]), Error.None)
	format, ferr := store_format(root, BOUND_INSTANCE)
	testing.expect_value(t, ferr, Error.None)
	testing.expect_value(t, format, Format.Bound_V2)
	testing.expect(t, b_has(root, "sink", "sink-1") && !b_has(root, "sink", "sink-2"))
	testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM sinks"), 1)
	_, wrong := store_format(root, "other")
	testing.expect_value(t, wrong, Error.Wrong_Instance)
	// A source that was never bound cannot receive and is never guessed.
	stray := b_receive(t, root, "nobody", "e1", 1, "x")
	testing.expect_value(t, stray.err, Error.Unbound_Source)
	testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM events"), 0)
}

@(test)
bound_init_creates_distinct_private_sink_directories :: proc(t: ^testing.T) {
	root := b_default(t)
	mode1, ino1, ok1 := b_stat(fmt.tprintf("%s/%s", root, SINK_ONE_DIR))
	mode2, ino2, ok2 := b_stat(fmt.tprintf("%s/%s", root, SINK_TWO_DIR))
	testing.expect(t, ok1 && ok2)
	testing.expect_value(t, mode1, u16(0o700))
	testing.expect_value(t, mode2, u16(0o700))
	testing.expect(t, ino1 != ino2)
	dev_ino := b_count(t, root, "SELECT count(DISTINCT dev || ':' || ino) FROM sinks")
	testing.expect_value(t, dev_ino, 2)
	format, ferr := store_format(root, BOUND_INSTANCE)
	testing.expect_value(t, ferr, Error.None)
	testing.expect_value(t, format, Format.Bound_V2)
}

// Version 1 identity and compatibility

@(test)
bound_legacy_v1_keeps_its_binding_frame_and_refuses_reconciliation :: proc(t: ^testing.T) {
	root := b_root(t)
	testing.expect_value(t, store_init(root, BOUND_INSTANCE), Error.None)
	format, ferr := store_format(root, BOUND_INSTANCE)
	testing.expect_value(t, ferr, Error.None)
	testing.expect_value(t, format, Format.Legacy_V1)

	rec := b_receive(t, root, FEED, "e1", 1, "hello")
	testing.expect_value(t, rec.err, Error.None)
	testing.expect(t, !rec.bound && rec.revision == 0 && rec.sink == "" && rec.generation == 0)
	tg := b_target(rec, FEED, "e1")
	snap, derr := deliver(root, b_auth(tg))
	published := view_of(&snap, derr)
	b_want(t, published, .None, .Issued)
	testing.expect(t, published.published && !published.bound)

	// The frame, the leaf name and the directory are the R5 ones.
	want: [policy.FRAME_MAX]u8
	n, framed := policy.frame_write(
		want[:],
		policy.Frame_Fields{token = tg.token, instance = BOUND_INSTANCE, source = FEED, event = "e1", position = 1, payload = transmute([]u8)string("hello")},
	)
	testing.expect(t, framed)
	got, found := b_read(root, "sink", tg.token)
	testing.expect(t, found && got == string(want[:n]))
	testing.expect(t, strings.has_prefix(got, "noko-delivery 1\ntoken "))
	testing.expect(t, !b_has(root, "sink", "sink-1") && !b_has(root, "sink", "sink-2"))

	// Reconciliation, the v2 deliver and the v2 ack are unsupported and read only.
	before := b_db(root)
	rc := b_reconcile(root, tg, 1, .Retry)
	testing.expect_value(t, rc.err, Error.Unsupported)
	testing.expect(t, !rc.found && !rc.reconciled)
	bad := Target {
		source   = tg.source,
		event    = tg.event,
		token    = NO_TOKEN,
		position = 1,
	}
	testing.expect_value(t, b_reconcile(root, bad, 1, .Retry).err, Error.Wrong_Token)
	testing.expect_value(t, b_deliver(root, tg, 1).err, Error.Unsupported)
	testing.expect_value(t, b_ack(root, tg, 1).err, Error.Unsupported)
	testing.expect_value(t, b_db(root), before)
	re := b_replay(root, FEED, "e1")
	b_want(t, re, .None, .Issued)
	testing.expect(t, !re.bound && re.revision == 0 && re.sink == "")
	testing.expect_value(t, b_db(root), before)

	// The R5 ack still confirms and nothing was rewritten on read.
	ack_snap, aerr := ack(root, b_auth(tg))
	confirmed := view_of(&ack_snap, aerr)
	b_want(t, confirmed, .None, .Confirmed)
	testing.expect_value(t, confirmed.committed, 1)
}

@(test)
bound_stores_refuse_the_legacy_deliver_and_ack :: proc(t: ^testing.T) {
	root, tg := b_pending(t)
	snap, derr := deliver(root, b_auth(tg))
	legacy := view_of(&snap, derr)
	testing.expect_value(t, legacy.err, Error.Unsupported)
	testing.expect(t, !legacy.found)
	ack_snap, aerr := ack(root, b_auth(tg))
	legacy_ack := view_of(&ack_snap, aerr)
	testing.expect_value(t, legacy_ack.err, Error.Unsupported)
	still := b_replay(root, FEED, "e1")
	b_want(t, still, .None, .Pending)
	testing.expect_value(t, still.revision, 1)
	testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 0)
	testing.expect_value(t, b_entries(root, "sink"), 2)
}

// Receive, binding and overlap

@(test)
bound_receive_copies_the_binding_into_the_event :: proc(t: ^testing.T) {
	root := b_default(t)
	a := b_receive(t, root, FEED, "e1", 1, "alpha")
	o := b_receive(t, root, OTHER, "e1", 1, "beta")
	testing.expect_value(t, a.err, Error.None)
	testing.expect_value(t, o.err, Error.None)
	testing.expect(t, a.bound && a.sink == SINK_ONE && o.sink == SINK_TWO)
	testing.expect(t, a.revision == 1 && a.generation == 0 && !a.armed && a.outcome == .None && a.fault == .None)
	testing.expect(t, !a.waiting && !a.quarantined && !a.published && !a.has_receipt)
	// Sources share IDs and positions, yet tokens and cursors stay separate.
	testing.expect(t, a.token != o.token && a.committed == 0 && o.committed == 0)
	ro := b_target(o, OTHER, "e1")
	d := b_deliver(root, ro, 1, SINK_TWO)
	b_want(t, d, .None, .Issued)
	testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 0)
	testing.expect_value(t, b_entries(root, SINK_TWO_DIR), 1)
	k := b_ack(root, ro, d.revision, SINK_TWO)
	b_want(t, k, .None, .Confirmed)
	testing.expect_value(t, k.committed, 1)
	feed := b_replay(root, FEED, "e1")
	testing.expect(t, feed.phase == .Pending && feed.committed == 0 && feed.payload == "alpha")
	// An event of the other sink cannot be delivered through the first.
	wrong := b_deliver(root, b_target(a, FEED, "e1"), 1, SINK_TWO)
	testing.expect_value(t, wrong.err, Error.Wrong_Sink)
}

@(test)
bound_duplicates_and_conflicts_are_judged_before_overlap :: proc(t: ^testing.T) {
	root := b_default(t)
	first := b_receive(t, root, FEED, "e1", 1, "one")
	testing.expect_value(t, first.err, Error.None)
	dup := b_receive(t, root, FEED, "e1", 1, "one")
	testing.expect_value(t, dup.err, Error.None)
	testing.expect(t, dup.duplicate && dup.token == first.token && dup.revision == 1)
	testing.expect_value(t, b_receive(t, root, FEED, "e1", 1, "ONE").err, Error.Conflict)
	testing.expect_value(t, b_receive(t, root, FEED, "e1", 2, "one").err, Error.Conflict)
	testing.expect_value(t, b_receive(t, root, FEED, "e2", 1, "one").err, Error.Conflict)
	// The skip source refuses every overlap, once and again.
	testing.expect_value(t, b_receive(t, root, FEED, "e2", 2, "x").err, Error.Overlap)
	testing.expect_value(t, b_receive(t, root, FEED, "e2", 2, "x").err, Error.Overlap)
	testing.expect_value(t, b_receive(t, root, FEED, "e3", 3, "x").err, Error.Overlap)
	stored := b_replay(root, FEED, "e1")
	testing.expect(t, stored.token == first.token && stored.payload == "one" && stored.revision == 1)
	testing.expect_value(t, b_replay(root, FEED, "e2").err, Error.Unknown_Event)
	// Position at the signed limit is a gap, never a wrap.
	testing.expect_value(t, b_receive(t, root, OTHER, "far", max(i64), "x").err, Error.Gap)
}

@(test)
bound_queue_admits_one_waiter_and_promotes_it_with_the_head_confirmation :: proc(t: ^testing.T) {
	root := b_default(t)
	head := b_receive(t, root, QUEUE_SRC, "q1", 1, "one")
	testing.expect_value(t, head.err, Error.None)
	hd := b_target(head, QUEUE_SRC, "q1")
	// Only exactly head plus one waits. Gaps and further overlap are refused.
	testing.expect_value(t, b_receive(t, root, QUEUE_SRC, "q3", 3, "x").err, Error.Gap)
	waiter := b_receive(t, root, QUEUE_SRC, "q2", 2, "two")
	testing.expect_value(t, waiter.err, Error.None)
	testing.expect(t, waiter.waiting && waiter.revision == 1 && !waiter.duplicate)
	again := b_receive(t, root, QUEUE_SRC, "q2", 2, "two")
	testing.expect(t, again.err == .None && again.duplicate && again.waiting)
	testing.expect_value(t, b_receive(t, root, QUEUE_SRC, "q2", 2, "TWO").err, Error.Conflict)
	testing.expect_value(t, b_receive(t, root, QUEUE_SRC, "q3", 3, "x").err, Error.Overlap)
	testing.expect_value(t, b_receive(t, root, QUEUE_SRC, "q4", 4, "x").err, Error.Overlap)
	// Only the head may issue, ack or reconcile.
	wt := b_target(waiter, QUEUE_SRC, "q2")
	testing.expect_value(t, b_deliver(root, wt, 1).err, Error.Not_Head)
	testing.expect_value(t, b_ack(root, wt, 1).err, Error.Not_Head)
	testing.expect_value(t, b_reconcile(root, wt, 1, .Retry).err, Error.Not_Pending)
	testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 0)

	d := b_deliver(root, hd, 1)
	b_want(t, d, .None, .Issued)
	k := b_ack(root, hd, d.revision)
	b_want(t, k, .None, .Confirmed)
	// The waiter became the head in the same transaction, one revision later.
	promoted := b_replay(root, QUEUE_SRC, "q2")
	testing.expect(t, promoted.err == .None && !promoted.waiting && promoted.revision == 2 && promoted.phase == .Pending)
	testing.expect_value(t, promoted.committed, 1)
	next := b_receive(t, root, QUEUE_SRC, "q3", 3, "three")
	testing.expect(t, next.err == .None && next.waiting)
	pd := b_deliver(root, wt, 2)
	b_want(t, pd, .None, .Issued)
}

@(test)
bound_one_source_quarantine_never_blocks_another_source :: proc(t: ^testing.T) {
	sc := b_scene(t, .Armed_Bare)
	sealed := b_reconcile(sc.root, sc.tg, sc.revision, .Quarantine)
	testing.expect_value(t, sealed.err, Error.None)
	testing.expect(t, sealed.quarantined && sealed.phase == .Uncertain && sealed.reconciled)
	testing.expect_value(t, b_receive(t, sc.root, FEED, "e2", 2, "next").err, Error.Quarantined)
	// The other source and the queue source still make progress.
	for source in ([?]string{OTHER, QUEUE_SRC}) {
		rec := b_receive(t, sc.root, source, "e1", 1, "go")
		testing.expect_value(t, rec.err, Error.None)
		tg := b_target(rec, source, "e1")
		sink := SINK_TWO if source == OTHER else SINK_ONE
		d := b_deliver(sc.root, tg, rec.revision, sink)
		b_want(t, d, .None, .Issued)
		k := b_ack(sc.root, tg, d.revision, sink)
		b_want(t, k, .None, .Confirmed)
	}
	blocked := b_replay(sc.root, FEED, "e1")
	testing.expect(t, blocked.quarantined && blocked.committed == 0)
}

// Deliver, ack, permissions and revisions

@(test)
bound_deliver_and_ack_require_the_current_revision_sink_and_authority :: proc(t: ^testing.T) {
	root, tg := b_pending(t)
	stale := b_deliver(root, tg, 5)
	testing.expect(t, stale.err == .Stale_Revision && stale.found && stale.revision == 1 && stale.phase == .Pending)
	wrong_sink := b_deliver(root, tg, 1, SINK_TWO)
	testing.expect(t, wrong_sink.err == .Wrong_Sink && wrong_sink.found)
	testing.expect_value(t, b_deliver(root, tg, 1, "bad sink").err, Error.Invalid_Input)
	testing.expect_value(t, b_deliver(root, tg, 0).err, Error.Invalid_Input)
	testing.expect_value(t, b_deliver(root, tg, -3).err, Error.Invalid_Input)
	forged := tg
	forged.token = NO_TOKEN
	denied := b_deliver(root, forged, 1)
	testing.expect(t, denied.err == .Wrong_Token && !denied.found)
	moved := tg
	moved.position = 2
	testing.expect_value(t, b_deliver(root, moved, 1).err, Error.Wrong_Cursor)
	ghost := tg
	ghost.event = "nope"
	testing.expect_value(t, b_deliver(root, ghost, 1).err, Error.Unknown_Event)
	testing.expect_value(t, b_ack(root, tg, 1).err, Error.Not_Pending)
	testing.expect_value(t, b_ack(root, tg, 9).err, Error.Stale_Revision)
	testing.expect_value(t, b_ack(root, forged, 1).err, Error.Wrong_Token)
	// Every refusal left the event, the attempt history and the sink alone.
	still := b_replay(root, FEED, "e1")
	testing.expect(t, still.phase == .Pending && still.revision == 1 && still.generation == 0)
	testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM attempts"), 0)
	testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 0)
}

@(test)
bound_deliver_arms_before_linking_and_ack_confirms_exactly_once :: proc(t: ^testing.T) {
	root, tg := b_pending(t)
	d := b_deliver(root, tg, 1)
	b_want(t, d, .None, .Issued)
	// Issue, arm and the published mark are three separate committed revisions.
	testing.expect(t, d.published && d.armed && d.outcome == .Published && d.generation == 1 && d.revision == 4)
	testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 1)
	frame := b_frame(t, root, FEED, "e1", 1)
	got, found := b_read(root, SINK_ONE_DIR, tg.token)
	testing.expect(t, found && got == string(frame))
	testing.expect(t, strings.has_prefix(got, "noko-delivery 2\nstore "))
	testing.expect(t, strings.contains(got, "\nsink local-sink-1\ngeneration 1\n"))
	mode, _, mok := b_stat(fmt.tprintf("%s/%s/%s", root, SINK_ONE_DIR, tg.token))
	testing.expect(t, mok && mode == 0o600)

	// Exact repeats, even with an older revision, send nothing more.
	repeat := b_deliver(root, tg, 4)
	testing.expect(t, repeat.err == .None && repeat.duplicate && repeat.generation == 1 && repeat.revision == 4)
	late := b_deliver(root, tg, 1)
	testing.expect(t, late.err == .None && late.duplicate)
	testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 1)
	testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM attempts"), 1)

	before := b_db(root)
	testing.expect_value(t, b_replay(root, FEED, "e1").committed, 0)
	testing.expect_value(t, b_db(root), before)

	k := b_ack(root, tg, 4)
	b_want(t, k, .None, .Confirmed)
	testing.expect(t, k.committed == 1 && k.has_receipt && k.revision == 5 && k.generation == 1)
	again := b_ack(root, tg, 4)
	testing.expect(t, again.err == .None && again.duplicate && again.receipt == k.receipt && again.committed == 1)
	after := b_deliver(root, tg, 4)
	testing.expect(t, after.err == .None && after.duplicate && after.phase == .Confirmed)
	testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 1)
	joined := b_count(t, root, "SELECT count(*) FROM receipts r JOIN events e ON e.row_id=r.row_id WHERE r.generation=e.generation AND r.sink=e.sink")
	testing.expect_value(t, joined, 1)
	dup := b_receive(t, root, FEED, "e1", 1, "hello")
	testing.expect(t, dup.err == .None && dup.duplicate && dup.phase == .Confirmed)
}

// Interruption at every cut

@(test)
bound_owner_loss_at_every_cut_is_uncertain_and_never_publishes_again :: proc(t: ^testing.T) {
	for cut in ALL_CUTS {
		sc := b_scene(t, cut)
		blocked := b_deliver(sc.root, sc.tg, sc.revision)
		testing.expect_value(t, blocked.err, Error.Uncertain)
		testing.expect_value(t, blocked.revision, sc.revision)
		now := b_replay(sc.root, sc.tg.source, sc.tg.event)
		testing.expect(t, now.phase == .Uncertain && now.fault == .Owner_Lost && now.outcome == .Uncertain && now.generation == 1)
		testing.expect_value(t, now.armed, cut >= .Armed)
		// Loss never creates or removes the final leaf.
		testing.expect_value(t, b_has(sc.root, SINK_ONE_DIR, sc.tg.token), cut >= .Linked)
		testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM attempts"), 1)
		testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM receipts"), 0)
		testing.expect_value(t, now.committed, 0)
	}
}

@(test)
bound_reconcile_retry_is_granted_only_for_an_unarmed_clean_cut :: proc(t: ^testing.T) {
	for cut in ALL_CUTS {
		sc := b_scene(t, cut)
		before := b_db(sc.root)
		r := b_reconcile(sc.root, sc.tg, sc.revision, .Retry)
		if cut == .Issued {
			b_want(t, r, .None, .Pending)
			testing.expect(t, r.reconciled && r.action == .Retry && r.evidence == .Missing && !r.duplicate)
			testing.expect(t, r.input_revision == sc.revision && r.result_revision == sc.revision + 1 && r.revision == sc.revision + 1)
			testing.expect(t, r.committed == 0 && !r.has_receipt && !r.published)
			testing.expect_value(t, b_entries(sc.root, SINK_ONE_DIR), 0)
			continue
		}
		// Staged, armed, linked and synced cuts stay unresolved and unchanged.
		b_want(t, r, .Uncertain, .Uncertain)
		testing.expect(t, !r.reconciled && r.revision == sc.revision)
		testing.expect_value(t, b_db(sc.root), before)
	}
}

@(test)
bound_ack_after_every_cut_needs_a_durable_armed_final :: proc(t: ^testing.T) {
	for cut in ALL_CUTS {
		sc := b_scene(t, cut)
		k := b_ack(sc.root, sc.tg, sc.revision)
		if cut >= .Linked {
			b_want(t, k, .None, .Confirmed)
			testing.expect(t, k.committed == 1 && k.has_receipt && k.generation == 1 && k.revision == sc.revision + 1)
			// Only the known staging name of the same inode may be removed.
			testing.expect_value(t, b_entries(sc.root, SINK_ONE_DIR), 1)
			frame := b_frame(t, sc.root, FEED, "e1", 1)
			got, found := b_read(sc.root, SINK_ONE_DIR, sc.tg.token)
			testing.expect(t, found && got == string(frame))
			testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM attempts WHERE outcome=1"), 1)
			continue
		}
		b_want(t, k, .Evidence_Missing, .Uncertain)
		testing.expect(t, k.committed == 0 && !k.has_receipt)
		testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM receipts"), 0)
	}
}

@(test)
bound_staged_only_and_two_link_states_are_unknown_not_missing :: proc(t: ^testing.T) {
	staged := b_scene(t, .Staged)
	before := b_db(staged.root)
	stage_name := fmt.tprintf(".stage-%s", staged.tg.token)
	stage_bytes, _ := b_read(staged.root, SINK_ONE_DIR, stage_name)
	saved := strings.clone(stage_bytes, context.temp_allocator)
	testing.expect_value(t, b_ack(staged.root, staged.tg, staged.revision).err, Error.Evidence_Missing)
	testing.expect_value(t, b_reconcile(staged.root, staged.tg, staged.revision, .Retry).err, Error.Uncertain)
	testing.expect_value(t, b_reconcile(staged.root, staged.tg, staged.revision, .Quarantine).err, Error.Uncertain)
	after, _ := b_read(staged.root, SINK_ONE_DIR, stage_name)
	testing.expect(t, after == saved && len(saved) > 0)
	testing.expect_value(t, b_db(staged.root), before)

	// A published frame with a foreign hard link is not evidence either.
	linked := b_scene(t, .Synced)
	testing.expect(t, b_link(linked.root, SINK_ONE_DIR, linked.tg.token, "stray"))
	testing.expect_value(t, b_ack(linked.root, linked.tg, linked.revision).err, Error.Evidence_Missing)
	testing.expect_value(t, b_reconcile(linked.root, linked.tg, linked.revision, .Retry).err, Error.Uncertain)
	testing.expect_value(t, b_reconcile(linked.root, linked.tg, linked.revision, .Quarantine).err, Error.Uncertain)
	testing.expect(t, b_has(linked.root, SINK_ONE_DIR, "stray"))
	testing.expect(t, b_unlink(linked.root, SINK_ONE_DIR, "stray"))
	k := b_ack(linked.root, linked.tg, linked.revision)
	b_want(t, k, .None, .Confirmed)
}

@(test)
bound_a_final_without_a_durable_arm_is_an_inconsistent_history :: proc(t: ^testing.T) {
	sc := b_scene(t, .Issued)
	frame := b_frame(t, sc.root, FEED, "e1", 1)
	testing.expect(t, b_put(sc.root, SINK_ONE_DIR, sc.tg.token, frame))
	before := b_db(sc.root)
	testing.expect_value(t, b_ack(sc.root, sc.tg, sc.revision).err, Error.Evidence_Missing)
	// Verified bytes with an unarmed history are neither grantable nor sealable.
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Retry).err, Error.Uncertain)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Quarantine).err, Error.Uncertain)
	testing.expect_value(t, b_db(sc.root), before)
	got, found := b_read(sc.root, SINK_ONE_DIR, sc.tg.token)
	testing.expect(t, found && got == string(frame))
}

@(private = "file")
Variant :: enum u8 {
	Altered,
	Truncated,
	Trailing,
	Wrong_Generation,
	Wrong_Sink_Frame,
	Loose_Mode,
}

@(test)
bound_wrong_truncated_swapped_and_loose_frames_are_mismatch_and_only_quarantine_seals_them :: proc(t: ^testing.T) {
	for variant in Variant {
		sc := b_scene(t, .Armed_Bare)
		frame := b_frame(t, sc.root, FEED, "e1", 1)
		data := frame
		mode: u16 = 0o600
		switch variant {
		case .Altered:
			data = make([]u8, len(frame), context.temp_allocator)
			copy(data, frame)
			data[len(data) - 1] ~= 1
		case .Truncated:
			data = frame[:len(frame) - 1]
		case .Trailing:
			data = make([]u8, len(frame) + 1, context.temp_allocator)
			copy(data, frame)
			data[len(frame)] = 'x'
		case .Wrong_Generation:
			data = b_frame(t, sc.root, FEED, "e1", 2)
		case .Wrong_Sink_Frame:
			data = b_frame(t, sc.root, FEED, "e1", 1, .Local_Sink_2)
		case .Loose_Mode:
			mode = 0o644
		}
		testing.expect(t, b_put(sc.root, SINK_ONE_DIR, sc.tg.token, data, mode))
		saved := strings.clone(string(data), context.temp_allocator)
		before := b_db(sc.root)

		testing.expect_value(t, b_ack(sc.root, sc.tg, sc.revision).err, Error.Evidence_Mismatch)
		testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Retry).err, Error.Uncertain)
		testing.expect_value(t, b_db(sc.root), before)

		sealed := b_reconcile(sc.root, sc.tg, sc.revision, .Quarantine)
		b_want(t, sealed, .None, .Uncertain)
		testing.expect(t, sealed.quarantined && sealed.evidence == .Mismatch && sealed.action == .Quarantine)
		testing.expect(t, sealed.input_revision == sc.revision && sealed.result_revision == sc.revision + 1)
		// A dead letter keeps the bytes and the history and forbids delivery and ack.
		now := sealed.result_revision
		testing.expect_value(t, b_deliver(sc.root, sc.tg, now).err, Error.Quarantined)
		testing.expect_value(t, b_ack(sc.root, sc.tg, now).err, Error.Quarantined)
		testing.expect_value(t, b_reconcile(sc.root, sc.tg, now, .Retry).err, Error.Quarantined)
		testing.expect_value(t, b_reconcile(sc.root, sc.tg, now, .Quarantine).err, Error.Quarantined)
		kept, found := b_read(sc.root, SINK_ONE_DIR, sc.tg.token)
		testing.expect(t, found && kept == saved)
		testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM attempts"), 1)
		testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM receipts"), 0)
		repeat := b_reconcile(sc.root, sc.tg, sc.revision, .Quarantine)
		testing.expect(t, repeat.err == .None && repeat.duplicate && repeat.result_revision == now)
		testing.expect_value(t, b_replay(sc.root, FEED, "e1").committed, 0)
	}
}

@(test)
bound_a_deleted_final_after_an_armed_link_stays_unresolved_until_quarantined :: proc(t: ^testing.T) {
	sc := b_scene(t, .Synced)
	testing.expect(t, b_unlink(sc.root, SINK_ONE_DIR, sc.tg.token))
	before := b_db(sc.root)
	testing.expect_value(t, b_ack(sc.root, sc.tg, sc.revision).err, Error.Evidence_Missing)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Retry).err, Error.Uncertain)
	testing.expect_value(t, b_db(sc.root), before)
	// The history is armed, so absence alone never grants a second effect.
	testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM attempts WHERE armed=1"), 1)
	sealed := b_reconcile(sc.root, sc.tg, sc.revision, .Quarantine)
	testing.expect(t, sealed.err == .None && sealed.quarantined && sealed.evidence == .Missing)
	testing.expect_value(t, b_entries(sc.root, SINK_ONE_DIR), 0)
}

// Retry, idempotency and simultaneous writers

@(test)
bound_a_granted_retry_sends_nothing_and_a_separate_deliver_issues_one_fresh_generation :: proc(t: ^testing.T) {
	sc := b_scene(t, .Issued)
	grant := b_reconcile(sc.root, sc.tg, sc.revision, .Retry)
	b_want(t, grant, .None, .Pending)
	next := grant.result_revision
	// The grant sent nothing, confirmed nothing and moved no cursor.
	testing.expect_value(t, b_entries(sc.root, SINK_ONE_DIR), 0)
	testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM receipts"), 0)
	testing.expect_value(t, grant.committed, 0)
	// An exact repeat returns the historical decision. A changed request conflicts.
	repeat := b_reconcile(sc.root, sc.tg, sc.revision, .Retry)
	testing.expect(t, repeat.err == .None && repeat.duplicate && repeat.reconciled && repeat.result_revision == next && repeat.input_revision == sc.revision)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Quarantine).err, Error.Conflict)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Retry, SINK_TWO).err, Error.Conflict)
	// The old revision grants no authority to send.
	testing.expect_value(t, b_deliver(sc.root, sc.tg, sc.revision).err, Error.Stale_Revision)
	testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM attempts"), 1)
	// Retry is not a deliver. Only the new revision issues generation two.
	d := b_deliver(sc.root, sc.tg, next)
	b_want(t, d, .None, .Issued)
	testing.expect(t, d.published && d.armed && d.generation == 2 && d.revision == next + 3)
	// A second caller racing on the same revision sees the settled state, not a second effect.
	racer := b_deliver(sc.root, sc.tg, next)
	testing.expect(t, racer.err == .None && racer.duplicate && racer.generation == 2)
	testing.expect_value(t, b_entries(sc.root, SINK_ONE_DIR), 1)
	testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM attempts"), 2)
	testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM attempts WHERE outcome=1"), 1)
	testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM attempts WHERE outcome=2"), 1)
	// The historical result survives later progress and still grants nothing new.
	old := b_reconcile(sc.root, sc.tg, sc.revision, .Retry)
	testing.expect(t, old.err == .None && old.duplicate && old.result_revision == next)
	k := b_ack(sc.root, sc.tg, d.revision)
	b_want(t, k, .None, .Confirmed)
	testing.expect(t, k.generation == 2 && k.committed == 1)
	closed := b_reconcile(sc.root, sc.tg, k.revision, .Retry)
	testing.expect_value(t, closed.err, Error.Not_Pending)
	frame := b_frame(t, sc.root, FEED, "e1", 2)
	got, found := b_read(sc.root, SINK_ONE_DIR, sc.tg.token)
	testing.expect(t, found && got == string(frame))
}

@(test)
bound_stale_unauthorized_and_inapplicable_reconciliations_change_nothing :: proc(t: ^testing.T) {
	sc := b_scene(t, .Issued)
	before := b_db(sc.root)
	older := b_reconcile(sc.root, sc.tg, sc.revision - 1, .Retry)
	testing.expect(t, older.err == .Stale_Revision && older.found && older.revision == sc.revision)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision + 1, .Retry).err, Error.Stale_Revision)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Retry, SINK_TWO).err, Error.Wrong_Sink)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Retry, "bad sink").err, Error.Invalid_Input)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, 0, .Retry).err, Error.Invalid_Input)
	forged := sc.tg
	forged.token = NO_TOKEN
	// A wrong token reveals nothing, whatever else is wrong with the request.
	denied := b_reconcile(sc.root, forged, sc.revision + 9, .Retry, SINK_TWO)
	testing.expect(t, denied.err == .Wrong_Token && !denied.found)
	moved := sc.tg
	moved.position = 2
	testing.expect_value(t, b_reconcile(sc.root, moved, sc.revision, .Retry).err, Error.Wrong_Cursor)
	ghost := sc.tg
	ghost.event = "nope"
	testing.expect_value(t, b_reconcile(sc.root, ghost, sc.revision, .Retry).err, Error.Unknown_Event)
	testing.expect_value(t, b_db(sc.root), before)

	// Pending, issued and confirmed events are not uncertain.
	root, tg := b_pending(t)
	testing.expect_value(t, b_reconcile(root, tg, 1, .Retry).err, Error.Not_Pending)
	d := b_deliver(root, tg, 1)
	testing.expect_value(t, b_reconcile(root, tg, d.revision, .Retry).err, Error.Not_Pending)
	testing.expect_value(t, b_reconcile(root, tg, d.revision, .Quarantine).err, Error.Not_Pending)
	k := b_ack(root, tg, d.revision)
	testing.expect_value(t, b_reconcile(root, tg, k.revision, .Retry).err, Error.Not_Pending)
	testing.expect_value(t, b_replay(root, FEED, "e1").committed, 1)
}

@(test)
bound_a_live_owner_blocks_every_other_writer_and_loses_nothing :: proc(t: ^testing.T) {
	sc := b_scene(t, .Issued)
	holder: Handle
	testing.expect_value(t, open_handle(&holder, sc.root, BOUND_INSTANCE, .Write), Error.None)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Retry).err, Error.Busy)
	testing.expect_value(t, b_deliver(sc.root, sc.tg, sc.revision).err, Error.Busy)
	testing.expect_value(t, b_ack(sc.root, sc.tg, sc.revision).err, Error.Busy)
	testing.expect_value(t, b_replay(sc.root, FEED, "e1").err, Error.Busy)
	testing.expect_value(t, b_receive(t, sc.root, FEED, "e2", 2, "x").err, Error.Busy)
	close_handle(&holder)
	testing.expect_value(t, b_replay(sc.root, FEED, "e1").revision, sc.revision)
	grant := b_reconcile(sc.root, sc.tg, sc.revision, .Retry)
	b_want(t, grant, .None, .Pending)
	// A reader also blocks a writer, and the first decision stays the only one.
	reader: Handle
	testing.expect_value(t, open_handle(&reader, sc.root, BOUND_INSTANCE, .Read), Error.None)
	testing.expect_value(t, b_deliver(sc.root, sc.tg, grant.result_revision).err, Error.Busy)
	close_handle(&reader)
	d := b_deliver(sc.root, sc.tg, grant.result_revision)
	b_want(t, d, .None, .Issued)
}

@(test)
bound_cancellation_never_issues_confirms_or_reconciles :: proc(t: ^testing.T) {
	root, tg := b_pending(t)
	synced := b_scene(t, .Synced)
	uncertain := b_scene(t, .Issued)
	before := b_db(synced.root)
	// A failed check below must not leave the process flag raised for other tests.
	defer clear_cancel()
	request_cancel()
	cancelled := b_deliver(root, tg, 1)
	ack_cancelled := b_ack(synced.root, synced.tg, synced.revision)
	retry_cancelled := b_reconcile(uncertain.root, uncertain.tg, uncertain.revision, .Retry)
	clear_cancel()
	testing.expect(t, cancelled.err == .Cancelled && cancelled.phase == .Pending && cancelled.revision == 1)
	testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM attempts"), 0)
	testing.expect(t, ack_cancelled.err == .Cancelled && ack_cancelled.phase == .Uncertain && ack_cancelled.committed == 0)
	testing.expect_value(t, b_db(synced.root), before)
	testing.expect(t, retry_cancelled.err == .Cancelled && retry_cancelled.phase == .Uncertain)
	testing.expect_value(t, b_replay(uncertain.root, FEED, "e1").revision, uncertain.revision)
	// Without the flag every one of them proceeds.
	b_want(t, b_deliver(root, tg, 1), .None, .Issued)
	b_want(t, b_ack(synced.root, synced.tg, synced.revision), .None, .Confirmed)
	b_want(t, b_reconcile(uncertain.root, uncertain.tg, uncertain.revision, .Retry), .None, .Pending)
}

// Corruption, unsafe directories and boundaries

@(test)
bound_corrupt_and_unsupported_stores_are_refused_by_every_operation :: proc(t: ^testing.T) {
	// at_open is true when the open itself refuses the store. The token case
	// is only found when the damaged row is loaded, so an unrelated receive passes.
	Case :: struct {
		sql:     string,
		want:    Error,
		at_open: bool,
	}
	ignore := "PRAGMA ignore_check_constraints=1; "
	cases := [?]Case {
		{"UPDATE sources SET cursor=1", .Corrupt, true},
		{"UPDATE attempts SET armed=0", .Corrupt, true},
		{"UPDATE attempts SET outcome=0", .Corrupt, true},
		{"UPDATE attempts SET closed=0", .Corrupt, true},
		{"DELETE FROM attempts", .Corrupt, true},
		{"UPDATE events SET generation=7", .Corrupt, true},
		{"UPDATE events SET quarantined=1", .Corrupt, true},
		{"UPDATE events SET published=0", .Corrupt, true},
		{"UPDATE events SET phase=3", .Corrupt, true},
		{"UPDATE events SET token='zz'", .Corrupt, false},
		{"INSERT INTO receipts(row_id,generation,sink) VALUES(1,1,'local-sink-1')", .Corrupt, true},
		{"UPDATE bindings SET sink='local-sink-2' WHERE source='feed'", .Corrupt, true},
		{"DELETE FROM sinks WHERE sink='local-sink-2'", .Corrupt, true},
		{"UPDATE meta SET authority=x'00'", .Corrupt, true},
		{"UPDATE meta SET instance=''", .Corrupt, true},
		{"PRAGMA application_id=7", .Corrupt, true},
		{"CREATE TABLE extra(x)", .Corrupt, true},
		{"CREATE VIEW stray_view AS SELECT 1", .Corrupt, true},
		{"INSERT INTO reconciliations(row_id,input_revision,action,sink,token,position,evidence,result_revision) VALUES(1,2,0,'local-sink-1','00000000000000000000000000000000',1,0,3)", .Corrupt, true},
		// A version 1 number over version 2 tables is a mixed format.
		{"UPDATE meta SET version=1", .Corrupt, true},
		{"UPDATE meta SET version=3", .Unsupported, true},
	}
	for c in cases {
		root, tg := b_pending(t)
		d := b_deliver(root, tg, 1)
		testing.expect_value(t, d.err, Error.None)
		testing.expect_value(t, b_sql(root, strings.concatenate({ignore, c.sql}, context.temp_allocator)), Error.None)
		testing.expectf(t, b_replay(root, FEED, "e1").err == c.want, "replay after %q", c.sql)
		testing.expectf(t, b_ack(root, tg, d.revision).err == c.want, "ack after %q", c.sql)
		testing.expectf(t, b_deliver(root, tg, d.revision).err == c.want, "deliver after %q", c.sql)
		testing.expectf(t, b_reconcile(root, tg, d.revision, .Retry).err == c.want, "reconcile after %q", c.sql)
		if c.at_open {
			testing.expectf(t, b_receive(t, root, OTHER, "e1", 1, "x").err == c.want, "receive after %q", c.sql)
		}
		testing.expectf(t, b_entries(root, SINK_ONE_DIR) == 1, "sink changed after %q", c.sql)
	}
}

@(test)
bound_damaged_database_files_are_refused_without_recreation :: proc(t: ^testing.T) {
	header := "SQLite format 3\x00"
	garbage := "this is not a database, only text that is long enough to look like a file"
	empty: [0]u8
	images := [?]string{header, garbage, string(empty[:])}
	for image in images {
		root, tg := b_pending(t)
		testing.expect(t, b_rewrite_db(root, transmute([]u8)image))
		testing.expect(t, b_replay(root, FEED, "e1").err != .None)
		testing.expect(t, b_deliver(root, tg, 1).err != .None)
		testing.expect(t, b_reconcile(root, tg, 1, .Retry).err != .None)
		testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 0)
		testing.expect(t, b_has(root, "", DB_LEAF))
	}
}

@(test)
bound_unsafe_stores_and_sinks_are_refused_before_any_effect :: proc(t: ^testing.T) {
	// A loosened sink directory.
	root, tg := b_pending(t)
	dir := fmt.tprintf("%s/%s", root, SINK_ONE_DIR)
	testing.expect(t, b_chmod(dir, 0o755, true))
	testing.expect_value(t, b_deliver(root, tg, 1).err, Error.Unsafe_Store)
	testing.expect(t, b_chmod(dir, 0o700, true))
	testing.expect_value(t, b_replay(root, FEED, "e1").revision, 1)
	testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM attempts"), 0)

	// A substituted directory has another identity than the pinned one.
	swap_root, swap_tg := b_pending(t)
	testing.expect(t, posix.rename(strings.clone_to_cstring(fmt.tprintf("%s/%s", swap_root, SINK_ONE_DIR), context.temp_allocator), strings.clone_to_cstring(fmt.tprintf("%s/sink/old", swap_root), context.temp_allocator)) == 0)
	testing.expect_value(t, ev_mkdirat(-2, strings.clone_to_cstring(fmt.tprintf("%s/%s", swap_root, SINK_ONE_DIR), context.temp_allocator), 0o700), 0)
	testing.expect_value(t, b_deliver(swap_root, swap_tg, 1).err, Error.Unsafe_Store)
	testing.expect_value(t, b_entries(swap_root, SINK_ONE_DIR), 0)
	testing.expect_value(t, b_entries(swap_root, "sink/old"), 0)
	testing.expect_value(t, b_count(t, swap_root, "SELECT count(*) FROM attempts"), 0)

	// A pin that no longer matches the directory.
	pin_root, pin_tg := b_pending(t)
	// No directory has inode 0. A neighbouring number can belong to the other
	// sink and would break the unique pin constraint instead.
	testing.expect_value(t, b_sql(pin_root, "UPDATE sinks SET ino=0 WHERE sink='local-sink-1'"), Error.None)
	testing.expect_value(t, b_deliver(pin_root, pin_tg, 1).err, Error.Unsafe_Store)
	testing.expect_value(t, b_count(t, pin_root, "SELECT count(*) FROM attempts"), 0)

	// A missing sink directory is not recreated.
	gone_root, gone_tg := b_pending(t)
	gone_dir, _, gone_res := walk_dir(fmt.tprintf("%s/sink", gone_root))
	testing.expect_value(t, gone_res, Walk_Result.Ok)
	leaf: Leaf
	testing.expect_value(t, ev_unlinkat(gone_dir, leaf_of(&leaf, "sink-1"), AT_REMOVEDIR), 0)
	ev_close(gone_dir)
	testing.expect_value(t, b_deliver(gone_root, gone_tg, 1).err, Error.Missing_Store)
	testing.expect(t, !b_has(gone_root, "sink", "sink-1"))

	// A foreign root entry, a loosened root and a loosened database.
	extra_root, extra_tg := b_pending(t)
	testing.expect(t, b_put(extra_root, "", "stray", transmute([]u8)string("x")))
	testing.expect_value(t, b_replay(extra_root, FEED, "e1").err, Error.Unsafe_Store)
	testing.expect_value(t, b_deliver(extra_root, extra_tg, 1).err, Error.Unsafe_Store)
	open_root, open_tg := b_pending(t)
	testing.expect(t, b_chmod(open_root, 0o755, true))
	testing.expect_value(t, b_replay(open_root, FEED, "e1").err, Error.Unsafe_Store)
	testing.expect_value(t, b_deliver(open_root, open_tg, 1).err, Error.Unsafe_Store)
	testing.expect(t, b_chmod(open_root, 0o700, true))
	testing.expect_value(t, b_replay(open_root, FEED, "e1").err, Error.None)
	db_root, db_tg := b_pending(t)
	testing.expect(t, b_chmod(fmt.tprintf("%s/%s", db_root, DB_LEAF), 0o644, false))
	testing.expect_value(t, b_replay(db_root, FEED, "e1").err, Error.Unsafe_Store)
	testing.expect_value(t, b_deliver(db_root, db_tg, 1).err, Error.Unsafe_Store)
}

@(test)
bound_an_occupied_final_or_stage_is_never_replaced_and_issues_nothing :: proc(t: ^testing.T) {
	root, tg := b_pending(t)
	testing.expect(t, b_put(root, SINK_ONE_DIR, tg.token, transmute([]u8)string("squatter")))
	testing.expect_value(t, b_deliver(root, tg, 1).err, Error.Unsafe_Store)
	kept, found := b_read(root, SINK_ONE_DIR, tg.token)
	testing.expect(t, found && kept == "squatter")
	testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM attempts"), 0)
	testing.expect_value(t, b_replay(root, FEED, "e1").revision, 1)

	stage_root, stage_tg := b_pending(t)
	stage := fmt.tprintf(".stage-%s", stage_tg.token)
	testing.expect(t, b_put(stage_root, SINK_ONE_DIR, stage, transmute([]u8)string("old stage")))
	testing.expect_value(t, b_deliver(stage_root, stage_tg, 1).err, Error.Unsafe_Store)
	old, old_found := b_read(stage_root, SINK_ONE_DIR, stage)
	testing.expect(t, old_found && old == "old stage")
	testing.expect_value(t, b_count(t, stage_root, "SELECT count(*) FROM attempts"), 0)
}

@(test)
bound_a_hot_journal_is_never_repaired_by_a_reader :: proc(t: ^testing.T) {
	sc := b_scene(t, .Synced)
	journal := "events.db-journal"
	note := "not a journal that sqlite would roll back"
	testing.expect(t, b_put(sc.root, "", journal, transmute([]u8)note))
	before := b_db(sc.root)
	testing.expect_value(t, b_replay(sc.root, FEED, "e1").err, Error.Unsafe_Store)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Retry).err, Error.Unsafe_Store)
	testing.expect_value(t, b_db(sc.root), before)
	kept, found := b_read(sc.root, "", journal)
	testing.expect(t, found && kept == note)
	testing.expect(t, b_unlink(sc.root, "", journal))
	testing.expect_value(t, b_replay(sc.root, FEED, "e1").err, Error.None)
}

// A process lost inside its transaction leaves a journal whose header was never
// synced. Its first bytes are still zero, so SQLite does not roll it back.
@(test)
bound_a_writer_retires_an_unsynced_journal_without_a_change_of_its_own :: proc(t: ^testing.T) {
	sc := b_scene(t, .Issued)
	journal := "events.db-journal"
	unsynced: [512]u8
	before := b_db(sc.root)
	testing.expect(t, b_put(sc.root, "", journal, unsynced[:]))
	testing.expect_value(t, b_replay(sc.root, FEED, "e1").err, Error.Unsafe_Store)
	testing.expect_value(t, b_reconcile(sc.root, sc.tg, sc.revision, .Retry).err, Error.Unsafe_Store)
	after_read, still_present := b_read(sc.root, "", journal)
	testing.expect(t, still_present && after_read == string(unsynced[:]))
	stranger := sc.tg
	stranger.token = strings.repeat("f", TOKEN_LEN, context.temp_allocator)
	testing.expect_value(t, b_deliver(sc.root, stranger, sc.revision).err, Error.Wrong_Token)
	kept, found := b_read(sc.root, "", journal)
	testing.expect(t, found && kept == string(unsynced[:]))
	testing.expect_value(t, b_db(sc.root), before)
	// The deliver is refused and writes nothing, but it is a locked writer.
	testing.expect_value(t, b_deliver(sc.root, sc.tg, sc.revision).err, Error.Uncertain)
	_, left := b_read(sc.root, "", journal)
	testing.expect(t, !left)
	testing.expect_value(t, b_db(sc.root), before)
	granted := b_reconcile(sc.root, sc.tg, sc.revision, .Retry)
	b_want(t, granted, .None, .Pending)
	testing.expect_value(t, granted.result_revision, sc.revision + 1)
}

@(test)
bound_revision_generation_and_row_limits_refuse_before_wrapping :: proc(t: ^testing.T) {
	// Issue needs room for three increments.
	room_root, room_tg := b_pending(t)
	testing.expect_value(t, b_sql(room_root, fmt.tprintf("UPDATE events SET revision=%d", max(i64) - 4)), Error.None)
	tight := b_deliver(room_root, room_tg, max(i64) - 4)
	testing.expect_value(t, tight.err, Error.Exhausted)
	testing.expect_value(t, b_count(t, room_root, "SELECT count(*) FROM attempts"), 0)
	testing.expect_value(t, b_sql(room_root, fmt.tprintf("UPDATE events SET revision=%d", max(i64) - 5)), Error.None)
	fits := b_deliver(room_root, room_tg, max(i64) - 5)
	b_want(t, fits, .None, .Issued)
	testing.expect_value(t, fits.revision, max(i64) - 2)

	// A lost owner cannot be classified past the last revision.
	lost_root, lost_tg := b_pending(t)
	b_simulate(t, lost_root, lost_tg, 1, 1, .Armed)
	testing.expect_value(t, b_sql(lost_root, "UPDATE events SET revision=" + REVISION_LIMIT), Error.None)
	lost := b_deliver(lost_root, lost_tg, max(i64))
	testing.expect_value(t, lost.err, Error.Exhausted)
	testing.expect_value(t, b_replay(lost_root, FEED, "e1").phase, Phase.Issued)

	// A decision cannot be recorded past the last revision either.
	sc := b_scene(t, .Issued)
	testing.expect_value(t, b_sql(sc.root, "UPDATE events SET revision=" + REVISION_LIMIT), Error.None)
	grant := b_reconcile(sc.root, sc.tg, max(i64), .Retry)
	testing.expect_value(t, grant.err, Error.Exhausted)
	testing.expect_value(t, b_replay(sc.root, FEED, "e1").phase, Phase.Uncertain)
	testing.expect_value(t, b_count(t, sc.root, "SELECT count(*) FROM reconciliations"), 0)

	// The generation and row counters never wrap.
	gen_root, gen_tg := b_pending(t)
	testing.expect_value(t, b_sql(gen_root, "UPDATE meta SET next_generation=" + REVISION_LIMIT), Error.None)
	testing.expect_value(t, b_deliver(gen_root, gen_tg, 1).err, Error.Corrupt)
	testing.expect_value(t, b_count(t, gen_root, "SELECT count(*) FROM attempts"), 0)
	row_root := b_default(t)
	testing.expect_value(t, b_sql(row_root, "UPDATE meta SET next_row=" + REVISION_LIMIT), Error.None)
	testing.expect_value(t, b_receive(t, row_root, FEED, "e1", 1, "x").err, Error.Corrupt)
	testing.expect_value(t, b_count(t, row_root, "SELECT count(*) FROM events"), 0)
}

@(test)
bound_replay_reports_attempt_state_and_keeps_the_first_fault :: proc(t: ^testing.T) {
	root, tg := b_pending(t)
	b_simulate(t, root, tg, 1, 1, .Armed)
	testing.expect_value(t, b_sql(root, fmt.tprintf("UPDATE events SET fault=%d", i64(Error.Storage))), Error.None)
	issued := b_replay(root, FEED, "e1")
	testing.expect(t, issued.armed && issued.outcome == .Open && issued.generation == 1 && issued.fault == .Storage)
	lost := b_deliver(root, tg, issued.revision)
	testing.expect_value(t, lost.err, Error.Uncertain)
	// The event keeps its first fault. The attempt records the owner loss.
	testing.expect_value(t, lost.fault, Error.Storage)
	owner_lost := b_count(t, root, fmt.tprintf("SELECT count(*) FROM attempts WHERE fault=%d", i64(Error.Owner_Lost)))
	testing.expect_value(t, owner_lost, 1)
	before := b_db(root)
	first := b_replay(root, FEED, "e1")
	second := b_replay(root, FEED, "e1")
	testing.expect(t, first.err == .None && first.outcome == .Uncertain && first.armed && first.revision == lost.revision)
	testing.expect(t, first.revision == second.revision && first.fault == second.fault && first.token == second.token)
	testing.expect_value(t, b_db(root), before)
	testing.expect(t, first.sink == SINK_ONE && first.payload == "hello" && first.position == 1)
}

// Allocation and descriptor balance

@(private = "file")
Bound_Fail_After :: struct {
	remaining: int,
}

@(private = "file")
bound_fail_after_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	state := (^Bound_Fail_After)(data)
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
bound_a_failed_copy_after_a_commit_is_recovered_by_an_exact_repeat :: proc(t: ^testing.T) {
	failing := Bound_Fail_After{remaining = 0}
	allocator := runtime.Allocator {
		procedure = bound_fail_after_proc,
		data      = &failing,
	}
	// Reconcile: the grant commits, the reply is lost, the repeat returns it.
	sc := b_scene(t, .Issued)
	_, rerr := reconcile(sc.root, Reconcile_Request{auth = b_auth(sc.tg), sink = SINK_ONE, revision = sc.revision, action = .Retry}, allocator)
	testing.expect_value(t, rerr, Error.Out_Of_Memory)
	pending := b_replay(sc.root, FEED, "e1")
	b_want(t, pending, .None, .Pending)
	testing.expect_value(t, pending.revision, sc.revision + 1)
	repeat := b_reconcile(sc.root, sc.tg, sc.revision, .Retry)
	testing.expect(t, repeat.err == .None && repeat.duplicate && repeat.result_revision == sc.revision + 1)

	// Deliver: the effect is published once, the repeat reports it, ack confirms.
	root, tg := b_pending(t)
	failing.remaining = 0
	_, derr := deliver_bound(root, Bound_Request{auth = b_auth(tg), sink = SINK_ONE, revision = 1}, allocator)
	testing.expect_value(t, derr, Error.Out_Of_Memory)
	published := b_replay(root, FEED, "e1")
	testing.expect(t, published.phase == .Issued && published.published && published.revision == 4)
	again := b_deliver(root, tg, 1)
	testing.expect(t, again.err == .None && again.duplicate)
	testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 1)
	testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM attempts"), 1)

	// Ack: the confirmation commits once and the repeat returns the same receipt.
	failing.remaining = 0
	_, aerr := ack_bound(root, Bound_Request{auth = b_auth(tg), sink = SINK_ONE, revision = 4}, allocator)
	testing.expect_value(t, aerr, Error.Out_Of_Memory)
	k := b_ack(root, tg, 4)
	testing.expect(t, k.err == .None && k.duplicate && k.phase == .Confirmed && k.committed == 1)
	testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM receipts"), 1)

	// Read-only replay reports every budget and never half fills a result.
	for budget in 0 ..< 12 {
		limited := Bound_Fail_After{remaining = budget}
		limited_allocator := runtime.Allocator {
			procedure = bound_fail_after_proc,
			data      = &limited,
		}
		snap, err := replay(root, b_ident(FEED, "e1"), limited_allocator)
		if err == .None {
			snapshot_destroy(&snap)
			break
		}
		testing.expect_value(t, err, Error.Out_Of_Memory)
		testing.expect_value(t, snap.token, "")
	}
}

@(test)
bound_operations_balance_allocations_and_descriptors_on_every_path :: proc(t: ^testing.T) {
	root, tg := b_pending(t)
	uncertain := b_scene(t, .Issued)
	forged := tg
	forged.token = NO_TOKEN
	fds := b_next_fd()
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		// Refusals first, then every success path.
		_ = b_replay(root, FEED, "e1")
		_ = b_replay(root, FEED, "missing")
		_ = b_deliver(root, forged, 1)
		_ = b_deliver(root, tg, 9)
		_ = b_deliver(root, tg, 1, SINK_TWO)
		_ = b_ack(root, tg, 1)
		_ = b_reconcile(root, tg, 1, .Retry)
		_ = b_reconcile(uncertain.root, uncertain.tg, uncertain.revision + 5, .Retry)
		_ = b_reconcile(uncertain.root, uncertain.tg, uncertain.revision, .Retry)
		_ = b_reconcile(uncertain.root, uncertain.tg, uncertain.revision, .Retry)
		_ = b_reconcile(uncertain.root, uncertain.tg, uncertain.revision, .Quarantine)
		d := b_deliver(root, tg, 1)
		_ = b_deliver(root, tg, d.revision)
		k := b_ack(root, tg, d.revision)
		_ = b_ack(root, tg, d.revision)
		_ = b_deliver(root, tg, k.revision)
		_ = b_replay(root, FEED, "e1")
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
	testing.expect_value(t, b_next_fd(), fds)
}

// Failed COMMITs need the fault build; set_fault is in store_darwin_test.odin.
when EVENTSTORE_FAULTS {
	@(test)
	bound_commits_that_cannot_be_ended_report_no_success_and_retry_once :: proc(t: ^testing.T) {
		defer clear_fault()
		// Receive.
		root := b_default(t)
		set_fault("stuck@commit-receive")
		none := b_receive(t, root, FEED, "e1", 1, "hello")
		clear_fault()
		testing.expect(t, none.err == .Storage && !none.found)
		rec := b_receive(t, root, FEED, "e1", 1, "hello")
		testing.expect(t, rec.err == .None && !rec.duplicate)
		tg := b_target(rec, FEED, "e1")

		// Issue: nothing is staged or linked.
		set_fault("stuck@commit-issue")
		issue := b_deliver(root, tg, 1)
		clear_fault()
		testing.expect_value(t, issue.err, Error.Storage)
		testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 0)
		still := b_replay(root, FEED, "e1")
		testing.expect(t, still.phase == .Pending && still.revision == 1)

		// Arm: the issue is durable, the stage is removed and nothing is linked.
		set_fault("stuck@commit-arm")
		arm := b_deliver(root, tg, 1)
		clear_fault()
		testing.expect_value(t, arm.err, Error.Storage)
		testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 0)
		issued := b_replay(root, FEED, "e1")
		testing.expect(t, issued.phase == .Issued && !issued.armed && issued.revision == 2)
		lost := b_deliver(root, tg, 2)
		testing.expect(t, lost.err == .Uncertain && lost.revision == 3)

		// Marking the lost owner and granting the retry fail the same way.
		set_fault("stuck@commit-reconcile")
		refused := b_reconcile(root, tg, 3, .Retry)
		clear_fault()
		testing.expect_value(t, refused.err, Error.Storage)
		testing.expect(t, b_replay(root, FEED, "e1").phase == .Uncertain)
		granted := b_reconcile(root, tg, 3, .Retry)
		b_want(t, granted, .None, .Pending)

		// Mark: the link exists, and is confirmed later without a second one.
		set_fault("stuck@commit-mark")
		mark := b_deliver(root, tg, granted.revision)
		clear_fault()
		testing.expect_value(t, mark.err, Error.Uncertain)
		testing.expect(t, !mark.found)
		linked := b_replay(root, FEED, "e1")
		testing.expect(t, linked.phase == .Issued && linked.armed && !linked.published)
		testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 1)
		set_fault("stuck@commit-uncertain")
		unmarked := b_deliver(root, tg, linked.revision)
		clear_fault()
		testing.expect_value(t, unmarked.err, Error.Storage)
		testing.expect_value(t, b_replay(root, FEED, "e1").revision, linked.revision)
		marked := b_deliver(root, tg, linked.revision)
		testing.expect_value(t, marked.err, Error.Uncertain)

		// Confirmation.
		set_fault("stuck@commit-ack")
		ack0 := b_ack(root, tg, marked.revision)
		clear_fault()
		testing.expect_value(t, ack0.err, Error.Storage)
		testing.expect_value(t, b_replay(root, FEED, "e1").committed, 0)
		ack1 := b_ack(root, tg, marked.revision)
		b_want(t, ack1, .None, .Confirmed)
		testing.expect_value(t, ack1.committed, 1)
		testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 1)
	}

	@(test)
	durable_bound_commits_reported_failed_recover_once :: proc(t: ^testing.T) {
		defer clear_fault()
		root := b_default(t)
		set_fault("lost@commit-receive")
		rec := b_receive(t, root, FEED, "e1", 1, "hello")
		clear_fault()
		testing.expect(t, rec.err == .None && !rec.duplicate)
		tg := b_target(rec, FEED, "e1")
		revision := i64(1)
		for point in ([?]string{"lost@commit-issue", "lost@commit-arm", "lost@commit-mark"}) {
			root = b_default(t)
			tg = b_target(b_receive(t, root, FEED, "e1", 1, "hello"), FEED, "e1")
			set_fault(point)
			done := b_deliver(root, tg, 1)
			clear_fault()
			testing.expectf(t, done.err == .None && done.published && done.armed && done.revision == 4, "%s: %v", point, done.err)
			again := b_deliver(root, tg, 1)
			testing.expect(t, again.err == .None && again.duplicate)
			testing.expect_value(t, b_entries(root, SINK_ONE_DIR), 1)
			testing.expect_value(t, b_count(t, root, "SELECT count(*) FROM attempts"), 1)
			revision = done.revision
		}
		set_fault("lost@commit-ack")
		acked := b_ack(root, tg, revision)
		clear_fault()
		b_want(t, acked, .None, .Confirmed)
		testing.expect_value(t, acked.committed, 1)
		repeat := b_ack(root, tg, revision)
		testing.expect(t, repeat.err == .None && repeat.duplicate && repeat.committed == 1)
	}
}
