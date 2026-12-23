#+build darwin
package runhost

// Fault points of the task store. They exist only in the fixture driver built
// with -define:RUNHOST_DRIVER=true. Release builds compile every body away.

import "core:os"
import "core:sys/posix"
import "core:time"

// Keeps the imports used in release builds.
@(private)
task_fault_import_anchor :: proc() {
	_ = os.get_env_alloc
	_ = posix.getpid
	_ = time.sleep
}

// Stops the driver at a named cut, as a crash would.
task_cut :: proc(name: string) {
	when RUNHOST_DRIVER {
		if os.get_env_alloc("RH_CRASH_POINT", context.temp_allocator) == name {posix._exit(42)}
	}
}

@(private)
task_fault :: proc(name: string) -> (hit: bool) {
	_ = name
	when RUNHOST_DRIVER {
		hit = os.get_env_alloc("RH_TASK_FAULT", context.temp_allocator) == name
	}
	return
}

when RUNHOST_DRIVER {
	@(private)
	task_sql_count: int
}

// Fails the Nth statement of this process when RH_TASK_SQL_FAIL is N.
@(private)
task_sql_fault :: proc() -> (hit: bool) {
	when RUNHOST_DRIVER {
		want := os.get_env_alloc("RH_TASK_SQL_FAIL", context.temp_allocator)
		if want == "" {return false}
		n := 0
		for c in transmute([]u8)want {n = n * 10 + int(c - '0')}
		task_sql_count += 1
		hit = task_sql_count == n
	}
	return
}

// Holds the driver between owner acquisition and commit. The test changes the
// owner lock and then creates the release file.
@(private)
task_barrier :: proc() {
	when RUNHOST_DRIVER {
		dir := os.get_env_alloc("RH_TASK_BARRIER", context.temp_allocator)
		if dir == "" {return}
		reached := [1]u8{'1'}
		path := [1100]u8{}
		release := [1100]u8{}
		if len(dir) + 16 > len(path) {posix._exit(44)}
		n := copy(path[:], dir)
		copy(path[n:], "/reached")
		m := copy(release[:], dir)
		copy(release[m:], "/release")
		if os.write_entire_file(string(cstring(&path[0])), reached[:]) != nil {posix._exit(44)}
		for _ in 0 ..< 3000 {
			if posix.access(cstring(&release[0]), {}) == .OK {return}
			time.sleep(10 * time.Millisecond)
		}
		posix._exit(44)
	}
}
