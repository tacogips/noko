#+test
#+build darwin
package reconcilestore

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import tr ".."

@(private = "file")
SCHEMA :: #load("../../../tests/task_reconcile/schema.sql", string)

@(private = "file")
ROWS := [?]cstring {
	"PRAGMA user_version=15",
	`INSERT INTO workflow_runtime_snapshots VALUES('s','s',NULL,'{"sessionId":"s","rootSessionId":"s","status":"running","failureKind":null,"updatedAt":"2020-01-01T00:00:00Z","_rielaExecutionCount":0,"_rielaExecutionWitness":"4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"}')`,
	`INSERT INTO work_tasks VALUES('t','i',1,3,'running','{"id":"t","version":1,"fence":3,"state":"running"}')`,
	`INSERT INTO work_attempts VALUES('s','a','t','running','nodeStarted',NULL,'{"id":"a","taskId":"t","sessionId":"s","state":"running","launch":{"phase":"nodeStarted"}}')`,
	"INSERT INTO work_leases VALUES('s',4,'active','d','1970-01-01T00:02:30Z')",
}

@(private = "file")
execute :: proc(t: ^testing.T, database: string, statements: []cstring) {
	db := Db{allocator = context.allocator}
	defer db_close(&db)
	testing.expect(t, db_open(&db, database, OPEN_READWRITE))
	for statement in statements {
		testing.expect(t, run(&db, statement), db.failed)
	}
}

@(private = "file")
count :: proc(t: ^testing.T, database: string, sql: cstring) -> i64 {
	db := Db{allocator = context.allocator}
	defer db_close(&db)
	testing.expect(t, db_open(&db, database, OPEN_READONLY))
	n, ok := one_integer(&db, sql)
	testing.expect(t, ok, db.failed)
	return n
}

// A heartbeat that lands after the scan must stop the whole repair.
@(test)
renewal_between_scan_and_apply_refuses_without_writing :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil)
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)

	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil)
	pattern := strings.concatenate({string(base), "/reconcile.XXXXXX"})
	template := make([]u8, len(pattern) + 1)
	copy(template, pattern)
	made := posix.mkdtemp(raw_data(template))
	testing.expect(t, made != nil)
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(made, raw_data(resolved[:]))
	testing.expect(t, real != nil)
	directory := strings.clone(string(real))
	database := strings.concatenate({directory, "/db.sqlite"})
	path := strings.clone_to_cstring(database)
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	posix.close(fd)
	defer {
		_ = posix.unlink(path)
		_ = posix.unlink(strings.clone_to_cstring(strings.concatenate({directory, "/owner.lock"})))
		_ = posix.rmdir(strings.clone_to_cstring(directory))
	}

	statements := make([dynamic]cstring)
	schema := string(SCHEMA)
	for line in strings.split_iterator(&schema, "\n") {
		if line != "" {append(&statements, strings.clone_to_cstring(line))}
	}
	for row in ROWS {append(&statements, row)}
	execute(t, database, statements[:])

	now := tr.Instant{200, 0}
	ids, failed := scan(database, now)
	testing.expect_value(t, failed, "")
	testing.expect_value(t, len(ids), 1)

	execute(t, database, {"UPDATE work_leases SET expires_at='1970-01-01T00:05:00Z'"})
	testing.expect_value(t, apply(database, ids, now), tr.refusal_message(.Not_Expired))
	testing.expect_value(t, count(t, database, "SELECT count(*) FROM work_evidence"), 0)
	testing.expect_value(t, count(t, database, "SELECT version FROM work_tasks"), 1)

	execute(t, database, {"UPDATE work_leases SET expires_at='1970-01-01T00:02:30Z'"})
	testing.expect_value(t, apply(database, ids, now), tr.refusal_message(.Session_Unfenceable))
	testing.expect_value(t, count(t, database, "SELECT fence FROM work_tasks"), 3)
	testing.expect_value(t, count(t, database, "SELECT version FROM work_tasks"), 1)
	testing.expect_value(t, count(t, database, "SELECT count(*) FROM work_leases WHERE state='active' AND fence=4"), 1)
	testing.expect_value(t, count(t, database, "SELECT count(*) FROM work_evidence"), 0)

	execute(t, database, {
		`UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.updatedAt','1970-01-01T00:01:40Z') WHERE session_id='s'`,
	})
	testing.expect_value(t, apply(database, ids, now), "")
	testing.expect_value(t, count(t, database, "SELECT fence FROM work_tasks"), 5)
	testing.expect_value(t, apply(database, ids, now), tr.refusal_message(.Not_Found))
	testing.expect_value(t, count(t, database, "SELECT version FROM work_tasks"), 2)
}

// Refuses every allocation after the first left ones.
// lifetime: the test owns it and backing for the whole call.
@(private = "file")
Budget :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left == 0 {return nil, .Out_Of_Memory}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
Config_Case :: enum {Absent, Configured, Invalid, Oversized}

@(private = "file")
write_config :: proc(t: ^testing.T, path: cstring, text: string) {
	_ = posix.unlink(path)
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	done := 0
	for done < len(text) {
		remaining := len(text) - done
		n := posix.write(fd, raw_data(text[done:]), uint(remaining))
		if !testing.expect(t, n > 0) {return}
		done += int(n)
	}
}

// Refuses exactly one request and grants every later one.
// lifetime: the test owns it and backing for the whole call.
@(private = "file")
One_Shot :: struct {
	backing: mem.Allocator,
	fail_at: int, // one based; zero refuses nothing
	seen:    int,
	fired:   bool,
}

