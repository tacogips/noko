#+build darwin
package reconcilestore

@require import "core:os"
@require import "core:sys/posix"

// This build-only probe pauses at a real effect boundary. It has no authority
// to select a task, permit a write or substitute an execution result.
task_run_durability_boundary :: proc(point: string) {
	when #config(NOKO_CATALOG_DURABILITY_PROBE, false) {
		setting := os.get_env_alloc("NOKO_CATALOG_DURABILITY_TEST", context.allocator)
		defer delete(setting)
		if setting != point {return}
		signal, control: posix.stat_t
		if posix.fstat(posix.FD(3), &signal) != .OK || posix.fstat(posix.FD(4), &control) != .OK {return}
		if transmute(u16)signal.st_mode & 0o170000 != 0o010000 || transmute(u16)control.st_mode & 0o170000 != 0o010000 {return}
		if signal.st_dev == control.st_dev && signal.st_ino == control.st_ino {return}
		wait := posix.pollfd{fd = 4, events = {.IN}}
		if posix.poll(&wait, 1, 1000) != 1 || .IN not_in wait.revents {return}
		grant: [8]u8
		if posix.read(posix.FD(4), &grant[0], 8) != len(grant) || string(grant[:]) != "NOKODUR1" {return}
		marker := "D\n"
		if posix.write(posix.FD(3), raw_data(marker), len(marker)) != len(marker) {return}
		_ = posix.poll(&wait, 1, 10000)
	}
}
