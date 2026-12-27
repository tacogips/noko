#+test
#+build darwin
package devicelocal

import wd ".."
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

// The gate supplies one private directory per run.
@(private = "file")
TEST_ROOT :: #config(WEBDEVICE_TEST_ROOT, "")
@(private = "file")
ORIGIN :: "http://127.0.0.1:40001"

@(private = "file")
fresh_root :: proc(t: ^testing.T, name: string) -> (string, bool) {
	if !testing.expect(t, TEST_ROOT != "", "WEBDEVICE_TEST_ROOT is required") {return "", false}
	root := fmt.tprintf("%s/%s", TEST_ROOT, name)
	path := strings.clone_to_cstring(root, context.temp_allocator)
	made := posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK
	return root, testing.expect(t, made, "a fresh private root is required")
}

@(private = "file")
opened :: proc(t: ^testing.T, root: string, policy := wd.DEFAULT_POLICY) -> (^Store, bool) {
	s, err := open(root, ORIGIN, policy)
	return s, testing.expect_value(t, err, wd.Error.None)
}

@(test)
exchange_is_durable_and_single_use :: proc(t: ^testing.T) {
	root := fresh_root(t, "exchange") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	started, err := start(s, 100)
	testing.expect_value(t, err, wd.Error.None)
	id, secret := string(started.id[:]), string(started.secret[:])
	testing.expect(t, wd.valid_token(id) && wd.valid_token(secret) && id != secret)
	for c in started.code {testing.expect(t, c < 'a' || c > 'z')}
	close(s)

	// The pending record survives a reopen and the approval comes from a
	// second handle, as the seam does.
	s, ok = opened(t, root)
	if !ok {return}
	defer close(s)
	pending, poll_err := poll(s, id, secret, 101)
	testing.expect(t, poll_err == .None && pending.state == .Pending && pending.user_len == 0)
	code, info_err := info(s, id, 101)
	testing.expect(t, info_err == .None && code == started.code)
	seam, seam_err := attach(root)
	testing.expect_value(t, seam_err, wd.Error.None)
	testing.expect_value(t, approve_device(seam, id, "kim", 102), wd.Error.None)
	close(seam)
	granted, granted_err := poll(s, id, secret, 103)
	testing.expect_value(t, granted_err, wd.Error.None)
	testing.expect(t, granted.state == .Authorized && polled_user(&granted) == "kim")
	testing.expect(t, wd.valid_token(string(granted.token[:])))
	_, again := poll(s, id, secret, 103)
	testing.expect_value(t, again, wd.Error.Expired)

	data, read_err := os.read_entire_file(fmt.tprintf("%s/%s", root, DATABASE_NAME), context.temp_allocator)
	testing.expect(t, read_err == nil && len(data) > 0)
	testing.expect(t, strings.contains(string(data), id))
	testing.expect(t, !strings.contains(string(data), secret))
	testing.expect(t, !strings.contains(string(data), string(granted.token[:])))
}

@(test)
wrong_secret_cancel_and_revocation_fail_closed :: proc(t: ^testing.T) {
	root := fresh_root(t, "refusals") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	defer close(s)
	first, _ := start(s, 0)
	second, _ := start(s, 0)
	id, secret := string(first.id[:]), string(first.secret[:])
	_, wrong_err := poll(s, id, string(second.secret[:]), 1)
	testing.expect_value(t, wrong_err, wd.Error.Expired)
	testing.expect_value(t, cancel(s, id, string(second.secret[:]), 1), wd.Error.Expired)
	testing.expect_value(t, cancel(s, id, secret, 1), wd.Error.None)
	_, after := poll(s, id, secret, 1)
	testing.expect_value(t, after, wd.Error.Expired)
	_, hidden := info(s, id, 1)
	testing.expect_value(t, hidden, wd.Error.Expired)

	other, other_secret := string(second.id[:]), string(second.secret[:])
	testing.expect_value(t, approve_device(s, other, "lee", 2), wd.Error.None)
	testing.expect_value(t, revoke_device(s, other, 2), wd.Error.None)
	_, revoked := poll(s, other, other_secret, 2)
	testing.expect_value(t, revoked, wd.Error.Unauthorized)
	_, gone := poll(s, other, other_secret, 2)
	testing.expect_value(t, gone, wd.Error.Expired)
}

