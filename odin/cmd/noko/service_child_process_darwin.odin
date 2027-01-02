#+build darwin
package main

import "core:c"
import commandrun "../../commandrun"
import pdfcli "../../pdfcli"
import "base:runtime"
import "core:sync"
import "core:sys/posix"
import "core:time"

foreign import service_child_proc_libc "system:System"

@(default_calling_convention = "c")
foreign service_child_proc_libc {
	@(private = "file", link_name = "posix_spawn")
	sc_spawn :: proc(pid: ^posix.pid_t, path: cstring, actions, attr: ^rawptr, argv, env: [^]cstring) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_init")
	sc_actions_init :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_destroy")
	sc_actions_destroy :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_adddup2")
	sc_actions_dup :: proc(actions: ^rawptr, src, dst: c.int) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_addopen")
	sc_actions_open :: proc(actions: ^rawptr, fd: c.int, path: cstring, flags: c.int, mode: u16) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_addfchdir_np")
	sc_actions_cwd :: proc(actions: ^rawptr, fd: c.int) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_init")
	sc_attr_init :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_destroy")
	sc_attr_destroy :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_setflags")
	sc_attr_flags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_setpgroup")
	sc_attr_pgroup :: proc(attr: ^rawptr, group: posix.pid_t) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_setsigmask")
	sc_attr_mask :: proc(attr: ^rawptr, set: ^u32) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_setsigdefault")
	sc_attr_default :: proc(attr: ^rawptr, set: ^u32) -> c.int ---
}

SERVICE_CHILD_SUPERVISOR :: "__service-child-owner"
SC_RUN_TIME :: 120 * time.Second
SC_OUTPUT_CAP :: 64 * 1024

@(private)
Service_Child_Hooks :: struct {
	data: rawptr,
	after_copy: proc(data: rawptr, dir: i32),
	spawned: proc(data: rawptr, pid: posix.pid_t),
	first_output: proc(data: rawptr),
	fail_spawn: bool,
	bad_profile: bool,
	remove: File_Write,
}

@(private = "file")
sc_cancelled: u32

@(private = "file")
service_child_signal :: proc "c" (_: posix.Signal) {
	context = runtime.default_context()
	sync.atomic_store_explicit(&sc_cancelled, 1, .Relaxed)
}

@(private)
service_child_stop :: proc(owner: posix.FD, start: time.Tick) -> string {
	if owner >= 0 {
		pfd := posix.pollfd{fd = owner, events = {.IN}}
		n := posix.poll(&pfd, 1, 0)
		if n > 0 || (n < 0 && posix.errno() != .EINTR) {return "cancelled"}
	}
	if time.tick_since(start) >= SC_RUN_TIME {return "timeout"}
	return ""
}

@(private)
service_child_close :: proc(fd: ^posix.FD) -> bool {
	if fd^ < 0 {return true}
	value := fd^
	fd^ = -1
	return posix.close(value) == .OK
}

@(private)
service_child_pair_close :: proc(pair: ^[2]posix.FD) -> bool {
	reader := service_child_close(&pair[0])
	writer := service_child_close(&pair[1])
	return reader && writer
}

// All pipe descriptors are above stderr. The consumer never blocks reading.
@(private)
service_child_pipe :: proc(pair: ^[2]posix.FD) -> bool {
	if posix.pipe(pair) != .OK {
		pair^ = {-1, -1}
		return false
	}
	for &fd in pair^ {
		if fd < 3 {
			lifted := posix.FD(posix.fcntl(fd, .DUPFD_CLOEXEC, c.int(3)))
			if lifted < 0 {return false}
			closed := service_child_close(&fd)
			fd = lifted
			if !closed {return false}
		}
		if posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) == -1 {return false}
	}
	return posix.fcntl(pair[0], .SETFL, transmute(c.int)posix.O_Flags{.NONBLOCK}) != -1
}