@(private = "file")
one_shot_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	o := (^One_Shot)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		o.seen += 1
		if o.seen == o.fail_at {
			o.fired = true
			return nil, .Out_Of_Memory
		}
	}
	return o.backing.procedure(o.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Counts what would reach the file system. There is never a config file, and no
// database path is a directory.
@(private = "file")
Io_Spy :: struct {
	reads, probes: int,
}

@(private = "file")
spy_read :: proc(data: rawptr, directory: string, allocator: mem.Allocator) -> (text: []u8, status: Lookup) {
	(^Io_Spy)(data).reads += 1
	return nil, .Absent
}

@(private = "file")
spy_probe :: proc(data: rawptr, path: cstring) -> bool {
	(^Io_Spy)(data).probes += 1
	return false
}

// A refused path join ends the call before anything is read or probed. The
// joins are the first requests: default base, directory, diagnostic and, after
// the absent config was read, the default database.
@(private = "file")
check_join_refusals :: proc(t: ^testing.T) {
	HOME :: "/synthetic-home"
	for xdg in ([]string{"", "/synthetic-config"}) {
		// The default base is joined only without an explicit directory.
		joins := 4 if xdg == "" else 3
		for join in 1 ..= joins {
			tracking: mem.Tracking_Allocator
			mem.tracking_allocator_init(&tracking, context.allocator)
			defer mem.tracking_allocator_destroy(&tracking)
			tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
			fault := One_Shot{backing = mem.tracking_allocator(&tracking), fail_at = join}
			allocator := mem.Allocator{one_shot_proc, &fault}
			spy: Io_Spy
			io := Resolve_IO{&spy, spy_read, spy_probe}

			got, message := resolve_through(HOME, xdg, allocator, io)
			testing.expect(t, fault.fired)
			testing.expect_value(t, got, "")
			testing.expect_value(t, message, RESOLVE_NO_MEMORY)
			testing.expect_value(t, spy.reads, 1 if join == joins else 0)
			testing.expect_value(t, spy.probes, 0)
			testing.expect_value(t, len(tracking.allocation_map), 0)

			fault.fail_at, spy = 0, {}
			retried, refusal := resolve_through(HOME, xdg, allocator, io)
			testing.expect_value(t, retried, HOME + DEFAULT_DATABASE)
			testing.expect_value(t, refusal, "")
			testing.expect_value(t, spy.reads, 1)
			testing.expect_value(t, spy.probes, 1)
			testing.expect_value(t, len(tracking.allocation_map), 1)
			delete(retried, allocator)
			testing.expect_value(t, len(tracking.allocation_map), 0)
			testing.expect_value(t, len(tracking.bad_free_array), 0)
		}
	}
}

// Whatever is refused, a call releases all it allocated and never succeeds by
// accident. A result is one exact allocation that outlives the call's own memory.
@(test)
the_resolved_database_is_exact_owned_memory :: proc(t: ^testing.T) {
	check_join_refusals(t)
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil) {return}
	pattern := fmt.tprintf("%s/resolve.XXXXXX", string(base))
	template := make([]u8, len(pattern) + 1, context.temp_allocator)
	copy(template, pattern)
	made := posix.mkdtemp(raw_data(template))
	if !testing.expect(t, made != nil) {return}
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(made, raw_data(resolved[:]))
	if !testing.expect(t, real != nil) {return}
	directory := strings.clone(string(real), context.temp_allocator)
	folder := fmt.ctprintf("%s/noko", directory)
	config := fmt.ctprintf("%s/noko/config.toml", directory)
	defer {
		_ = posix.unlink(config)
		_ = posix.rmdir(folder)
		_ = posix.rmdir(strings.clone_to_cstring(directory, context.temp_allocator))
	}
	if !testing.expect(t, posix.mkdir(folder, transmute(posix.mode_t)u16(0o700)) == .OK) {return}

	for which in Config_Case {
		database := fmt.tprintf("%s%s", directory, DEFAULT_DATABASE)
		refusal := ""
		switch which {
		case .Absent:
		case .Configured:
			database = fmt.tprintf("%s/db.sqlite", directory)
			write_config(t, config, fmt.tprintf("[paths]\nevent_root = \"/a/events\"\ndatabase = \"%s\"\n", database))
		case .Invalid:
			write_config(t, config, "[paths\n")
			database, refusal = "", fmt.tprintf("invalid configuration at %s", string(config))
		case .Oversized:
			big := make([]u8, CONFIG_LIMIT + 1, context.temp_allocator)
			for &b in big {b = '#'}
			write_config(t, config, string(big))
			database, refusal = "", fmt.tprintf("invalid configuration at %s", string(config))
		}
		finished := false
		for allowed in 0 ..< 200 {
			tracking: mem.Tracking_Allocator
			mem.tracking_allocator_init(&tracking, context.allocator)
			defer mem.tracking_allocator_destroy(&tracking)
			tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
			budget := Budget{backing = mem.tracking_allocator(&tracking), left = allowed}
			allocator := mem.Allocator{budget_proc, &budget}
			got, message := resolve_database(directory, directory, allocator)
			if message == RESOLVE_NO_MEMORY {
				testing.expect_value(t, got, "")
				testing.expect_value(t, len(tracking.allocation_map), 0)
				continue
			}
			testing.expect_value(t, got, database)
			testing.expect_value(t, message, refusal)
			testing.expect_value(t, len(tracking.allocation_map), 1)
			for _, entry in tracking.allocation_map {
				testing.expect_value(t, entry.size, len(got) + len(message))
			}
			delete(got, allocator)
			delete(message, allocator)
			testing.expect_value(t, len(tracking.allocation_map), 0)
			testing.expect_value(t, len(tracking.bad_free_array), 0)
			finished = true
			break
		}
		testing.expect(t, finished)
	}
}