@(test)
expiry_rollback_and_origin_are_enforced :: proc(t: ^testing.T) {
	root := fresh_root(t, "clock") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	started, _ := start(s, 1000)
	id, secret := string(started.id[:]), string(started.secret[:])
	_, live_err := info(s, id, 1299)
	testing.expect_value(t, live_err, wd.Error.None)
	_, edge := info(s, id, 1300)
	testing.expect_value(t, edge, wd.Error.Expired)
	testing.expect_value(t, cancel(s, id, secret, 1300), wd.Error.Expired)
	testing.expect_value(t, cancel(s, id, secret, 1299), wd.Error.Store_Unavailable)
	close(s)

	_, other_origin := open(root, "http://127.0.0.1:40002")
	testing.expect_value(t, other_origin, wd.Error.Store_Unavailable)
	s, ok = opened(t, root)
	if !ok {return}
	defer close(s)
	_, behind := start(s, 1299)
	testing.expect_value(t, behind, wd.Error.Store_Unavailable)
	_, resumed := start(s, 1300)
	testing.expect_value(t, resumed, wd.Error.None)
}

@(test)
capacity_and_rate_are_durable :: proc(t: ^testing.T) {
	root := fresh_root(t, "rate") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	for _ in 0 ..< 60 {
		_, err := start(s, 0)
		testing.expect_value(t, err, wd.Error.None)
	}
	close(s)
	s, ok = opened(t, root)
	if !ok {return}
	_, rated := start(s, 59)
	testing.expect_value(t, rated, wd.Error.Capacity)
	// 60 per window fills the 256 capacity during the fifth window.
	for i in 60 ..< 256 {
		_, err := start(s, i64(i / 60) * 60)
		testing.expect_value(t, err, wd.Error.None)
	}
	_, full := start(s, 240)
	testing.expect_value(t, full, wd.Error.Capacity)
	_, drained := start(s, 300)
	testing.expect_value(t, drained, wd.Error.None)
	close(s)
}

@(test)
unsafe_roots_and_missing_stores_are_refused :: proc(t: ^testing.T) {
	root := fresh_root(t, "unsafe") or_else ""
	if root == "" {return}
	_, missing := attach(root)
	testing.expect_value(t, missing, wd.Error.Store_Unavailable)
	_, relative := open("relative/root", ORIGIN)
	testing.expect_value(t, relative, wd.Error.Store_Unavailable)
	path := strings.clone_to_cstring(root, context.temp_allocator)
	testing.expect(t, posix.chmod(path, transmute(posix.mode_t)u16(0o755)) == .OK)
	_, shared := open(root, ORIGIN)
	testing.expect_value(t, shared, wd.Error.Store_Unavailable)
}

// A second process asks for the writer and gives up at once. True when it got
// it. process_exec waits for the child and reaps it.
@(private = "file")
other_process_can_write :: proc(t: ^testing.T, root: string) -> bool {
	database := fmt.tprintf("%s/%s", root, DATABASE_NAME)
	state, out, complaint, err := os.process_exec(
		{command = {"/usr/bin/sqlite3", "-batch", "-bail", "-init", "/dev/null", database, "BEGIN IMMEDIATE;", "ROLLBACK;"}},
		context.allocator,
	)
	defer delete(out)
	defer delete(complaint)
	testing.expect(t, err == nil)
	if !state.success {testing.expect(t, strings.contains(string(complaint), "locked"), string(complaint))}
	return state.success
}

@(test)
a_second_preflight_keeps_the_writers_lock :: proc(t: ^testing.T) {
	root := fresh_root(t, "preflight") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	defer close(s)
	testing.expect(t, other_process_can_write(t, root), "the probe cannot write a free database")
	_, begun := begin(s, 1)
	if !testing.expect(t, begun) {return}
	testing.expect(t, !other_process_can_write(t, root))
	// Another open of this process admits the same database while we hold it.
	for create in ([]bool{false, true}) {
		path: [ROOT_MAX + len(DATABASE_NAME) + 2]u8
		admitted, fine := admit_files(root, create, path[:])
		if testing.expect(t, fine) {posix.close(admitted.dir)}
		testing.expect(t, !other_process_can_write(t, root), "a preflight dropped the writer's lock")
	}
	rollback(s)
	testing.expect(t, other_process_can_write(t, root))
}

// The paths of one interposed swap: the other database stands at the admitted
// name only while SQLite opens it.
@(private = "file", thread_local)
swap_own, swap_other, swap_aside: cstring
@(private = "file", thread_local)
swaps, swap_failures: int

@(private = "file")
swap_in :: proc() {
	swaps += 1
	if posix.rename(swap_own, swap_aside) != 0 {swap_failures += 1}
	if posix.rename(swap_other, swap_own) != 0 {swap_failures += 1}
}