@(private = "file")
service_child_spawn :: proc(argv, env: [^]cstring, owner, dir, output, errors: posix.FD,
                            stop_fd: posix.FD, start: time.Tick) -> (posix.pid_t, string) {
	actions, attr: rawptr
	if sc_actions_init(&actions) != 0 {return 0, "launch"}
	defer sc_actions_destroy(&actions)
	if sc_attr_init(&attr) != 0 {return 0, "launch"}
	defer sc_attr_destroy(&attr)
	// For the supervisor fd 0 is the owner's pipe. For the wrapper it is EOF.
	if owner >= 0 {
		if sc_actions_dup(&actions, c.int(owner), 0) != 0 {return 0, "launch"}
	} else if sc_actions_open(&actions, 0, "/dev/null", 0, 0) != 0 {
		return 0, "launch"
	}
	if sc_actions_dup(&actions, c.int(output), 1) != 0 || sc_actions_dup(&actions, c.int(errors), 2) != 0 ||
	   (dir >= 0 && sc_actions_cwd(&actions, c.int(dir)) != 0) {return 0, "launch"}
	empty: u32
	reset := ~(u32(1) << 8 | u32(1) << 16) // SIGKILL and SIGSTOP
	set_group, set_default, set_mask, cloexec_default :: 0x0002, 0x0004, 0x0008, 0x4000
	if sc_attr_pgroup(&attr, 0) != 0 || sc_attr_mask(&attr, &empty) != 0 ||
	   sc_attr_default(&attr, &reset) != 0 ||
	   sc_attr_flags(&attr, set_group | set_default | set_mask | cloexec_default) != 0 {return 0, "launch"}
	if code := service_child_stop(stop_fd, start); code != "" {return 0, code}
	pid: posix.pid_t
	if sc_spawn(&pid, argv[0], &actions, &attr, argv, env) != 0 {return 0, "launch"}
	return pid, ""
}

// The private supervisor receives the same closed selection grammar as the
// public invocation. No executable, Seatbelt source or raw descriptor
// selector can be sent through it. It owns everything from admission to reap.
@(private)
service_child_delegate :: proc(opts: Service_Child_Options, home: string, start: time.Tick) -> int {
	self: [1100]byte
	path := commandrun.self_path(&self)
	if path == "" {return service_refuse("launch")}
	root: [1025]byte
	copy(root[:], opts.root)
	env_text: [1030]byte
	if _, ok := service_child_join(env_text[:], "HOME=", home); !ok {return service_refuse("denied")}
	hex: [64]byte
	selection: [65]byte
	copy(selection[:], service_child_hex(opts.selection, &hex))
	argv := [?]cstring{cstring(&self[0]), SERVICE_CHILD_SUPERVISOR, "invoke", "--root", cstring(&root[0]),
		"--profile", "reader", "--id", SERVICE_CHILD_ID, "--selection", cstring(&selection[0]), "--authorize-read", nil}
	env := [?]cstring{cstring(&env_text[0]), nil}
	owner, reply := [2]posix.FD{-1, -1}, [2]posix.FD{-1, -1}
	defer service_child_pair_close(&owner)
	defer service_child_pair_close(&reply)
	if !service_child_pipe(&owner) || !service_child_pipe(&reply) {return service_refuse("io")}

	sync.atomic_store_explicit(&sc_cancelled, 0, .Relaxed)
	signals := [?]posix.Signal{.SIGHUP, .SIGINT, .SIGTERM}
	old: [len(signals)]proc "c" (posix.Signal)
	installed := 0
	defer for sig, i in signals[:installed] {_ = posix.signal(sig, old[i])}
	for sig, i in signals {
		old[i] = posix.signal(sig, service_child_signal)
		if transmute(uintptr)old[i] == max(uintptr) {return service_refuse("signal")}
		installed += 1
	}
	if sync.atomic_load_explicit(&sc_cancelled, .Relaxed) != 0 {return service_refuse("cancelled")}

	pid, code := service_child_spawn(&argv[0], &env[0], owner[0], -1, reply[1], 2, -1, start)
	if code != "" {return service_refuse(code)}
	owner_read_closed := service_child_close(&owner[0])
	reply_write_closed := service_child_close(&reply[1])
	line: [SC_RECEIPT_MAX]byte
	at := 0
	stopped := !owner_read_closed || !reply_write_closed
	for {
		if sync.atomic_load_explicit(&sc_cancelled, .Relaxed) != 0 || time.tick_since(start) >= SC_RUN_TIME || stopped {
			stopped = true
			_ = service_child_close(&owner[1])
			_ = service_child_close(&reply[0])
		}
		if reply[0] >= 0 {
			pfd := posix.pollfd{fd = reply[0], events = {.IN}}
			ready := posix.poll(&pfd, 1, 20)
			if ready < 0 && posix.errno() != .EINTR {stopped = true}
			if ready <= 0 {continue}
			chunk: [4096]byte
			n := int(posix.read(reply[0], &chunk[0], len(chunk)))
			if n < 0 {
				err := posix.errno()
				stopped = err != .EINTR && err != .EAGAIN
			} else if n == 0 {
				stopped = !service_child_close(&reply[0])
			} else if n > len(line) - at {
				stopped = true
			} else {
				at += copy(line[at:], chunk[:n])
			}
			continue
		}
		status: c.int
		got := posix.waitpid(pid, &status, {.NOHANG})
		if got == pid {
			if !service_child_close(&owner[1]) || stopped || !posix.WIFEXITED(status) {
				return service_refuse("unknown")
			}
			code := int(posix.WEXITSTATUS(status))
			if code != 0 {return code}
			if at == 0 || sync.atomic_load_explicit(&sc_cancelled, .Relaxed) != 0 ||
			   !pdfcli.write_all(.Out, string(line[:at])) {
				return service_refuse("unknown")
			}
			return 0
		}
		if got < 0 && posix.errno() != .EINTR {return service_refuse("unknown")}
		_ = posix.poll(nil, 0, 20)
	}
}

