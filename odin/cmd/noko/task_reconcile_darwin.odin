#+build darwin
package main

// `noko task reconcile --expired-leases [--dry-run]`
// (docs/migration/noko-task-reconcile.md). Usage errors exit 2 before any store
// access. The session list is published only after the scan or commit.

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:time"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import tr "../../taskreconcile"
import trl "../../taskreconcile/local"
import workcli "../../workcli"

TASK_RECONCILE_USAGE :: "usage: noko task reconcile --expired-leases [--dry-run]\n"

@(private = "file")
reconcile_fail :: proc(message: string, code: int) -> int {
	_ = pdfcli.write_all(.Err, message)
	_ = pdfcli.write_all(.Err, "\n")
	return code
}

@(private = "file")
environment_value :: proc(name: cstring) -> string {
	value := posix.getenv(name)
	return "" if value == nil else string(value)
}

task_reconcile_main :: proc(args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	parsed, refusal, ok := workcli.reconcile_parse(args)
	if !ok {
		_ = pdfcli.write_all(.Err, refusal.before)
		_ = pdfcli.write_all(.Err, refusal.option)
		_ = pdfcli.write_all(.Err, refusal.after)
		_ = pdfcli.write_all(.Err, "\n")
		_ = pdfcli.write_all(.Err, TASK_RECONCILE_USAGE)
		return 2
	}
	storage: virtual.Arena
	if virtual.arena_init_growing(&storage) != nil {return reconcile_fail("noko task: error: out of memory", 1)}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	database, invalid := trl.resolve_database(environment_value("HOME"), environment_value("XDG_CONFIG_HOME"), arena)
	if invalid != "" {return reconcile_fail(invalid, 2)}
	if !parsed.expired_leases {return reconcile_fail("--expired-leases is required", 1)}
	return task_reconcile_run(database, parsed.dry_run, arena)
}

@(private = "file")
task_reconcile_run :: proc(database: string, dry_run: bool, arena: mem.Allocator) -> int {
	// One instant selects and later revalidates the whole batch.
	now := tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
	ids, failed := trl.scan(database, now, arena)
	if failed != "" {return reconcile_fail(failed, 1)}
	if !dry_run {
		if failure := trl.apply(database, ids, now, arena); failure != "" {return reconcile_fail(failure, 1)}
	}
	line := strings.concatenate({tr.render_sessions(ids, arena), "\n"}, arena)
	return 0 if pdfcli.write_all(.Out, line) else 1
}