@(private = "file")
swap_back :: proc() {
	if posix.rename(swap_own, swap_other) != 0 {swap_failures += 1}
	if posix.rename(swap_aside, swap_own) != 0 {swap_failures += 1}
}

@(test)
a_swapped_database_is_refused_before_any_statement :: proc(t: ^testing.T) {
	own := fresh_root(t, "swap-own") or_else ""
	other := fresh_root(t, "swap-other") or_else ""
	linked := fresh_root(t, "swap-link") or_else ""
	if own == "" || other == "" || linked == "" {return}
	for root in ([]string{own, other}) {
		s, ok := opened(t, root)
		if !ok {return}
		close(s)
	}
	own_path := fmt.tprintf("%s/%s", own, DATABASE_NAME)
	other_path := fmt.tprintf("%s/%s", other, DATABASE_NAME)
	before_own, e1 := os.read_entire_file(own_path, context.temp_allocator)
	before_other, e2 := os.read_entire_file(other_path, context.temp_allocator)
	testing.expect(t, e1 == nil && e2 == nil)

	swap_own = strings.clone_to_cstring(own_path, context.temp_allocator)
	swap_other = strings.clone_to_cstring(other_path, context.temp_allocator)
	swap_aside = strings.clone_to_cstring(fmt.tprintf("%s/aside", own), context.temp_allocator)
	swaps, swap_failures = 0, 0
	before_open, after_open = swap_in, swap_back
	defer before_open, after_open = nil, nil
	s, err := open(own, ORIGIN)
	testing.expect(t, s == nil && err == .Store_Unavailable)
	close(s)
	seam, seam_err := attach(own)
	testing.expect(t, seam == nil && seam_err == .Store_Unavailable)
	close(seam)
	testing.expect_value(t, swaps, 2)
	testing.expect_value(t, swap_failures, 0)
	before_open, after_open = nil, nil

	after_own, e3 := os.read_entire_file(own_path, context.temp_allocator)
	after_other, e4 := os.read_entire_file(other_path, context.temp_allocator)
	testing.expect(t, e3 == nil && e4 == nil)
	testing.expect_value(t, string(after_own), string(before_own))
	testing.expect_value(t, string(after_other), string(before_other))

	// A link at the database name is refused by both entries.
	target := strings.clone_to_cstring(other_path, context.temp_allocator)
	link := strings.clone_to_cstring(fmt.tprintf("%s/%s", linked, DATABASE_NAME), context.temp_allocator)
	testing.expect(t, posix.symlink(target, link) == .OK)
	_, linked_open := open(linked, ORIGIN)
	_, linked_attach := attach(linked)
	testing.expect_value(t, linked_open, wd.Error.Store_Unavailable)
	testing.expect_value(t, linked_attach, wd.Error.Store_Unavailable)

	reopened, fine := opened(t, own)
	if fine {close(reopened)}
}

@(private = "file")
Issued :: struct {
	calls: int,
}

@(private = "file")
count_issue :: proc(data: rawptr, token, device_id, user: string, now: i64) -> wd.Error {
	(^Issued)(data).calls += 1
	return .None
}

@(test)
a_listener_never_sleeps_on_another_writer :: proc(t: ^testing.T) {
	root := fresh_root(t, "contention") or_else ""
	if root == "" {return}
	listener, ok := opened(t, root)
	if !ok {return}
	defer close(listener)
	refuse_contention(listener)
	writer, fine := opened(t, root)
	if !fine {return}
	defer close(writer)
	started, err := start(listener, 100)
	testing.expect_value(t, err, wd.Error.None)
	id, secret := string(started.id[:]), string(started.secret[:])
	testing.expect_value(t, approve_device(writer, id, "kim", 101), wd.Error.None)

	issued: Issued
	issuer := Issuer{issue = count_issue, data = &issued}
	_, begun := begin(writer, 102)
	if !testing.expect(t, begun) {return}
	began := time.tick_now()
	for _ in 0 ..< 5 {
		_, refused := poll(listener, id, secret, 102, issuer)
		testing.expect_value(t, refused, wd.Error.Store_Unavailable)
	}
	// One busy wait is BUSY_TIMEOUT_MS; five refusals must not reach even one.
	testing.expect(t, time.tick_since(began) < BUSY_TIMEOUT_MS * time.Millisecond)
	testing.expect_value(t, issued.calls, 0)
	// The waiting policy is back after a refused writer.
	timeout, read := scalar(listener.db, "PRAGMA busy_timeout")
	testing.expect(t, read && timeout == BUSY_TIMEOUT_MS)
	rollback(writer)

	granted, granted_err := poll(listener, id, secret, 103, issuer)
	testing.expect_value(t, granted_err, wd.Error.None)
	testing.expect_value(t, granted.state, wd.Poll_State.Authorized)
	testing.expect_value(t, issued.calls, 1)
	timeout, read = scalar(listener.db, "PRAGMA busy_timeout")
	testing.expect(t, read && timeout == BUSY_TIMEOUT_MS)
	_, again := poll(listener, id, secret, 103, issuer)
	testing.expect_value(t, again, wd.Error.Expired)
	testing.expect_value(t, issued.calls, 1)
}