@(private)
Service_Child_Capture :: struct {
	stdout, stderr: [2]posix.FD,
}

@(private)
service_child_capture_open :: proc(capture: ^Service_Child_Capture) -> bool {
	capture^ = {stdout = {-1, -1}, stderr = {-1, -1}}
	return service_child_pipe(&capture.stdout) && service_child_pipe(&capture.stderr)
}

@(private)
service_child_capture_close :: proc(capture: ^Service_Child_Capture) -> bool {
	out := service_child_pair_close(&capture.stdout)
	err := service_child_pair_close(&capture.stderr)
	return out && err
}

@(private)
service_child_spawn_wrapper :: proc(
	profile, path: cstring, dir, owner: posix.FD, start: time.Tick,
	capture: ^Service_Child_Capture, hooks: Service_Child_Hooks,
) -> (posix.pid_t, string) {
	argv := [?]cstring{"/usr/bin/sandbox-exec", "-p", profile, path, "--fixed", nil}
	env := [?]cstring{nil}
	if hooks.fail_spawn {return 0, "launch"}
	pid, code := service_child_spawn(&argv[0], &env[0], -1, dir, capture.stdout[1], capture.stderr[1], owner, start)
	if pid > 0 && hooks.spawned != nil {hooks.spawned(hooks.data, pid)}
	return pid, code
}

@(private = "file")
service_child_kill_reap :: proc(pid: posix.pid_t) {
	// Only used before a successful wait. The PID still belongs to this run.
	_ = posix.kill(-pid, .SIGKILL)
	status: c.int
	for {
		got := posix.waitpid(pid, &status, {})
		if got >= 0 || posix.errno() != .EINTR {return}
	}
}

@(private)
service_child_supervise :: proc(
	pid: posix.pid_t, owner: posix.FD, start: time.Tick, capture: ^Service_Child_Capture,
	out: []byte, hooks: Service_Child_Hooks, admission_clean: bool,
) -> (count: int, code: string) {
	out_closed := service_child_close(&capture.stdout[1])
	err_closed := service_child_close(&capture.stderr[1])
	reaped := false
	defer if !reaped {service_child_kill_reap(pid)}
	if !out_closed || !err_closed || !admission_clean {return 0, "unknown"}

	total := 0
	chunk: [4096]byte
	for {
		if service_child_stop(owner, start) != "" {return 0, "unknown"}
		if capture.stdout[0] < 0 && capture.stderr[0] < 0 {
			status: c.int
			got := posix.waitpid(pid, &status, {.NOHANG})
			if got == pid {
				reaped = true
				if posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0 {return count, ""}
				return 0, "unknown"
			}
			if got < 0 && posix.errno() != .EINTR {
				reaped = posix.errno() == .ECHILD // never signal a recycled PID
				return 0, "unknown"
			}
		}
		fds := [?]posix.pollfd{
			{fd = owner, events = {.IN}},
			{fd = capture.stdout[0], events = {.IN}},
			{fd = capture.stderr[0], events = {.IN}},
		}
		ready := posix.poll(&fds[0], len(fds), 20)
		if ready < 0 {
			if posix.errno() == .EINTR {continue}
			return 0, "unknown"
		}
		if fds[0].revents != {} {return 0, "unknown"}
		for fd, i in ([?]^posix.FD{&capture.stdout[0], &capture.stderr[0]}) {
			if fds[i+1].revents == {} {continue}
			n := int(posix.read(fd^, &chunk[0], len(chunk)))
			if n < 0 {
				e := posix.errno()
				if e == .EINTR || e == .EAGAIN {continue}
				return 0, "unknown"
			}
			if n == 0 {
				if !service_child_close(fd) {return 0, "unknown"}
				continue
			}
			if i == 0 && count == 0 && hooks.first_output != nil {hooks.first_output(hooks.data)}
			if n > SC_OUTPUT_CAP - total {return 0, "unknown"}
			total += n
			if i == 0 {
				copy(out[count:], chunk[:n])
				count += n
			}
		}
	}
}
