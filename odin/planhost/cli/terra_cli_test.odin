#+test
package cli

// Independent Terra failure-path tests for the effectful composition:
// snapshot failures per surface prefix, arm failure after admission,
// write failure on success and validate output, oversize operand paths,
// and allocation failure inside the production open reached through
// execute_run. Every failure asserts exact bytes, exit status, and
// zero arm/start effects where no dispatch is permitted.

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import fr "../../flowrun"

@(test)
test_run_snapshot_failures_never_arm :: proc(t: ^testing.T) {
	// Strict: Io keeps the run prefix; Limit synthesizes the describe line;
	// Out_Of_Memory uses the static workflow line (design rule 1).
	f := Fake{data = transmute([]u8)string(FANOUT), status = .Io}
	testing.expect_value(t, run_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: io\n")
	testing.expect_value(t, f.arms, 0)

	f = {data = transmute([]u8)string(FANOUT), status = .Limit}
	testing.expect_value(t, run_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: Syntax Limit None $@0\n")

	f = {data = transmute([]u8)string(FANOUT), status = .Out_Of_Memory}
	testing.expect_value(t, run_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: out_of_memory\n")

	// Plain: the same snapshot failures keep the flowrun compact codes.
	f = {data = transmute([]u8)string(FANOUT), status = .Limit}
	testing.expect_value(t, run_fake(&f, {"f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: limit\n")

	f = {data = transmute([]u8)string(FANOUT), status = .Out_Of_Memory}
	testing.expect_value(t, run_fake(&f, {"f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: out_of_memory\n")
	testing.expect_value(t, f.starts, 0)
}

@(test)
test_validate_snapshot_failures :: proc(t: ^testing.T) {
	f := Fake{data = transmute([]u8)string(FANOUT), status = .Io}
	testing.expect_value(t, validate_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: io\n")

	f = {data = transmute([]u8)string(FANOUT), status = .Out_Of_Memory}
	testing.expect_value(t, validate_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: out_of_memory\n")

	f = {data = transmute([]u8)string(FANOUT), status = .Limit}
	testing.expect_value(t, validate_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: Syntax Limit None $@0\n")
	testing.expect_value(t, strings.to_string(f.out), "")
}

@(test)
test_run_arm_failure_after_admission_starts_nothing :: proc(t: ^testing.T) {
	f := Fake{data = transmute([]u8)string(FANOUT), arm_fails = true}
	testing.expect_value(t, run_fake(&f, {"f"}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: io\n")
	testing.expect_value(t, strings.to_string(f.out), "")
	testing.expect_value(t, f.starts, 0)
	testing.expect_value(t, f.joins, 0)
}

@(test)
test_run_and_validate_write_failures :: proc(t: ^testing.T) {
	// Every write fails, including the report itself: the observable is
	// exit 1 with no recorded output. The agent form proves the single
	// permitted dispatch still happened exactly once before the failure.
	f := Fake{data = transmute([]u8)string(AGENT), write_fails = true}
	grant_tail := []string{"--authorize-launch", "--claude", "/bin/claude", "--workdir", "/tmp", "--home", "/tmp", "f"}
	testing.expect_value(t, run_fake(&f, grant_tail), 1)
	testing.expect_value(t, strings.to_string(f.out), "")
	testing.expect_value(t, f.starts, 1)
	testing.expect_value(t, f.joins, 1)

	f = {data = transmute([]u8)string(FANOUT), write_fails = true}
	testing.expect_value(t, validate_fake(&f, {"--file", "f"}), 1)
	testing.expect_value(t, strings.to_string(f.out), "")
}

@(test)
test_oversize_path_is_io_before_snapshot :: proc(t: ^testing.T) {
	long := strings.repeat("x", fr.MAX_PATH_BYTES + 1, context.temp_allocator)
	f := Fake{data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, run_fake(&f, {long}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: io\n")
	testing.expect_value(t, f.snaps, 0)

	f = {data = transmute([]u8)string(FANOUT)}
	testing.expect_value(t, validate_fake(&f, {"--file", long}), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: io\n")
	testing.expect_value(t, f.snaps, 0)
}

@(test)
test_run_open_allocation_failure_static_lines :: proc(t: ^testing.T) {
	// The snapshot allocation succeeds; every allocation after it (the
	// production compile inside open) fails. Strict reports the static
	// line, plain the compact code. No arm, no start either way.
	Fail_After :: struct { attempts: int }
	proc_fail :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
		old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		a := (^Fail_After)(data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed {
			a.attempts += 1
			if a.attempts > 1 { return nil, .Out_Of_Memory }
		}
		return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
	}
	f := Fake{data = transmute([]u8)string(FANOUT)}
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h := Host{ctx = &f, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
		arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
	audit: Fail_After
	bad := mem.Allocator{procedure = proc_fail, data = &audit}
	testing.expect_value(t, execute_run(h, {"--file", "f"}, bad), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow: out_of_memory\n")
	testing.expect_value(t, f.arms, 0)
	testing.expect_value(t, f.starts, 0)

	f = {data = transmute([]u8)string(FANOUT)}
	audit = {}
	strings.builder_init(&f.out, context.temp_allocator)
	strings.builder_init(&f.err, context.temp_allocator)
	h.ctx = &f
	testing.expect_value(t, execute_run(h, {"f"}, bad), 1)
	testing.expect_value(t, strings.to_string(f.err), "noko: workflow run: out_of_memory\n")
	testing.expect_value(t, f.starts, 0)
}