// Attempts to open or prepare past the checked construction of the argument.
@(private = "file", thread_local)
raw_opens, raw_prepares: int

// An allocator that grants allow requests and refuses every later one.
@(private = "file")
Refusing :: struct {
	allow: int,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if r.allow <= 0 {return nil, .Out_Of_Memory}
		r.allow -= 1
	}
	backing := context.temp_allocator
	return backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, location)
}

// A raw connection to the database below root, which upgrades nothing. Both
// parts of its name are checked before SQLite sees them. The caller closes db
// only when ok.
@(private = "file")
raw_open :: proc(root: string, allocator := context.temp_allocator) -> (db: rawptr, ok: bool) {
	joined, join_error := strings.concatenate({root, "/", DATABASE_NAME}, allocator)
	if join_error != nil {return nil, false}
	path, path_error := strings.clone_to_cstring(joined, allocator)
	if path_error != nil {return nil, false}
	raw_opens += 1
	handle: rawptr
	if sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) != SQLITE_OK {
		_ = sqlite3_close(handle)
		return nil, false
	}
	return handle, true
}

// One integer read through a raw connection.
@(private = "file")
raw_count :: proc(t: ^testing.T, root: string, sql: cstring) -> i64 {
	db, opened := raw_open(root)
	if !testing.expect(t, opened) {return -1}
	defer _ = sqlite3_close(db)
	value, ok := scalar(db, sql)
	testing.expect(t, ok)
	return value
}

@(private = "file")
raw_change :: proc(t: ^testing.T, root: string, statements: ..cstring) -> bool {
	db, opened := raw_open(root)
	if !testing.expect(t, opened) {return false}
	defer _ = sqlite3_close(db)
	for sql in statements {
		if !testing.expect(t, exec(db, sql)) {return false}
	}
	return true
}

// The schema, the pin with its type and watermark, and every device and start
// row, read through a raw connection.
@(private = "file")
STORE_IMAGE :: "SELECT (SELECT group_concat(quote(type)||quote(name)||quote(sql), ';') FROM sqlite_master)" +
	" || '#' || coalesce((SELECT group_concat(id||typeof(origin)||quote(origin)||quote(last_now_sec), ';') FROM device_meta), 'none')" +
	" || '#' || (SELECT group_concat(quote(device_id)||quote(secret_sha256)||quote(code)||quote(created_at_sec)||quote(expires_at_sec)||quote(status)||quote(user_name)||quote(revoked), ';') FROM devices)" +
	" || '#' || (SELECT group_concat(quote(id)||quote(started_at_sec), ';') FROM device_starts)"

@(private = "file")
raw_image :: proc(t: ^testing.T, root: string) -> (image: string, ok: bool) {
	db, opened := raw_open(root)
	if !testing.expect(t, opened) {return "", false}
	defer _ = sqlite3_close(db)
	stmt, prepared := prepare(db, STORE_IMAGE, nil)
	if !testing.expect(t, prepared) {return "", false}
	defer finish(stmt)
	if !testing.expect_value(t, sqlite3_step(stmt), i32(SQLITE_ROW)) {return "", false}
	out: [8192]u8
	n, read := column_copy(stmt, 0, SQLITE_TEXT, out[:])
	if !testing.expect(t, read && n > 0) {return "", false}
	copied, err := strings.clone(string(out[:n]), context.temp_allocator)
	return copied, testing.expect(t, err == nil)
}

@(private = "file")
OWN_INDEXES :: "SELECT count(*) FROM sqlite_master WHERE name IN ('devices_by_status','devices_used') AND type='index'"

