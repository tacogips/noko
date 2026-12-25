#+test
package main

import ops "../../containerops"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// The recording openers never start a process. Tests run on one thread.
@(private = "file")
opened_count: int
@(private = "file")
opened_exactly: bool

@(private = "file")
record_open :: proc(program, url: string) -> bool {
	opened_count += 1
	opened_exactly = program == "/usr/bin/open" && url == "https://github.com/apple/container/releases"
	return true
}

@(private = "file")
refuse_open :: proc(program, url: string) -> bool {
	opened_count += 1
	return false
}

@(private = "file")
setup_output :: proc(t: ^testing.T, args: []string, open: Cops_Opener) -> (code: int, out: string, err: string) {
	out_pipe, err_pipe: [2]posix.FD
	testing.expect(t, posix.pipe(&out_pipe) == .OK && posix.pipe(&err_pipe) == .OK)
	code = container_setup_run(args, i32(out_pipe[1]), i32(err_pipe[1]), open)
	posix.close(out_pipe[1])
	posix.close(err_pipe[1])
	// Every output is far below the pipe capacity.
	read_all :: proc(fd: posix.FD) -> string {
		buf := make([]u8, 4096, context.temp_allocator)
		// Offsets are int. An unsigned hint on len must not reach the subtraction.
		capacity := int(len(buf))
		done := 0
		for done < capacity {
			left := capacity - done
			n := posix.read(fd, raw_data(buf[done:]), uint(left))
			if n < 0 && posix.errno() == .EINTR {continue}
			if n <= 0 {break}
			done += int(n)
		}
		posix.close(fd)
		return string(buf[:done])
	}
	return code, read_all(out_pipe[0]), read_all(err_pipe[0])
}

@(test)
container_setup_opener_runs_only_for_open_installer :: proc(t: ^testing.T) {
	opened_count = 0
	for args in ([][]string{{}, {"--dry-run"}, {"--print-script"}, {"--yes"}, {"--help"}, {"--open-installer", "--yes"}, {"--open-installer", "--help"}}) {
		_, _, _ = setup_output(t, args, record_open)
	}
	testing.expect_value(t, opened_count, 0)
	code, out, err := setup_output(t, {"--open-installer", "--output", "json"}, record_open)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out, "")
	testing.expect_value(t, err, "")
	testing.expect_value(t, opened_count, 1)
	testing.expect(t, opened_exactly)
}

@(test)
container_setup_reports_opener_failure_and_refusals :: proc(t: ^testing.T) {
	opened_count = 0
	code, out, err := setup_output(t, {"--open-installer"}, refuse_open)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, out, "")
	testing.expect_value(t, err, "could not open installer\n")
	testing.expect_value(t, opened_count, 1)
	code, out, err = setup_output(t, {"--yes"}, refuse_open)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, out, "")
	testing.expect_value(t, err, "no pinned installation steps are available for this platform; use --open-installer\n")
	code, out, _ = setup_output(t, {"--print-script", "--output=json"}, refuse_open)
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.has_prefix(out, "# Install apple-container\n"))
	code, out, err = setup_output(t, {"--dry-run", "--print-script"}, refuse_open)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, out, "")
	testing.expect(t, strings.contains(err, ops.SETUP_USAGE))
	testing.expect_value(t, opened_count, 1)
}

@(test)
container_runner_bounds_deadline_output_and_exit :: proc(t: ^testing.T) {
	out, reason := cops_run({"/bin/sh", "-c", "printf ok"}, 30)
	testing.expect_value(t, out, "ok")
	testing.expect_value(t, reason, "")
	_, reason = cops_run({"/bin/sh", "-c", "exit 7"}, 30)
	testing.expect_value(t, reason, "container command failed")
	_, reason = cops_run({"/bin/sh", "-c", "kill -9 $$"}, 30)
	testing.expect_value(t, reason, "container command failed")
	_, reason = cops_run({"/bin/sh", "-c", "/bin/sleep 30"}, 1)
	testing.expect_value(t, reason, "container command timed out")
	out, reason = cops_run({"/usr/bin/head", "-c", "1048576", "/dev/zero"}, 30)
	testing.expect_value(t, len(out), COPS_STREAM_BYTES)
	testing.expect_value(t, reason, "")
	_, reason = cops_run({"/usr/bin/head", "-c", "1048577", "/dev/zero"}, 30)
	testing.expect_value(t, reason, "container command output is too large")
}
