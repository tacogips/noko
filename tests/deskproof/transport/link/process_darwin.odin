package link

import "core:c"
import px "core:sys/posix"

@(private)
peek_child :: proc(client: ^Client, end: u64) -> (bool, Error) {
	for {
		if _, err := remaining(end); err != .None {
			return false, err
		}
		info: px.siginfo_t
		if px.waitid(.P_PID, px.id_t(client.pid), &info, {.EXITED, .NOHANG, .NOWAIT}) == 0 {
			if info.si_pid == 0 {
				return false, .None
			}
			if info.si_pid == client.pid {
				return true, .None
			}
		} else if px.errno() == .EINTR {
			continue
		}
		client.wire.evidence.uncertain = true
		return false, .Wait
	}
}

@(private)
group_has_other :: proc(pid: px.pid_t) -> bool {
	members: [16]px.pid_t
	px.errno(.NONE)
	n := list_pids(2, u32(pid), raw_data(members[:]), size_of(members))
	if n < 0 || n >= size_of(members) || n % size_of(px.pid_t) != 0 ||
	   (n == 0 && px.errno() != .NONE) {
		return true
	}
	for member in members[:int(n)/size_of(px.pid_t)] {
		if member != 0 && member != pid {
			return true
		}
	}
	return false
}

@(private)
wait_child :: proc(client: ^Client, end: u64, contain: bool) -> Error {
	ch := &client.wire
	if client.pid <= 1 || ch.evidence.reaped || ch.evidence.uncertain do return .Wait
	for {
		ms, err := remaining(end)
		if err != .None {
			return err
		}
		ready, peek_err := peek_child(client, end)
		if peek_err != .None {
			return peek_err
		}
		if ready {
			if group_has_other(client.pid) {
				if !contain {
					return .Group
				}
				cleanup(ch, .Group)
				ch.evidence.forced = true
				if px.getpgid(client.pid) != client.pid ||
				   (px.killpg(client.pid, .SIGKILL) != {} && px.errno() != .ESRCH) {
					cleanup(ch, .Group)
				}
			}
			status: c.int
			got := px.waitpid(client.pid, &status, {.NOHANG})
			if got < 0 && px.errno() == .EINTR do continue
			if got != client.pid {
				ch.evidence.uncertain = true
				return .Wait
			}
			ch.evidence.status = status
			ch.evidence.reaped = true
			_, err = remaining(end)
			return err
		}
		if px.poll(nil, 0, min(ms, 5)) < 0 && px.errno() != .EINTR {
			return .Wait
		}
	}
}

@(private)
launch :: proc(client: ^Client, in_fd, out_fd: px.FD, end: u64) -> Error {
	p := &client.plan.projection
	a, attr: rawptr
	if actions_init(&a) != 0 do return .Spawn
	err := Error.Spawn
	if attr_init(&attr) == 0 {
		err = launch_actions(client, &a, &attr, in_fd, out_fd, p, end)
		if attr_destroy(&attr) != 0 do cleanup(&client.wire, .Spawn)
	}
	if actions_destroy(&a) != 0 do cleanup(&client.wire, .Spawn)
	return err
}

@(private)
stop_child :: proc(client: ^Client, now: u64) -> Error {
	ch := &client.wire
	// EOF first gives the companion a chance to release gates and reap. No
	// other code may wait on this direct child or change its process group.
	grace := min(ch.end-EXPIRY_TAIL_MS, now+min(EXPIRY_TAIL_MS, max(u64)-now))
	if now < grace {
		err := wait_child(client, grace, true)
		if err != .Timeout {
			return err
		}
	}
	if ch.evidence.reaped || ch.evidence.uncertain do return .Wait
	// The PID cannot be reused while this exclusive waiter still owns it.
	if _, err := peek_child(client, ch.end); err != .None do return err
	ch.evidence.forced = true
	group := px.getpgid(client.pid)
	if group != client.pid || px.killpg(client.pid, .SIGKILL) != {} {
		cleanup(ch, .Group)
		if px.kill(client.pid, .SIGKILL) != {} && px.errno() != .ESRCH do cleanup(ch, .Group)
	}
	err := wait_child(client, min(ch.end, now+min(STEP_MS, max(u64)-now)), true)
	if err == .None && group_has_other(client.pid) {
		cleanup(ch, .Group)
	}
	return err
}