@(test)
an_older_store_gains_both_indexes_or_nothing :: proc(t: ^testing.T) {
	root := fresh_root(t, "upgrade") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	started, err := start(s, 100)
	testing.expect_value(t, err, wd.Error.None)
	id, secret := string(started.id[:]), string(started.secret[:])
	close(s)
	testing.expect_value(t, raw_count(t, root, OWN_INDEXES), 2)
	drop_both := [?]cstring{"DROP INDEX devices_by_status", "DROP INDEX devices_used"}

	// The approval seam upgrades an existing store and creates none.
	if !raw_change(t, root, ..drop_both[:]) {return}
	seam, seam_err := attach(root)
	testing.expect_value(t, seam_err, wd.Error.None)
	close(seam)
	testing.expect_value(t, raw_count(t, root, OWN_INDEXES), 2)

	// Another origin changes nothing.
	if !raw_change(t, root, ..drop_both[:]) {return}
	_, foreign_origin := open(root, "http://127.0.0.1:40002")
	testing.expect_value(t, foreign_origin, wd.Error.Store_Unavailable)
	testing.expect_value(t, raw_count(t, root, OWN_INDEXES), 0)

	// A failure between the two indexes rolls the first one back.
	fail_upgrade = true
	defer fail_upgrade = false
	_, interrupted := open(root, ORIGIN)
	testing.expect_value(t, interrupted, wd.Error.Store_Unavailable)
	testing.expect_value(t, raw_count(t, root, OWN_INDEXES), 0)
	fail_upgrade = false

	// A missing or damaged pin refuses both entries before any index is built.
	// The watermark stays usable, so only the pin check can refuse.
	unpinned := [?]cstring{
		"DELETE FROM device_meta",
		"UPDATE device_meta SET origin=''",
		"UPDATE device_meta SET origin=x'68'",
		// 258 bytes of text, above ORIGIN_MAX.
		"UPDATE device_meta SET origin=hex(zeroblob(129))",
	}
	restore := fmt.ctprintf("INSERT OR REPLACE INTO device_meta(id, origin, last_now_sec) VALUES(1, '%s', 100)", ORIGIN)
	for damage in unpinned {
		if !raw_change(t, root, damage) {return}
		before := raw_image(t, root) or_else ""
		if before == "" {return}
		seam, seam_err = attach(root)
		testing.expect(t, seam == nil && seam_err == .Store_Unavailable, string(damage))
		close(seam)
		server, server_err := open(root, ORIGIN)
		testing.expect(t, server == nil && server_err == .Store_Unavailable, string(damage))
		close(server)
		testing.expect_value(t, raw_count(t, root, OWN_INDEXES), 0)
		testing.expect_value(t, raw_image(t, root) or_else "", before)
		if !raw_change(t, root, restore) {return}
	}
	// The restored pin upgrades and keeps the pending request.
	seam, seam_err = attach(root)
	testing.expect_value(t, seam_err, wd.Error.None)
	close(seam)
	testing.expect_value(t, raw_count(t, root, OWN_INDEXES), 2)
	restored, restored_ok := opened(t, root)
	if !restored_ok {return}
	waiting, waiting_err := poll(restored, id, secret, 101)
	testing.expect(t, waiting_err == .None && waiting.state == .Pending)
	close(restored)
	if !raw_change(t, root, ..drop_both[:]) {return}

	// Extra, wrong or partial objects refuse both entries and are left alone.
	Damage :: struct {
		make, remove: cstring,
	}
	damage := [?]Damage{
		{"CREATE INDEX devices_extra ON devices(code)", "DROP INDEX devices_extra"},
		{"CREATE INDEX devices_used ON devices(device_id)", "DROP INDEX devices_used"},
		{INDEX_STATUS, "DROP INDEX devices_by_status"},
		{"CREATE TABLE stray (a INTEGER)", "DROP TABLE stray"},
		{"CREATE TRIGGER stray AFTER INSERT ON device_starts BEGIN SELECT 1; END", "DROP TRIGGER stray"},
	}
	for row in damage {
		if !raw_change(t, root, row.make) {return}
		objects := raw_count(t, root, "SELECT count(*) FROM sqlite_master")
		_, refused := open(root, ORIGIN)
		testing.expect_value(t, refused, wd.Error.Store_Unavailable)
		_, unattached := attach(root)
		testing.expect_value(t, unattached, wd.Error.Store_Unavailable)
		testing.expect_value(t, raw_count(t, root, "SELECT count(*) FROM sqlite_master"), objects)
		if !raw_change(t, root, row.remove) {return}
	}

	// Neither part of a raw connection's name reaches SQLite half built.
	for allow in 0 ..< 2 {
		refusing := Refusing{allow = allow}
		before := raw_opens
		db, raw := raw_open(root, {refusing_proc, &refusing})
		testing.expect(t, !raw && db == nil && raw_opens == before)
	}

	// The upgraded store keeps its pending request.
	s, ok = opened(t, root)
	if !ok {return}
	defer close(s)
	pending, poll_err := poll(s, id, secret, 101)
	testing.expect(t, poll_err == .None && pending.state == .Pending)
	testing.expect_value(t, raw_count(t, root, OWN_INDEXES), 2)
}

