#+test
#+build darwin
package eventhistory

// Ownership, allocation failure and replacement during a read. Build with
// -define:EVENTHISTORY_FAULTS=true and an existing private 0700 directory in
// -define:EVENTHISTORY_TEST_ROOT.

import "base:runtime"
import "core:c/libc"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

TEST_ROOT :: #config(EVENTHISTORY_TEST_ROOT, "")

@(private = "file")
RECORD :: `{"receipt_id":"r","event_id":"e","rule_id":"u","envelope":{"source_id":"s","event_id":"e","occurred_at":1,"payload":{"b":[1.5,"x"],"a":null}},"outcome":{"kind":"skipped","reason":"why"}}` + "\n"

@(private = "file")
ROW :: `{"envelope":{"event_id":"e","occurred_at":1,"payload":{"a":null,"b":[1.5,"x"]},"source_id":"s"},"event_id":"e","outcome":{"kind":"skipped","reason":"why"},"receipt_id":"r","rule_id":"u"}`

@(private = "file")
ctext :: proc(text: string) -> cstring {
	return strings.clone_to_cstring(text, context.temp_allocator)
}

@(private = "file")
write_file :: proc(path, content: string) -> bool {
	fd := posix.open(ctext(path), {.WRONLY, .CREAT, .TRUNC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	return int(posix.write(fd, raw_data(content), uint(len(content)))) == len(content)
}

// A fresh private base holding two receipts.
@(private = "file")
make_base :: proc(t: ^testing.T, name: string) -> string {
	testing.expect(t, TEST_ROOT != "", "EVENTHISTORY_TEST_ROOT is required")
	base := strings.concatenate({TEST_ROOT, "/", name}, context.temp_allocator)
	events := strings.concatenate({base, "/events"}, context.temp_allocator)
	mode := transmute(posix.mode_t)u16(0o700)
	testing.expect(t, posix.mkdir(ctext(base), mode) == .OK)
	testing.expect(t, posix.mkdir(ctext(events), mode) == .OK)
	log := strings.concatenate({events, "/receipts.jsonl"}, context.temp_allocator)
	testing.expect(t, write_file(log, RECORD + RECORD))
	return base
}

@(private = "file")
Budget :: struct {
	backing: runtime.Allocator,
	left:    int,
}

@(private = "file")
budget_proc :: proc(
	data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, location := #caller_location,
) -> ([]u8, runtime.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			if b.left == 0 {
				return nil, .Out_Of_Memory
			}
			b.left -= 1
		}
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
test_every_allocation_failure_is_clean :: proc(t: ^testing.T) {
	base := make_base(t, "budget")
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	succeeded := false
	for allowed in 0 ..< 200 {
		budget := Budget{mem.tracking_allocator(&track), allowed}
		allocator := runtime.Allocator{budget_proc, &budget}
		snapshot, err := list(base, .Any, 2, allocator)
		if err == .None {
			testing.expect_value(t, len(snapshot.rows), 2)
			for row in snapshot.rows {
				testing.expect_value(t, row, ROW)
			}
			succeeded = true
		} else {
			testing.expect_value(t, err, Error.Resource)
			testing.expect_value(t, len(snapshot.rows), 0)
		}
		destroy(&snapshot, allocator)
		testing.expect_value(t, len(track.allocation_map), 0)
		if succeeded {
			break
		}
	}
	testing.expect(t, succeeded)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// Declared outside the fault block so that the libc import is used in every build.
@(private = "file")
Swap :: struct {
	from, to: cstring,
	done:     bool,
}

@(private = "file")
swap :: proc(data: rawptr) {
	s := (^Swap)(data)
	s.done = libc.rename(s.from, s.to) == 0
}

when FAULTS {
	@(test)
	test_replacement_publishes_nothing :: proc(t: ^testing.T) {
		base := make_base(t, "replace")
		log := strings.concatenate({base, "/events/receipts.jsonl"}, context.temp_allocator)
		other := strings.concatenate({base, "/events/other"}, context.temp_allocator)
		testing.expect(t, write_file(other, RECORD))
		s := Swap{from = ctext(other), to = ctext(log)}
		set_publish_hook(swap, &s)
		changed, err := list(base, .Any, 10)
		set_publish_hook(nil, nil)
		testing.expect(t, s.done)
		testing.expect_value(t, err, Error.Changed)
		testing.expect_value(t, len(changed.rows), 0)
		destroy(&changed)

		restored, again := list(base, .Any, 10)
		defer destroy(&restored)
		testing.expect_value(t, again, Error.None)
		testing.expect_value(t, len(restored.rows), 1)
	}
}

@(private = "file")
SCHEMA :: "CREATE TABLE workflow_inbound_receipt_state (origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL, session_id TEXT, created_at INTEGER NOT NULL, delivered_at INTEGER, outcome TEXT NOT NULL DEFAULT 'uncertain', terminal_at INTEGER, PRIMARY KEY (origin, workflow, receipt))"

@(private = "file")
INSERT :: "INSERT INTO workflow_inbound_receipt_state (origin, workflow, receipt, created_at) VALUES ('o', 'w', 'one', 1), ('o', 'w', 'two', 2)"

@(private = "file")
REPLY_ROWS := [2]string {
	`{"created_at":2,"delivered_at":null,"receipt":"two","session_id":null,"state":"dispatch_started","terminal_at":null}`,
	`{"created_at":1,"delivered_at":null,"receipt":"one","session_id":null,"state":"dispatch_started","terminal_at":null}`,
}

// A fresh private base holding a committed reply database.
@(private = "file")
make_database :: proc(t: ^testing.T, name: string, journal: cstring, filled: bool) -> string {
	testing.expect(t, TEST_ROOT != "", "EVENTHISTORY_TEST_ROOT is required")
	base := strings.concatenate({TEST_ROOT, "/", name}, context.temp_allocator)
	sessions := strings.concatenate({base, "/sessions"}, context.temp_allocator)
	mode := transmute(posix.mode_t)u16(0o700)
	testing.expect(t, posix.mkdir(ctext(base), mode) == .OK)
	testing.expect(t, posix.mkdir(ctext(sessions), mode) == .OK)
	path := strings.concatenate({sessions, "/runtime-message-log.sqlite"}, context.temp_allocator)
	db: rawptr
	testing.expect(t, sqlite3_open_v2(ctext(path), &db, OPEN_READWRITE | OPEN_CREATE, nil) == SQLITE_OK)
	testing.expect_value(t, execute(db, journal), Error.None)
	testing.expect_value(t, execute(db, SCHEMA), Error.None)
	if filled {
		testing.expect_value(t, execute(db, INSERT), Error.None)
	}
	testing.expect(t, sqlite3_close(db) == SQLITE_OK)
	testing.expect(t, posix.chmod(ctext(path), transmute(posix.mode_t)u16(0o600)) == .OK)
	return base
}

@(test)
test_every_reply_allocation_failure_is_clean :: proc(t: ^testing.T) {
	Case :: struct {
		name:    string,
		journal: cstring,
		filled:  bool,
	}
	cases := []Case {
		{"reply-rollback", "PRAGMA journal_mode=delete", true},
		{"reply-write-ahead", "PRAGMA journal_mode=wal", true},
		{"reply-empty", "PRAGMA journal_mode=delete", false},
	}
	for c in cases {
		base := make_database(t, c.name, c.journal, c.filled)
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		succeeded := false
		for allowed in 0 ..< 200 {
			budget := Budget{mem.tracking_allocator(&track), allowed}
			allocator := runtime.Allocator{budget_proc, &budget}
			snapshot, err := replies(base, 2, allocator)
			if err == .None {
				testing.expect_value(t, len(snapshot.rows), c.filled ? 2 : 0)
				for row, i in snapshot.rows {
					testing.expect_value(t, row, REPLY_ROWS[i])
				}
				succeeded = true
			} else {
				testing.expect_value(t, err, Error.Resource)
				testing.expect_value(t, len(snapshot.rows), 0)
			}
			destroy(&snapshot, allocator)
			testing.expect_value(t, len(track.allocation_map), 0)
			if succeeded {
				break
			}
		}
		testing.expectf(t, succeeded, "%s never succeeded", c.name)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}

when FAULTS {
	@(test)
	test_reply_replacement_publishes_nothing :: proc(t: ^testing.T) {
		base := make_database(t, "reply-replace", "PRAGMA journal_mode=delete", true)
		spare := make_database(t, "reply-spare", "PRAGMA journal_mode=delete", false)
		target := strings.concatenate({base, "/sessions/runtime-message-log.sqlite"}, context.temp_allocator)
		other := strings.concatenate({spare, "/sessions/runtime-message-log.sqlite"}, context.temp_allocator)
		s := Swap{from = ctext(other), to = ctext(target)}
		set_publish_hook(swap, &s)
		changed, err := replies(base, 10)
		set_publish_hook(nil, nil)
		testing.expect(t, s.done)
		testing.expect_value(t, err, Error.Changed)
		testing.expect_value(t, len(changed.rows), 0)
		destroy(&changed)

		restored, again := replies(base, 10)
		defer destroy(&restored)
		testing.expect_value(t, again, Error.None)
		testing.expect_value(t, len(restored.rows), 0)
	}
}

@(test)
test_public_refusals :: proc(t: ^testing.T) {
	_, low := list("/nonexistent", .Any, 0)
	testing.expect_value(t, low, Error.Bad_Limit)
	_, high := replies("/nonexistent", 1001)
	testing.expect_value(t, high, Error.Bad_Limit)
	for root in ([]string{"", "relative", "/", "/a/", "/a//b", "/a/../b", "/a\x01"}) {
		_, err := list(root, .Any, 1)
		testing.expectf(t, err == .Bad_Root, "%q gave %v", root, err)
	}
}

@(test)
test_exact_every_allocation_failure_is_clean :: proc(t: ^testing.T) {
	base := make_base(t, "exact-budget")
	log := strings.concatenate({base, "/events/receipts.jsonl"}, context.temp_allocator)
	// The first key comes from a small decoded document. A nonmatch forces the
	// decoder to grow and reuse its storage before the large matching correction.
	large: [70 * 1024]u8
	for &c in large do c = 'x'
	long_text := string(large[:])
	decoy := strings.concatenate({
		`{"receipt_id":"other","event_id":"different","rule_id":"different","envelope":{"source_id":"different","event_id":"different","occurred_at":2,"payload":"`,
		long_text, `"},"outcome":{"kind":"failed","reason":"decoy"}}`, "\n",
	}, context.temp_allocator)
	correction := strings.concatenate({
		`{"receipt_id":"r","event_id":"e","rule_id":"u","envelope":{"source_id":"s","event_id":"e","occurred_at":0,"payload":"`,
		long_text, `"},"outcome":{"kind":"failed","reason":"corrected"}}`,
	}, context.temp_allocator)
	input := strings.concatenate({RECORD, decoy, correction}, context.temp_allocator)
	testing.expect(t, write_file(log, input))
	want := strings.concatenate({
		`{"envelope":{"event_id":"e","occurred_at":0,"payload":"`, long_text,
		`","source_id":"s"},"event_id":"e","outcome":{"kind":"failed","reason":"corrected"},"receipt_id":"r","replayed":false,"rule_id":"u"}`,
	}, context.temp_allocator)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	succeeded := false
	for allowed in 0 ..< 200 {
		budget := Budget{mem.tracking_allocator(&track), allowed}
		allocator := runtime.Allocator{budget_proc, &budget}
		snapshot, err := lookup(base, "r", allocator)
		if err == .None {
			testing.expect_value(t, len(snapshot.rows), 1)
			if len(snapshot.rows) == 1 {
				testing.expect(t, snapshot.rows[0] == want)
			}
			succeeded = true
		} else {
			testing.expect_value(t, err, Error.Resource)
			testing.expect(t, snapshot.rows == nil)
		}
		destroy(&snapshot, allocator)
		destroy(&snapshot, allocator)
		testing.expect_value(t, len(track.allocation_map), 0)
		if succeeded {
			break
		}
	}
	testing.expect(t, succeeded)
	testing.expect_value(t, len(track.bad_free_array), 0)
	retry, err := lookup(base, "r")
	defer destroy(&retry)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, len(retry.rows) == 1 && retry.rows[0] == want)
	for id in ([]string{"", "\xff"}) {
		result, bad := lookup("relative", id)
		testing.expect_value(t, bad, Error.Bad_Id)
		testing.expect(t, result.rows == nil)
	}
}

when FAULTS {
	@(private = "file")
	Growth :: struct {
		path: cstring,
		done: bool,
	}

	@(private = "file")
	grow :: proc(data: rawptr) {
		s := (^Growth)(data)
		fd := posix.open(s.path, {.WRONLY, .APPEND}, {})
		if fd < 0 {
			return
		}
		defer posix.close(fd)
		content: string = RECORD
		s.done = int(posix.write(fd, raw_data(content), uint(len(content)))) == len(content)
	}

	@(test)
	test_exact_changed_publishes_nothing :: proc(t: ^testing.T) {
		base := make_base(t, "exact-change")
		log := strings.concatenate({base, "/events/receipts.jsonl"}, context.temp_allocator)
		other := strings.concatenate({base, "/events/other"}, context.temp_allocator)
		for id in ([]string{"r", "absent"}) {
			testing.expect(t, write_file(other, RECORD))
			swapped := Swap{from = ctext(other), to = ctext(log)}
			set_publish_hook(swap, &swapped)
			rows, err := lookup(base, id)
			set_publish_hook(nil, nil)
			testing.expect(t, swapped.done)
			testing.expect_value(t, err, Error.Changed)
			testing.expect(t, rows.rows == nil)
			destroy(&rows)

			grown := Growth{path = ctext(log)}
			set_publish_hook(grow, &grown)
			rows, err = lookup(base, id)
			set_publish_hook(nil, nil)
			testing.expect(t, grown.done)
			testing.expect_value(t, err, Error.Changed)
			testing.expect(t, rows.rows == nil)
			destroy(&rows)

			rows, err = lookup(base, id)
			testing.expect_value(t, err, id == "r" ? Error.None : Error.Receipt_Not_Found)
			testing.expect_value(t, len(rows.rows), id == "r" ? 1 : 0)
			destroy(&rows)
		}
	}
}
