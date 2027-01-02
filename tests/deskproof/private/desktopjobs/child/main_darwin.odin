#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:sys/posix"
import app "../appmodel"
import desk "../desktopjobs"
import fs "../darwinfs"
import x "../instanceexecution"
import local "../instanceexecution/local"
import host "../instancehost"
import ins "../instances"
import rh "../runhost"
import wh "../workerhost"

// This executable has no provider path. The parent owns all gates and the
// real child handshake, store driver and pinned literal engine own the effects.
Probe :: struct {
	child: ^desk.Child,
	physical: bool,
	callback: [11]u64,
}

publish :: proc(dir: i32, temporary, name: cstring, data: []u8) -> bool {
	fd := posix.openat(posix.FD(dir), temporary, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return false}
	at := 0
	for at < len(data) {
		n := posix.write(fd, raw_data(data[at:]), uint(len(data[at:])))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {break}
		at += int(n)
	}
	closed := posix.close(fd) == .OK
	return closed && at == len(data) && fs.rename_exclusive(dir, temporary, dir, name)
}

record_callback :: proc(p: ^Probe, phase: wh.Desktop_Phase, session, entered: u64, accepted: bool) {
	if !p.physical {return}
	r := &p.child.record
	p.callback = {u64(phase), session, entered, wh.now_ms(), u64(accepted),
		u64(r.child), r.child_birth, r.ticket, r.generation, r.deadline, u64(p.child.phase)}
}

mark :: proc(p: ^Probe, name: string) -> bool {
	path: [4096]u8
	file, err := os.open(fmt.bprintf(path[:], "%s/%s", p.child.home, name),
		os.O_WRONLY | os.O_CREATE | os.O_EXCL, {.Read_User, .Write_User})
	if err != nil {return false}
	return os.close(file) == nil
}

held :: proc(p: ^Probe, name: string) -> bool {
	path: [4096]u8
	return os.exists(fmt.bprintf(path[:], "%s/hold-%s", p.child.home, name))
}

timer_child :: proc(p: ^Probe, ignore_term: bool) -> int {
	action: posix.sigaction_t // A zero handler selects SIG_DFL for the TERM control.
	if ignore_term {action.sa_handler = transmute(proc "c" (posix.Signal))(uintptr(posix.SIG_IGN))}
	if posix.sigaction(.SIGTERM, &action, nil) != .OK {return 20}
	mask: posix.sigset_t
	if posix.sigemptyset(&mask) != 0 || posix.sigaddset(&mask, .SIGTERM) != .OK ||
	   posix.pthread_sigmask(.UNBLOCK, &mask, nil) != .NONE {return 21}
	if !mark(p, "timer-ready") {return 22}
	// The handshake has finished. This child owns no run and never polls the
	// channel again. The parent must stop it by signal even after closing the socket.
	r := &p.child.record
	begin := wh.now_ms()
	for wh.now_ms() - begin < 8000 && wh.desktop_parent() == r.parent && wh.desktop_birth(r.parent) == r.parent_birth {
		wh.desktop_sleep()
	}
	return 23
}

gate :: proc(p: ^Probe, name: string) -> bool {
	if !mark(p, name) {return false}
	path: [4096]u8
	hold := fmt.bprintf(path[:], "%s/hold-%s", p.child.home, name)
	started := wh.now_ms()
	for os.exists(hold) {
		if !desk.child_live(p.child) || wh.now_ms() - started >= 8000 {return false}
		wh.desktop_sleep()
	}
	return true
}

alive :: proc(user: rawptr) -> bool {
	return desk.child_admission_live((^Probe)(user).child)
}

prepare :: proc(user: rawptr, row: x.Record) -> bool {
	p := (^Probe)(user)
	if !gate(p, "before-prepare") {return false}
	entered := wh.now_ms() if p.physical else 0
	accepted := desk.child_prepare(p.child, row.session, row.revision, {row.selected.revision, row.selected.instance})
	record_callback(p, .Prepare, row.session, entered, accepted)
	return accepted && gate(p, "prepared-received") && alive(user)
}

reserved :: proc(user: rawptr, row: x.Record) -> bool {
	p := (^Probe)(user)
	if !gate(p, "reserved") {return false}
	entered := wh.now_ms() if p.physical else 0
	accepted := desk.child_start(p.child, row.session, row.revision, {row.selected.revision, row.selected.instance})
	record_callback(p, .Reserved, row.session, entered, accepted)
	return accepted && gate(p, "start-received") && alive(user)
}