// One row under an id of 43 copies of letter.
@(private = "file")
put_device :: proc(t: ^testing.T, s: ^Store, letter: string, created, expires: i64, status: wd.Status, user: string, revoked := false) -> string {
	id := strings.repeat(letter, wd.TOKEN_LEN, context.temp_allocator)
	testing.expect(t, exec(s.db, "INSERT INTO devices VALUES(?1, zeroblob(32), 'ABCDEFGH', ?2, ?3, ?4, NULLIF(?5, ''), ?6)",
		id, created, expires, i64(status), user, i64(revoked)))
	return id
}

@(private = "file")
is_listed :: proc(list: ^Device_List, id: string) -> bool {
	for &row in listed(list) {
		if string(row.id[:]) == id {return true}
	}
	return false
}

// The ids of a listing, by their first letter.
@(private = "file")
initials :: proc(list: ^Device_List) -> string {
	b := strings.builder_make(context.temp_allocator)
	for &row in listed(list) {strings.write_byte(&b, row.id[0])}
	return strings.to_string(b)
}

// Faults of one plan read: the step that would end it fails, or a line is
// written short.
@(private = "file", thread_local)
plan_fails_at_end, plan_writes_short: bool

// The plan of sql, one line per row. Nothing is returned unless every argument
// was built, every row was copied and written whole, and the statement ended
// with SQLITE_DONE after at least one row.
@(private = "file")
plan_of :: proc(s: ^Store, sql: cstring, allocator := context.temp_allocator) -> (plan: string, ok: bool) {
	joined, join_error := strings.concatenate({"EXPLAIN QUERY PLAN ", string(sql)}, allocator)
	if join_error != nil {return "", false}
	explain, explain_error := strings.clone_to_cstring(joined, allocator)
	if explain_error != nil {return "", false}
	raw_prepares += 1
	stmt := prepare(s.db, explain, nil) or_return
	defer finish(stmt)
	b, builder_error := strings.builder_make(context.temp_allocator)
	if builder_error != nil {return "", false}
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE && !plan_fails_at_end {break}
		if rc != SQLITE_ROW {return "", false}
		line: [256]u8
		n := column_copy(stmt, 3, SQLITE_TEXT, line[:]) or_return
		kept := n / 2 if plan_writes_short else n
		if strings.write_string(&b, string(line[:kept])) != n {return "", false}
		if strings.write_byte(&b, '\n') != 1 {return "", false}
	}
	if strings.builder_len(b) == 0 {return "", false}
	return strings.to_string(b), true
}

@(private = "file")
planned :: proc(t: ^testing.T, s: ^Store, sql: cstring) -> string {
	plan, ok := plan_of(s, sql)
	testing.expect(t, ok, "the query plan was not read whole")
	return plan
}

