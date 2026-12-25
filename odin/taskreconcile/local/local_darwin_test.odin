#+test
#+build darwin
package reconcilestore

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
	testing.expect_value(t, apply(database, ids, now), "")
	testing.expect_value(t, count(t, database, "SELECT fence FROM work_tasks"), 5)
	testing.expect_value(t, apply(database, ids, now), tr.refusal_message(.Not_Found))
	testing.expect_value(t, count(t, database, "SELECT version FROM work_tasks"), 2)
}
