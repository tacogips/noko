package main

// Public consumer of runhost for the historical read checks.
//
//   history_control STORE RUN_ID cancel REVISION   guarded control cancel
//   history_control STORE RUN_ID resume REVISION   guarded control resume
//   history_control STORE RUN_ID snapshot          public status_snapshot
//   history_control STORE RUN_ID alloc DIR         CLI status under allocation failure
//
// The alloc mode fails each allocation of the CLI status path in turn and
// checks that every live block is released. DIR receives the captured stdout.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import runhost "../../../odin/runhost"

MAX_INJECTIONS :: 256

admit :: proc(ctx: rawptr) -> bool {return true}
signalled :: proc(ctx: rawptr) -> bool {return false}
arm :: proc(ctx: rawptr) -> bool {return true}
disarm :: proc(ctx: rawptr) {}

Failing :: struct {
	track:          mem.Tracking_Allocator,
	fail_at, count: int,
}

failing_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return mem.tracking_allocator_proc(&f.track, mode, size, alignment, old_memory, old_size, loc)
}

// One CLI status call with stdout redirected into `capture`.
status_once :: proc(args: []string, capture: string, f: ^Failing) -> (code: int, printed: string, ok: bool) {
	path := strings.clone_to_cstring(capture, context.temp_allocator)
	fd := posix.open(path, {.CREAT, .TRUNC, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {
		return
	}
	defer posix.close(fd)
	saved := posix.dup(posix.FD(1))
	if saved < 0 {
		return
	}
	defer posix.close(saved)
	if posix.dup2(fd, posix.FD(1)) < 0 {
		return
	}
	{
		context.allocator = mem.Allocator{procedure = failing_proc, data = f}
		code = runhost.process_main("status", args)
	}
	if posix.dup2(saved, posix.FD(1)) < 0 {
		return
	}
	data, err := os.read_entire_file(capture, context.temp_allocator)
	return code, string(data), err == nil
}

// The first line is the uninjected read. Later lines compare against it.
allocation_failures :: proc(args: []string, dir: string) -> bool {
	capture := fmt.tprintf("%s/capture", dir)
	want: string
	for at in 0 ..= MAX_INJECTIONS {
		f := Failing{fail_at = at}
		mem.tracking_allocator_init(&f.track, context.allocator)
		defer mem.tracking_allocator_destroy(&f.track)
		code, printed, ok := status_once(args, capture, &f)
		if !ok {
			return false
		}
		if at == 0 {
			want = strings.clone(printed, context.temp_allocator)
		}
		injected := at > 0 && f.count >= at
		shown := "other"
		if len(printed) == 0 {
			shown = "empty"
		} else if printed == want {
			shown = "same"
		}
		fmt.printfln("at=%d injected=%v code=%d printed=%s live=%d bad=%d", at, injected, code, shown,
			len(f.track.allocation_map), len(f.track.bad_free_array))
		if at > 0 && !injected {
			return true
		}
	}
	return false
}

guarded_call :: proc(op: runhost.Operation, store, rid, revision: string) -> bool {
	req := runhost.control_request(op, rid, store, revision, "", nil) or_return
	checked := req_revision(revision) or_return
	guard := runhost.Control_Guard{op = op, revision = checked, admit = admit}
	platform := runhost.native_control_platform(signalled, nil, arm, disarm)
	res := runhost.control_execute(req, &guard, platform, context.allocator)
	fmt.printfln("outcome=%v checks=%d admissions=%d", res.outcome, guard.owner_checks, guard.admissions)
	return true
}

req_revision :: proc(text: string) -> (value: u64, ok: bool) {
	for c in text {
		if c < '0' || c > '9' {
			return 0, false
		}
		value = value * 10 + u64(c - '0')
	}
	return value, len(text) > 0
}

run :: proc(args: []string) -> bool {
	if len(args) < 3 {
		return false
	}
	store, rid, mode := args[0], args[1], args[2]
	tail := []string{"--store", store, "--run-id", rid}
	switch mode {
	case "cancel", "resume":
		if len(args) != 4 {
			return false
		}
		op: runhost.Operation = .Cancel if mode == "cancel" else .Resume
		return guarded_call(op, store, rid, args[3])
	case "snapshot":
		out: runhost.Report
		code := runhost.status_snapshot(tail, &out)
		fmt.printfln("kind=%v code=%d", out.kind, code)
		return true
	case "alloc":
		if len(args) != 4 {
			return false
		}
		return allocation_failures(tail, args[3])
	}
	return false
}

main :: proc() {
	if !run(os.args[1:]) {
		fmt.eprintln("history_control: failed")
		os.exit(2)
	}
}