// With the same eligible rows, twice the ended history costs a start and a
// listing the same steps, and each listed boundary is exact.
@(test)
ended_devices_are_never_visited :: proc(t: ^testing.T) {
	now := i64(100000)
	steps: [2][2]int
	for history, round in ([]i64{200, 400}) {
		root := fresh_root(t, fmt.tprintf("history-%d", history)) or_else ""
		if root == "" {return}
		s, ok := opened(t, root)
		if !ok {return}
		defer close(s)
		for sql in ([]cstring{
			"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<?1) INSERT INTO devices SELECT printf('c%042d',i), zeroblob(32), 'ABCDEFGH', 1, 301, 3, NULL, 0 FROM n",
			"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<?1) INSERT INTO devices SELECT printf('u%042d',i), zeroblob(32), 'ABCDEFGH', 1, 301, 2, 'old', 0 FROM n",
		}) {
			if !testing.expect(t, exec(s.db, sql, history)) {return}
		}
		put_device(t, s, "Q", now - 100, now + 100, .Pending, "")
		put_device(t, s, "P", now - 100, now + 1, .Pending, "")
		put_device(t, s, "A", now - 100, now + 100, .Authorized, "al")
		used := put_device(t, s, "U", now - 1000, now - 700, .Consumed, "bo")
		put_device(t, s, "V", now - 20000, now - 19700, .Consumed, "cy")
		put_device(t, s, "E", now - USED_LIST_SECONDS + 1, now - 1, .Consumed, "di")
		put_device(t, s, "X", now - USED_LIST_SECONDS, now - 1, .Consumed, "ed")
		put_device(t, s, "R", now - 500, now - 200, .Consumed, "fa", true)
		put_device(t, s, "N", now - 500, now - 200, .Consumed, "")
		expired := put_device(t, s, "Z", now - 100, now, .Pending, "")

		plan := planned(t, s, LIST_DEVICES)
		testing.expect(t, strings.contains(plan, "devices_by_status") && strings.contains(plan, "devices_used"), plan)
		testing.expect(t, !strings.contains(plan, "SCAN devices"), plan)
		for sql in ([]cstring{START_EXPIRE, START_ACTIVE}) {
			start_plan := planned(t, s, sql)
			testing.expect(t, strings.contains(start_plan, "devices_by_status") && !strings.contains(start_plan, "SCAN devices"), start_plan)
		}

		// A plan that fails at its end, or is written short, is no evidence,
		// though its first lines name both indexes.
		plan_fails_at_end = true
		cut_plan, cut_ok := plan_of(s, LIST_DEVICES)
		plan_fails_at_end = false
		testing.expect(t, !cut_ok && cut_plan == "")
		plan_writes_short = true
		short_plan, short_ok := plan_of(s, LIST_DEVICES)
		plan_writes_short = false
		testing.expect(t, !short_ok && short_plan == "")
		// Neither part of the statement text reaches SQLite half built.
		for allow in 0 ..< 2 {
			refusing := Refusing{allow = allow}
			before := raw_prepares
			none, built := plan_of(s, LIST_DEVICES, {refusing_proc, &refusing})
			testing.expect(t, !built && none == "" && raw_prepares == before)
		}

		vm_steps = 0
		all, err := devices(s, now)
		steps[round][0] = vm_steps
		testing.expect_value(t, err, wd.Error.None)
		testing.expect_value(t, initials(&all), "APQUVE")
		testing.expect(t, !all.truncated)
		release_devices(&all)
		two, cut := devices(s, now, 2)
		testing.expect_value(t, cut, wd.Error.None)
		testing.expect_value(t, initials(&two), "AP")
		testing.expect(t, two.truncated)
		release_devices(&two)

		vm_steps = 0
		_, started := start(s, now)
		steps[round][1] = vm_steps
		testing.expect_value(t, started, wd.Error.None)
		gone, counted := scalar(s.db, "SELECT count(*) FROM devices WHERE device_id=?1", expired)
		testing.expect(t, counted && gone == 0)
		ended, kept := scalar(s.db, "SELECT count(*) FROM devices WHERE expires_at_sec=301")
		testing.expect(t, kept && ended == 2 * history)

		// The start above drew a random id, which may begin with any letter, so
		// ids are compared whole. This second used device shares its first letter.
		sibling := fmt.tprintf("U%s", strings.repeat("V", wd.TOKEN_LEN - 1, context.temp_allocator))
		testing.expect(t, exec(s.db, "INSERT INTO devices VALUES(?1, zeroblob(32), 'ABCDEFGH', ?2, ?3, 2, 'gu', 0)", sibling, now - 900, now - 600))

		// A late withdrawal of a used device drops it and signs it out.
		next, withdrawn := withdraw_device(s, used, now)
		testing.expect(t, withdrawn == .None && next == .Consumed)
		after, again := devices(s, now)
		testing.expect_value(t, again, wd.Error.None)
		testing.expect(t, !is_listed(&after, used))
		testing.expect(t, is_listed(&after, sibling))
		release_devices(&after)
		active, answered := signed_in(s, used)
		testing.expect(t, answered && !active)

		// Without its index neither statement runs at all.
		testing.expect(t, exec(s.db, "DROP INDEX devices_used"))
		_, unlisted := devices(s, now)
		testing.expect_value(t, unlisted, wd.Error.Store_Unavailable)
		testing.expect(t, exec(s.db, "DROP INDEX devices_by_status"))
		_, unstarted := start(s, now)
		testing.expect_value(t, unstarted, wd.Error.Store_Unavailable)
	}
	testing.expect_value(t, steps[1], steps[0])
	testing.expect(t, steps[0][0] > 0 && steps[0][1] > 0)
}

