#+build darwin
package runhost

// Driver-only scripted clocks and deterministic crash cuts for the progress
// restart suite (tests/progress_cuts). Every declaration sits under
// RUNHOST_DRIVER, so release builds carry none of the names or strings.
//
// RH_CUT="EVENT_FD,REPLY_FD" names two inherited pipes. RH_CUT_ARM lists
// point/op/occurrence rows separated by ';'. At an armed row the coordinator
// writes one fixed ready frame and blocks for one fixed reply frame. The reply
// repeats the row, says go or die, and may move the scripted clock. RH_CLOCK
// is the initial clock "wall,elapsed,valid,boot". A clock row is the advance
// in milliseconds from the sealed start. A pinned clock reads the larger of the
// two advances and stays stable until the next row. RH_ORIGIN_BACK=MS needs
// RH_CLOCK and moves the start of a fresh run MS before the native reading, so a
// later reader on the real clock finds the deadline passed without waiting.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private)
cuts_import_anchor :: proc() {
	_ = fr.native_now_ms
	_ = rs.Outcome.Success
	_ = os.get_env_alloc
	_ = strconv.parse_u64_of_base
	_ = strings.index
	_ = posix.getpid
	_ = st.Owner{}
	_ = time.sleep
}

when RUNHOST_DRIVER {

	// RH_GIT_SHORT is part of a path. The first write of a git step's index copy
	// to such a file stops at the git_index_write cut and then writes only half,
	// so the copy has to check its limits again. With RH_GIT_SHORT_UNTIL=cancel
	// the half is written only after the job saw the cancel. ctx is the job.
	@(private)
	git_write :: proc(ctx: rawptr, fd: posix.FD, data: []u8) -> (int, posix.Errno) {
		@(static) fired: bool // one git job per driver case
		count := len(data)
		wanted := os.get_env_alloc("RH_GIT_SHORT", context.temp_allocator)
		path: [1024]u8
		// F_GETPATH.
		if !fired && wanted != "" && count > 1 && posix.fcntl(fd, transmute(posix.FCNTL_Cmd)i32(50), &path) == 0 &&
		   strings.contains(string(cstring(raw_data(path[:]))), wanted) {
			fired = true
			st.probe_cut("git_index_write")
			if os.get_env_alloc("RH_GIT_SHORT_UNTIL", context.temp_allocator) == "cancel" {
				for _ in 0 ..< CUT_TIMEOUT_MS {
					if fr.job_cancelled(ctx) {break}
					time.sleep(time.Millisecond)
				}
			}
			count /= 2
		}
		n := posix.write(fd, raw_data(data), uint(count))
		return int(n), posix.errno() if n < 0 else .NONE
	}

	@(private)
	CUT_FRAME :: 128
	@(private)
	CUT_ARMS :: 8
	// A real timeout, independent of the scripted clock.
	@(private)
	CUT_TIMEOUT_MS :: 60_000

	@(private)
	Cut_Arm :: struct {
		point, op: string,
		occur:     int,
		seen:      int,
	}

	@(private)
	Cut_State :: struct {
		ready:              bool,
		event_fd, reply_fd: i32,
		arms:               [CUT_ARMS]Cut_Arm,
		arm_n:              int,
		// Scripted clock.
		pinned:             bool,
		lost:               bool,
		boot_flip:          bool,
		wall, elapsed:      u64,
		origin:             u64,
		origin_set:         bool,
		origin_back:        u64,
		// The record being published.
		op:                 string,
		attempt, revision:  u64,
	}

	@(private)
	cut: Cut_State

	// A malformed control input stops the driver, so a bad script never passes.
	@(private)
	cut_fail :: proc() {
		driver__exit(45)
	}

	@(private)
	cut_number :: proc(text: string) -> u64 {
		v, ok := strconv.parse_u64_of_base(text, 10)
		if !ok {
			cut_fail()
		}
		return v
	}

	// Apply one clock row. "-" keeps a reading. A reading below the previous one
	// is a regression and becomes the ordinary lost sample.
	@(private)
	cut_clock_row :: proc(wall, elapsed, valid, boot: string) {
		if wall != "-" || elapsed != "-" {
			w, e := cut.wall, cut.elapsed
			if wall != "-" {
				w = cut_number(wall)
			}
			if elapsed != "-" {
				e = cut_number(elapsed)
			}
			if w < cut.wall || e < cut.elapsed {
				cut.lost = true
			}
			cut.wall, cut.elapsed, cut.pinned = w, e, true
		}
		switch valid {
		case "1":
		case "0": cut.lost = true
		case: cut_fail()
		}
		switch boot {
		case "0":
		case "1": cut.boot_flip = true
		case: cut_fail()
		}
	}

	@(private)
	cut_init :: proc() {
		if cut.ready {
			return
		}
		cut.ready = true
		cut.op = "-"
		clock := os.get_env_alloc("RH_CLOCK", context.allocator)
		if clock != "" {
			f := strings.split(clock, ",", context.allocator)
			if len(f) != 4 {
				cut_fail()
				return
			}
			cut_clock_row(f[0], f[1], f[2], f[3])
		}
		back := os.get_env_alloc("RH_ORIGIN_BACK", context.allocator)
		if back != "" {
			cut.origin_back = cut_number(back)
			if cut.origin_back == 0 || !cut.pinned {
				cut_fail()
			}
		}
		pipes := os.get_env_alloc("RH_CUT", context.allocator)
		arms := os.get_env_alloc("RH_CUT_ARM", context.allocator)
		if pipes == "" {
			if arms != "" {
				cut_fail()
			}
			return
		}
		fds := strings.split(pipes, ",", context.allocator)
		if len(fds) != 2 {
			cut_fail()
			return
		}
		cut.event_fd = i32(cut_number(fds[0]))
		cut.reply_fd = i32(cut_number(fds[1]))
		for fd in ([2]i32{cut.event_fd, cut.reply_fd}) {
			// F_SETFD with FD_CLOEXEC.
			if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(2), i32(1)) < 0 {
				cut_fail()
			}
		}
		if arms == "" {
			return
		}
		for row in strings.split(arms, ";", context.allocator) {
			f := strings.split(row, "/", context.allocator)
			if len(f) != 3 || cut.arm_n >= CUT_ARMS {
				cut_fail()
				return
			}
			arm := Cut_Arm{point = f[0], op = f[1], occur = int(cut_number(f[2]))}
			if !cut_op_valid(arm.op) || arm.occur <= 0 {
				cut_fail()
				return
			}
			for i in 0 ..< cut.arm_n {
				other := cut.arms[i]
				if other.point == arm.point && other.op == arm.op && other.occur == arm.occur {
					cut_fail()
				}
			}
			cut.arms[cut.arm_n] = arm
			cut.arm_n += 1
		}
	}

	@(private)
	cut_clock_now :: proc() -> (ms: u64, ok: bool, handled: bool) {
		if cut.lost {
			return 0, false, true
		}
		if !cut.pinned {
			return 0, false, false
		}
		header: rs.Header
		state := Driver_Binding.Valid
		if !cut.origin_set {
			header, state = driver_header()
			if state == .Absent && cut.origin_back != 0 {
				start, valid := cut_origin_before(fr.native_now_ms(), cut.origin_back)
				if !valid {
					cut_fail()
				}
				return start, true, true
			}
		}
		fail: bool
		ms, ok, handled, fail = cut_clock_apply(&cut, header, state)
		if fail {
			cut_fail()
		}
		return
	}

	// The start of a fresh run set back from the native reading. Zero is the lost
	// clock value, so a reading that does not exceed the shift is refused.
	@(private)
	cut_origin_before :: proc(native, back: u64) -> (start: u64, ok: bool) {
		if native <= back {
			return 0, false
		}
		return native - back, true
	}

	// The scripted reading for one binding state. The first valid binding fixes
	// the origin, whatever its value. fail asks the caller to stop the driver.
	@(private)
	cut_clock_apply :: proc(c: ^Cut_State, header: rs.Header, state: Driver_Binding) -> (ms: u64, ok: bool, handled: bool, fail: bool) {
		if !c.origin_set {
			switch state {
			case .Absent:
				// Before the binding exists the origin is the native reading.
				return 0, false, false, false
			case .Invalid:
				return 0, false, true, true
			case .Valid:
				c.origin = header.start_ms
				c.origin_set = true
			}
		}
		advance := max(c.wall, c.elapsed)
		if advance > max(u64) - c.origin {
			return 0, false, true, false
		}
		return c.origin + advance, true, true, false
	}

	// The name an armed row uses for a published record. The switch is
	// exhaustive, so a new operation cannot build until it has a name.
	@(private)
	cut_op_name :: proc(op: rs.Operation) -> string {
		switch op {
		case .Reserve: return "reserve"
		case .Dispatch: return "dispatch"
		case .Complete: return "complete"
		case .Poll: return "poll"
		case .Progress: return "progress"
		case .Stop: return "stop"
		case .Recover: return "recover"
		case .Replace_Reserve: return "replace"
		case .Park: return "park"
		case .Answer_True, .Answer_False: return "answer"
		case .Reconcile: return "reconcile"
		case .Loss: return "loss"
		case .Prompt_Reject: return "prompt_reject"
		case .Prompt_Retry: return "prompt_retry"
		case .Watch_Meta: return "watch_meta"
		}
		unreachable()
	}

	// "-" names a point with no published record.
	@(private)
	cut_op_valid :: proc(name: string) -> bool {
		if name == "-" {
			return true
		}
		for op in rs.Operation {
			if cut_op_name(op) == name {
				return true
			}
		}
		return false
	}

	@(private)
	cut_record :: proc(record: rs.Record) {
		key := record.event.key
		if record.issued_count > 0 {
			key = record.issued[0]
		}
		cut.op = cut_op_name(record.event.op)
		cut.attempt = key.attempt
		cut.revision = record.revision
	}

	// Image and evidence files of the immutable write path.
	@(private)
	cut_file :: proc(written: bool, name: string) {
		if strings.has_prefix(name, "i-") {
			cut_point(written ? "cut_image_written" : "cut_image_synced", cut.op, cut.attempt, cut.revision)
		} else if strings.has_prefix(name, "e-") {
			cut_point(written ? "cut_evidence_written" : "cut_evidence_synced", cut.op, cut.attempt, cut.revision)
		}
	}

	@(private)
	cut_point :: proc(point, op: string, attempt, revision: u64) {
		for i in 0 ..< cut.arm_n {
			arm := &cut.arms[i]
			if arm.point != point || arm.op != op {
				continue
			}
			arm.seen += 1
			if arm.seen == arm.occur {
				cut_exchange(arm^, attempt, revision)
			}
		}
	}

	@(private)
	cut_exchange :: proc(arm: Cut_Arm, attempt, revision: u64) {
		frame: [CUT_FRAME]u8
		for i in 0 ..< CUT_FRAME {
			frame[i] = ' '
		}
		sb := strings.builder_from_bytes(frame[:CUT_FRAME - 1])
		strings.write_string(&sb, "ready ")
		strings.write_u64(&sb, u64(posix.getpid()))
		strings.write_byte(&sb, ' ')
		strings.write_string(&sb, arm.point)
		strings.write_byte(&sb, ' ')
		strings.write_string(&sb, arm.op)
		for v in ([3]u64{u64(arm.occur), attempt, revision}) {
			strings.write_byte(&sb, ' ')
			strings.write_u64(&sb, v)
		}
		frame[CUT_FRAME - 1] = '\n'
		if posix.write(posix.FD(cut.event_fd), raw_data(frame[:]), uint(CUT_FRAME)) != CUT_FRAME {
			cut_fail()
		}
		reply: [CUT_FRAME]u8
		got := 0
		for got < CUT_FRAME {
			p := [1]posix.pollfd{{fd = posix.FD(cut.reply_fd), events = {.IN}}}
			if posix.poll(raw_data(p[:]), 1, CUT_TIMEOUT_MS) <= 0 {
				cut_fail()
			}
			n := int(posix.read(posix.FD(cut.reply_fd), raw_data(reply[got:]), uint(CUT_FRAME - got)))
			if n <= 0 {
				cut_fail()
			}
			got += n
		}
		if reply[CUT_FRAME - 1] != '\n' {
			cut_fail()
		}
		f := strings.fields(string(reply[:CUT_FRAME - 1]), context.temp_allocator)
		if len(f) != 8 || f[1] != arm.point || f[2] != arm.op || cut_number(f[3]) != u64(arm.occur) {
			cut_fail()
			return
		}
		switch f[0] {
		case "die": driver__exit(42)
		case "go": cut_clock_row(f[4], f[5], f[6], f[7])
		case: cut_fail()
		}
	}
}