before :: proc(user: rawptr, stage: host.Stage) {
	p := (^Probe)(user)
	#partial switch stage {
	case .Reserve: _ = gate(p, "before-reserve")
	case .Create: _ = gate(p, "before-mkdir")
	case .Start: _ = gate(p, "before-start")
	case .Terminal: _ = gate(p, "before-terminal-read")
	case .Settle: _ = gate(p, "before-settle")
	}
}

execute_literal :: proc(user: rawptr, store_root, run_root: string, row: x.Record, source: []u8) -> (rh.Pinned_End, string) {
	p := (^Probe)(user)
	if !gate(p, "issued") {return .Unstarted, "FixtureGate"}
	b := &p.child.record.binding
	return rh.pinned_execute({root = run_root, run_id = row.session, source = source,
		parent = {b.store.device, b.store.inode}, revision = row.selected.revision, instance = row.selected.instance,
		ctx = p.child, live = desk.child_live}, context.allocator), ""
}

run :: proc(child: ^desk.Child, args: []string) -> int {
	p := Probe{child = child}
	p.physical = held(&p, "physical-report")
	ignore_term := held(&p, "timer-ignore-term")
	default_term := held(&p, "timer-default-term")
	if ignore_term && default_term {return 24}
	if ignore_term || default_term {return timer_child(&p, ignore_term)}
	b := &child.record.binding
	profile := desk.wire_text(b.profile[:])
	identity := desk.wire_text(b.id[:])
	target := ins.Target{args[3], profile, ins.Scope(b.scope)}
	selected := x.Digests{b.plan_revision, b.plan_instance}
	if app.Desktop_Mode(b.mode) == .Instance_Reload {
		if len(args) != 14 || !gate(&p, "before-reload") {return 4}
		key: app.Desktop_Instance
		key.root, key.scope, key.revision = {b.store.device, b.store.inode}, app.Desktop_Scope(b.scope), b.revision
		key.profile, _ = app.desktop_text(profile)
		key.identity, _ = app.desktop_text(identity)
		key.selected, key.selection_revision = b.selected == 1, b.selection
		key.birth, key.digests = {b.birth_revision, b.birth_instance}, {b.plan_revision, b.plan_instance}
		choice := app.Desktop_Choice{
			mode = .Instance_Reload, instance = key, preview = child.record.preview, operation = b.operation,
			grant = child.record.grant, active_count = b.active_count, active_sessions = b.active,
		}
		why := local.reload_desktop({root = target.root, binding = key, home = child.home}, args, args[13], &choice, &p, alive)
		if why != "" || !desk.child_notice(child, .Admitted) {return 5}
		if !gate(&p, "reload-admitted") || !desk.child_notice(child, .Finished) {return 6}
		return 0
	}
	guard := host.Desktop_Run{
		binding = {{b.store.device, b.store.inode}, {b.birth_revision, b.birth_instance},
			b.revision, {b.selected == 1, b.selection, selected}},
		next = b.number, sessions = b.active, count = int(b.active_count),
		concurrent = app.Desktop_Mode(b.mode) == .Instance_Concurrent,
		user = &p, alive = alive, prepare = prepare, reserved = reserved,
	}
	result := host.run_desktop(target, identity, &guard, &p, nil, execute_literal, {ctx = &p, before = before})
	path, data: [4096]u8
	report := fmt.bprintf(data[:], "%v/%v/%d/%s", result.owned, result.record.phase, result.record.session, result.failure)
	if p.physical {
		dir := wh.open_root(child.home)
		if dir < 0 {return 7}
		completion := (cast(^[size_of(p.callback)]u8)&p.callback)[:]
		written := publish(dir, ".result", "result", transmute([]u8)report) &&
			publish(dir, ".completion", "completion", completion)
		closed := posix.close(posix.FD(dir)) == .OK
		if !written || !closed {return 7}
	} else if os.write_entire_file(fmt.bprintf(path[:], "%s/result", child.home), report, {.Read_User, .Write_User}) != nil {return 7}
	if !result.owned && child.phase == .Intent {_ = desk.child_notice(child, .Refused)}
	if result.failure != "" {return 1}
	return 0 if desk.child_notice(child, .Finished) && result.record.phase == .Completed else 8
}

main :: proc() {
	// Keep the production companion seal in this test executable.
	// The workerhost performs the actual image pinning and seal check.
	if len(os.args) < 14 || os.args[1] != wh.DESKTOP_VERB {
		fmt.eprintln("noko-desktop-job/v1/darwin/prepare-reserved")
		os.exit(2)
	}
	child: desk.Child
	if !desk.child_open(os.args[2:], &child) {os.exit(3)}
	code := run(&child, os.args[2:])
	if !desk.child_close(&child) {os.exit(9)}
	os.exit(code)
}
