package main

import "core:c"
import "core:strconv"
import "core:sys/posix"
import "core:time"
import journal "../../../../odin/connectors/intentstore"
import soc "../../../../odin/connectors/soceffects"

_ :: c
_ :: strconv
_ :: posix
_ :: time
_ :: soc

when journal.RACE_AUDIT {
	Race_FD :: enum {Event, Ticket, Directory, Ready, Release}
	RACE_FD_ENV :: [Race_FD]cstring{
		.Event = "NOKO_X_RACE_EVENT_FD", .Ticket = "NOKO_X_RACE_TICKET_FD",
		.Directory = "NOKO_X_RACE_DIR_FD", .Ready = "NOKO_X_RACE_READY_FD",
		.Release = "NOKO_X_RACE_RELEASE_FD",
	}

	Race_Checkpoint :: enum {
		None, Before_Consume, After_Consume, After_Action_Claim, After_Phase_Claim,
		Before_Wire, After_Receipt, Consumed_Missing, Resolution_Missing,
		Exclusive_Consumed, Exclusive_Action, Exclusive_Claim, Exclusive_Receipt,
		Written_Consumed, Written_Action, Written_Claim, Written_Receipt,
	}
	RACE_HOLD_NAMES :: [Race_Checkpoint]string{
		.None = "", .Before_Consume = "Before_Consume@0", .After_Consume = "After_Consume@0",
		.After_Action_Claim = "After_Action_Claim@0", .After_Phase_Claim = "After_Phase_Claim@1",
		.Before_Wire = "Before_Wire@1", .After_Receipt = "After_Receipt@1",
		.Consumed_Missing = "Consumed_Missing", .Resolution_Missing = "Resolution_Missing@1",
		.Exclusive_Consumed = "Exclusive_Consumed", .Exclusive_Action = "Exclusive_Action",
		.Exclusive_Claim = "Exclusive_Claim", .Exclusive_Receipt = "Exclusive_Receipt",
		.Written_Consumed = "Written_Consumed", .Written_Action = "Written_Action",
		.Written_Claim = "Written_Claim", .Written_Receipt = "Written_Receipt",
	}

	Race_Control :: struct {
		fds: [Race_FD]posix.FD, // Owned by the invocation, zero denotes absence.
		hold: Race_Checkpoint,
		arrived, released: bool,
		deadline: time.Tick,
		mapping: Race_Mapping,
	}

	@(private, thread_local)
	active_race_control: ^Race_Control

	race_fd_parse :: proc(value: string) -> (posix.FD, bool) {
		if len(value) == 0 {return 0, false}
		for byte in transmute([]u8)value {
			if byte < '0' || byte > '9' {return 0, false}
		}
		fd, ok := strconv.parse_u64(value, 10)
		if !ok || fd < 3 || fd > u64(max(c.int)) {return 0, false}
		return posix.FD(fd), true
	}

	race_read_control :: proc(control: ^Race_Control, pin_only: bool) -> bool {
		names := RACE_FD_ENV
		for key in Race_FD {
			value := posix.getenv(names[key])
			if value == nil {continue}
			fd, parsed := race_fd_parse(string(value))
			if !parsed {return false}
			for prior in control.fds {
				if fd == prior {return false}
			}
			// Check inheritance before opening any fixture path that could recycle this number.
			if posix.fcntl(fd, .GETFD) < 0 {return false}
			control.fds[key] = fd
		}
		hold := posix.getenv("NOKO_X_RACE_HOLD")
		if hold != nil {
			names := RACE_HOLD_NAMES
			for checkpoint in Race_Checkpoint {
				if checkpoint != .None && string(hold) == names[checkpoint] {
					control.hold = checkpoint
					break
				}
			}
			if control.hold == .None {return false}
		}
		ready, release := control.fds[.Ready] != 0, control.fds[.Release] != 0
		event, ticket, dir := control.fds[.Event] != 0, control.fds[.Ticket] != 0, control.fds[.Directory] != 0
		if pin_only {return dir && !event && !ticket && !ready && !release && control.hold == .None}
		return event == ticket && ticket == dir &&
			ready == release && release == (control.hold != .None) && (!ready || event)
	}

	race_fd_flags :: proc(fd: posix.FD) -> (posix.O_Flags, bool) {
		flags := posix.fcntl(fd, .GETFL)
		if flags < 0 {return {}, false}
		return transmute(posix.O_Flags)i32(flags), true
	}

	race_pin_matches :: proc(pin, actual: posix.FD) -> bool {
		if pin < 3 || actual < 3 || pin == actual {return false}
		flags, ok := race_fd_flags(pin)
		pinned, opened: posix.stat_t
		return ok && flags & posix.O_ACCMODE == {} &&
			posix.fstat(pin, &pinned) == .OK && posix.fstat(actual, &opened) == .OK &&
			u32(transmute(posix._mode_t)pinned.st_mode) == 0o040700 &&
			pinned.st_mode == opened.st_mode && pinned.st_uid == posix.geteuid() &&
			pinned.st_uid == opened.st_uid && pinned.st_dev == opened.st_dev && pinned.st_ino == opened.st_ino
	}

	race_prepare_pipes :: proc(ready, release: posix.FD) -> bool {
		if ready < 3 || release < 3 || ready == release {return false}
		ready_flags, ready_ok := race_fd_flags(ready)
		release_flags, release_ok := race_fd_flags(release)
		ready_info, release_info: posix.stat_t
		if !ready_ok || !release_ok || ready_flags & posix.O_ACCMODE != {.WRONLY} ||
		   release_flags & posix.O_ACCMODE != {} ||
		   posix.fstat(ready, &ready_info) != .OK || posix.fstat(release, &release_info) != .OK ||
		   u32(transmute(posix._mode_t)ready_info.st_mode) & 0o170000 != 0o010000 ||
		   u32(transmute(posix._mode_t)release_info.st_mode) & 0o170000 != 0o010000 ||
		   (ready_info.st_ino != 0 && ready_info.st_dev == release_info.st_dev &&
		    ready_info.st_ino == release_info.st_ino) {return false}
		ready_flags += {.NONBLOCK}
		release_flags += {.NONBLOCK}
		F_SETNOSIGPIPE :: 73 // Darwin; a lost readiness reader must report EPIPE.
		return posix.fcntl(ready, posix.FCNTL_Cmd(F_SETNOSIGPIPE), c.int(1)) == 0 &&
			posix.fcntl(ready, .SETFL, transmute(c.int)ready_flags) == 0 &&
			posix.fcntl(release, .SETFL, transmute(c.int)release_flags) == 0
	}

	race_poll :: proc(fd: posix.FD, event: posix.Poll_Event, deadline: time.Tick) -> bool {
		for {
			left := time.tick_diff(time.tick_now(), deadline)
			if left <= 0 {return false}
			ms := 1 + (left - 1) / time.Millisecond
			poll := posix.pollfd{fd = fd, events = event}
			count := posix.poll(&poll, 1, c.int(min(ms, time.Duration(max(c.int)))))
			if count < 0 && posix.errno() == .EINTR {continue}
			return count == 1 && event <= poll.revents && (poll.revents & {.ERR, .NVAL}) == {} &&
				time.tick_diff(time.tick_now(), deadline) > 0
		}
	}

	race_handshake :: proc(control: ^Race_Control) -> bool {
		if control.arrived {return false}
		control.arrived = true
		ready, release := control.fds[.Ready], control.fds[.Release]
		waiting := posix.pollfd{fd = release, events = {.IN}}
		for {
			if time.tick_diff(time.tick_now(), control.deadline) <= 0 {return false}
			count := posix.poll(&waiting, 1, 0)
			if count < 0 && posix.errno() == .EINTR {continue}
			// Reject a release already sent before readiness.
			if count != 0 {return false}
			break
		}
		ack := u8('R')
		for {
			if !race_poll(ready, {.OUT}, control.deadline) {return false}
			count := posix.write(ready, &ack, 1)
			if count == 1 {break}
			if count >= 0 || (posix.errno() != .EINTR && posix.errno() != .EAGAIN) {return false}
		}
		reply: [2]u8
		for {
			if !race_poll(release, {.IN}, control.deadline) {return false}
			count := posix.read(release, raw_data(reply[:]), len(reply))
			if count < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
			control.released = count == 1 && reply[0] == 'G' &&
				time.tick_diff(time.tick_now(), control.deadline) > 0
			return control.released
		}
	}

	race_checkpoint :: proc(control: ^Race_Control, at: Race_Checkpoint) {
		if at != control.hold || at == .None {return}
		if !race_handshake(control) {fail("fixture race barrier failed")}
	}

	race_phase_cut :: proc(user: rawptr, at: soc.Fault, ordinal: u32) -> bool {
		control := cast(^Race_Control)user
		checkpoint: Race_Checkpoint
		#partial switch at {
		case .Before_Consume: if ordinal == 0 {checkpoint = .Before_Consume}
		case .After_Consume: if ordinal == 0 {checkpoint = .After_Consume}
		case .After_Action_Claim: if ordinal == 0 {checkpoint = .After_Action_Claim}
		case .After_Phase_Claim: if ordinal == 1 {checkpoint = .After_Phase_Claim}
		case .Before_Wire: if ordinal == 1 {checkpoint = .Before_Wire}
		case .After_Receipt: if ordinal == 1 {checkpoint = .After_Receipt}
		case:
		}
		race_checkpoint(control, checkpoint)
		return cut(nil, at, ordinal)
	}

	race_journal_barrier :: proc(user: rawptr, at: journal.Race_Barrier, kind: i64) {
		control := cast(^Race_Control)user
		checkpoint: Race_Checkpoint
		switch at {
		case .Consumed_Missing: checkpoint = .Consumed_Missing
		case .Resolution_Missing: checkpoint = .Resolution_Missing
		case .Exclusive, .Written:
			if kind < 2 || kind > 5 {return}
			start := .Exclusive_Consumed if at == .Exclusive else Race_Checkpoint.Written_Consumed
			checkpoint = Race_Checkpoint(int(start) + int(kind - 2))
		}
		race_checkpoint(control, checkpoint)
	}

	race_close_fds :: proc(control: ^Race_Control) -> bool {
		ok := true
		for &fd in control.fds {
			if fd != 0 {
				if posix.close(fd) != .OK {ok = false}
				fd = 0
			}
		}
		return ok
	}

	race_finish :: proc(control: ^Race_Control) {
		defer active_race_control = nil
		if control.hold != .None {journal.race_set_barrier(nil, nil)}
		if !race_close_fds(control) {fail("close fixture race descriptors")}
		if control.hold != .None && !control.released {fail("fixture race checkpoint not reached")}
		if control.mapping.area != nil && !race_unmap(&control.mapping) {fail("seal fixture race observations")}
	}
}
