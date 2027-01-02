// Test driver for odin/topiccli. It is a separate consumer of the public
// packages. It is the only place that supplies a synthetic clock to the
// command, it counts store calls, allocations, leaks and descriptors, it can
// fail the Nth allocation, and it drives the real store admission and receipt
// calls as a typed consumer. The noko executable has none of these hooks.
//
//   driver cli SECS|fail|huge ARGS...     one command with a fixed trusted clock
//   driver sweep SECS ARGS...             fail allocation 1, 2, ... until success
//   driver admit DIR BOT TOPIC REV REQ [CUT [die]]
//   driver receipt DIR BOT TOPIC REV REQ
//
// DIR is an existing private directory. Summary lines go to stderr after the
// command's own output and start with "driver:".
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:sys/posix"
import tc "../../../odin/topiccli"
import tp "../../../odin/topics"
import store "../../../odin/topics/store"
import wb "../../../odin/workboard"

Fixed :: struct {
	secs: u64,
	ok:   bool,
}

fixed_sample :: proc(data: rawptr) -> (u64, bool) {
	f := (^Fixed)(data)
	return f.secs, f.ok
}

// Wraps an allocator and fails the fail_at-th allocation, zero never fails.
Fail :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int,
}

fail_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Fail)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.fail_at != 0 && f.count == f.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

open_fds :: proc() -> (n: int) {
	for i in 3 ..< 128 {
		if posix.fcntl(posix.FD(i), .GETFD) != -1 {n += 1}
	}
	return
}

Run :: struct {
	outcome: tc.Outcome,
	leaks:   int,
	bad:     int,
	allocs:  int,
}

run_once :: proc(args: []string, clock: Fixed, fail_at: int, out_fd, err_fd: i32) -> (r: Run) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	fail := Fail{backing = mem.tracking_allocator(&track), fail_at = fail_at}
	allocator := mem.Allocator{procedure = fail_proc, data = &fail}
	fixed := clock
	source := tc.Clock{data = &fixed, sample = fixed_sample}
	r.outcome = tc.run_clock(args, tc.Streams{out_fd = out_fd, err_fd = err_fd}, source, allocator)
	r.leaks = len(track.allocation_map)
	r.bad = len(track.bad_free_array)
	r.allocs = fail.count
	return
}

clock_of :: proc(text: string) -> Fixed {
	switch text {
	case "fail": return Fixed{0, false}
	case "huge": return Fixed{1 << 63, true}
	}
	v, ok := strconv.parse_u64(text)
	if !ok {os.exit(64)}
	return Fixed{v, true}
}

number :: proc(text: string) -> u64 {
	v, ok := strconv.parse_u64(text)
	if !ok {os.exit(64)}
	return v
}

open_dir :: proc(path: string) -> i32 {
	fd := posix.open(fmt.ctprintf("%s", path), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {os.exit(65)}
	return i32(fd)
}

main :: proc() {
	args := os.args
	if len(args) < 3 {os.exit(64)}
	switch args[1] {
	case "cli":
		if len(args) < 4 {os.exit(64)}
		before := open_fds()
		r := run_once(args[3:], clock_of(args[2]), 0, 1, 2)
		fmt.eprintfln("driver: code=%d calls=%d leaks=%d bad=%d fds=%d", r.outcome.code, r.outcome.calls, r.leaks, r.bad, open_fds() - before)
		os.exit(r.outcome.code)
	case "sweep":
		if len(args) < 4 {os.exit(64)}
		null := i32(posix.open("/dev/null", {.WRONLY, .CLOEXEC}))
		if null < 0 {os.exit(65)}
		clock := clock_of(args[2])
		before := open_fds()
		for k in 1 ..= 256 {
			r := run_once(args[3:], clock, k, null, null)
			fmt.printfln("sweep k=%d code=%d reason=%v leaks=%d bad=%d fds=%d allocs=%d", k, r.outcome.code, r.outcome.reason, r.leaks, r.bad, open_fds() - before, r.allocs)
			if r.outcome.code == 0 {os.exit(0)}
		}
		os.exit(66)
	case "admit", "receipt":
		if len(args) < 7 {os.exit(64)}
		dir := open_dir(args[2])
		defer posix.close(posix.FD(dir))
		bot := tp.MainBot_ID(number(args[3]))
		topic, tok := wb.topic_make(args[4])
		if !tok {os.exit(64)}
		key := tp.Key{bot, topic, tp.Revision(number(args[5]))}
		request := tp.Request_ID(number(args[6]))
		if args[1] == "receipt" {
			state, why := store.receipt(dir, bot, topic, key, request)
			fmt.printfln("state=%v reason=%v", state, why)
			return
		}
		opts := store.Options{}
		if len(args) > 7 {opts.cut = int(number(args[7]))}
		opts.die = len(args) > 8 && args[8] == "die"
		r := store.admit(dir, bot, topic, key, request, context.allocator, opts)
		fmt.printfln("reason=%v fresh=%v", r.reason, r.fresh)
	case:
		os.exit(64)
	}
}