@(test)
a_code_is_found_and_changed_under_one_writer :: proc(t: ^testing.T) {
	now := i64(100000)
	root := fresh_root(t, "codes") or_else ""
	if root == "" {return}
	s, ok := opened(t, root)
	if !ok {return}
	defer close(s)
	// Two waiting devices show one code. The older has a long life and more
	// newer rows in front of it than a listing holds.
	older := put_device(t, s, "A", now - 5000, now + 50000, .Pending, "")
	if !testing.expect(t, exec(s.db, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<1100) INSERT INTO devices SELECT printf('u%042d',i), zeroblob(32), 'ABCDEFGH', ?1, ?2, 2, 'old', 0 FROM n", now - 200, now - 100)) {return}
	newer := put_device(t, s, "B", now - 100, now + 100, .Pending, "")
	put_device(t, s, "E", now - 100, now, .Pending, "")
	put_device(t, s, "R", now - 100, now + 100, .Authorized, "al", true)
	list, listing := devices(s, now)
	testing.expect_value(t, listing, wd.Error.None)
	testing.expect(t, list.truncated && is_listed(&list, newer) && !is_listed(&list, older))
	release_devices(&list)

	none: [wd.TOKEN_LEN]u8
	id, selection, err := approve_code(s, "abcdefgh", "kim", now)
	testing.expect(t, selection == .Several && err == .Invalid_Request && id == none)
	held, _, several, refused := withdraw_code(s, "ABCDEFGH", now)
	testing.expect(t, several == .Several && refused == .Invalid_Request && held == none)
	waiting, counted := scalar(s.db, "SELECT count(*) FROM devices WHERE device_id IN (?1, ?2) AND status=0 AND revoked=0", older, newer)
	testing.expect(t, counted && waiting == 2)

	// Another handle changes one of them before the next write lock is taken.
	other, attached := attach(root)
	if !testing.expect_value(t, attached, wd.Error.None) {return}
	_, cancelled := withdraw_device(other, newer, now)
	testing.expect_value(t, cancelled, wd.Error.None)
	close(other)
	id, selection, err = approve_code(s, "abcdefgh", "kim", now)
	testing.expect(t, selection == .One && err == .None && string(id[:]) == older)
	approved, found := scalar(s.db, "SELECT count(*) FROM devices WHERE device_id=?1 AND status=1 AND user_name='kim'", older)
	testing.expect(t, found && approved == 1)
	id, selection, err = approve_code(s, "ABCDEFGH", "lee", now)
	testing.expect(t, selection == .None && err == .Expired && id == none)

	taken, next, one, withdrawn := withdraw_code(s, "AbCdEfGh", now)
	testing.expect(t, one == .One && withdrawn == .None && next == .Authorized && string(taken[:]) == older)
	taken, _, one, withdrawn = withdraw_code(s, "ABCDEFGH", now)
	testing.expect(t, one == .None && withdrawn == .Expired && taken == none)

	// A used device is reached by its ID only.
	used := put_device(t, s, "C", now - 100, now + 100, .Consumed, "bo")
	if !testing.expect(t, exec(s.db, "UPDATE devices SET code='ZZZZZZZZ' WHERE device_id=?1", used)) {return}
	_, _, unseen, missing := withdraw_code(s, "zzzzzzzz", now)
	testing.expect(t, unseen == .None && missing == .Expired)
	direct, signed_out := withdraw_device(s, used, now)
	testing.expect(t, signed_out == .None && direct == .Consumed)

	// A refused user, a short code and an earlier clock change nothing.
	last := put_device(t, s, "D", now - 100, now + 100, .Pending, "")
	if !testing.expect(t, exec(s.db, "UPDATE devices SET code='QQQQQQQQ' WHERE device_id=?1", last)) {return}
	id, selection, err = approve_code(s, "qqqqqqqq", "", now)
	testing.expect(t, selection == .One && err == .Invalid_Request && id == none)
	id, selection, err = approve_code(s, "qqqqqqq", "kim", now)
	testing.expect(t, selection == .None && err == .Invalid_Request)
	id, selection, err = approve_code(s, "qqqqqqqq", "kim", now - 1)
	testing.expect(t, err == .Store_Unavailable && id == none)
	pending, read := scalar(s.db, "SELECT count(*) FROM devices WHERE device_id=?1 AND status=0 AND user_name IS NULL", last)
	testing.expect(t, read && pending == 1)
}
