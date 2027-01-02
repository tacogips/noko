#+build darwin
package main

import "core:c"
import "core:fmt"
import "core:sys/posix"
import "core:time"
import q "../../agentquota"
import approot "../../approot"
import lc "../../localconfig"
import mesh "../../meshcli"
import rules "../../meshrules"
import ms "../../meshstore"
import quota "../../quotacli"
import tui "../../tui"
import tc "../../tuicontrol"

@(private)
inspect_mesh_error :: proc(err: ms.Error) -> tui.Inspect_Status {
	#partial switch err {
	case .None: return .Ready
	case .Busy: return .Busy
	case .Invalid, .Unsafe, .Corrupt, .Unsupported, .Unsupported_Record: return .Refused
	}
	return .Failed
}

@(private)
inspect_mesh_root :: proc(ctx: ^Inspect_Context, buffer: []u8) -> (string, string, tui.Inspect_Status) {
	if env := posix.getenv(mesh.ROOT_ENV); env != nil {
		return string(env), "Explicit mesh store", .Ready
	}
	#partial switch approot.admit(ctx.home, .App, false) {
	case .Absent: return "", "", .Unconfigured
	case .Unsafe: return "", "", .Refused
	case .Ready:
		root, ok := approot.locate(ctx.home, .App, buffer)
		if ok {return root, "HOME mesh store", .Ready}
	}
	return "", "", .Failed
}

@(private)
inspect_mesh :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	if stamp.subject.kind == .Quota {return inspect_quota(ctx, stop, page)}
	if stamp.subject.kind == .Drones || stamp.subject.kind == .Drone {
		return inspect_drones(ctx, stamp, stop, page)
	}
	buffer: [approot.MAX_PATH]u8
	root, scope, status := inspect_mesh_root(ctx, buffer[:])
	if stamp.subject.kind == .None {
		tui.inspect_add(page, "Local drone sessions", tc.inspect_key(.Drones))
		if ctx.cfg.quota.kind == .Run {tui.inspect_add(page, "Quota sample", tc.inspect_key(.Quota))}
	}
	if status != .Ready {
		if stamp.subject.kind != .None {return status}
		inspect_line(page, "Mesh %v", status)
		return .Ready
	}
	pin, why := lc.pin_dir(root)
	if why != .None {
		if stamp.subject.kind != .None {return .Refused}
		tui.inspect_add(page, "Mesh read refused")
		return .Ready
	}
	now := time.to_unix_nanoseconds(time.now()) / 1_000_000
	if stamp.subject.kind == .Mesh_Node {
		if stamp.subject.identity[0] != pin.device || stamp.subject.identity[1] != pin.inode {return .Removed}
		key := stamp.subject
		id := tc.inspect_id(&key)
		list, err := ms.read_telemetry(root, true, id)
		defer ms.telemetry_destroy(&list)
		if err != .None {return inspect_mesh_error(err)}
		if inspect_mesh_recheck(pin, stop) != .Ready {return .Refused}
		tui.inspect_add(page, scope)
		if len(list.rows) == 0 {
			// Check the node still exists before distinguishing absent samples.
			peers, peers_error := ms.read_peers(root)
			defer ms.peers_destroy(&peers)
			if peers_error != .None {return inspect_mesh_error(peers_error)}
			if inspect_mesh_recheck(pin, stop) != .Ready {return .Refused}
			for peer in peers.rows {
				if peer.env_id != id {continue}
				inspect_line(page, "%s  %s  telemetry absent", id, rules.role_name(peer.role))
				return .Ready
			}
			return .Removed
		}
		entry := list.rows[0]
		s := entry.snapshot
		age := rules.age_ms(now, entry.received_at_ms)
		inspect_line(page, "%s  %s  %s", entry.node, rules.role_name(s.role), rules.health_name(rules.health_of_age(age)))
		inspect_line(page, "Sample received %d ms  age %d ms", entry.received_at_ms, age)
		inspect_line(page, "CPU %s  memory free %d MiB  disk free %d MiB", s.cpu_utilization, s.memory_free_mib, s.disk_free_mib)
		inspect_line(page, "Drone slots %d/%d", s.active_drones, s.max_drones)
		return .Ready
	}
	config, configured, config_error := ms.read_config(root)
	defer ms.config_destroy(&config)
	if config_error == .None && configured && !tui.inspect_stopped(stop) {
		inspect_line(page, "Local mesh %s  %s", config.env_id, rules.role_name(config.role))
	}
	if tui.inspect_stopped(stop) {return .Refused}
	list, err := ms.read_peers(root)
	defer ms.peers_destroy(&list)
	if err != .None {
		inspect_line(page, "Mesh %v", inspect_mesh_error(err))
		return .Ready
	}
	if inspect_mesh_recheck(pin, stop) != .Ready {return .Refused}
	tui.inspect_add(page, scope)
	if len(list.rows) == 0 {tui.inspect_add(page, "No mesh peers")}
	for peer in list.rows {
		if page.count >= 100 {return .Truncated}
		key := tc.inspect_key(.Mesh_Node, peer.env_id)
		key.identity[0], key.identity[1] = pin.device, pin.inode
		health := "telemetry absent"
		if peer.has_telemetry {health = rules.health_name(rules.health_of_age(rules.age_ms(now, peer.received_at_ms)))}
		inspect_item(page, key, "%s  %s  %s", peer.env_id, rules.role_name(peer.role), health)
	}
	return .Ready
}

@(private)
inspect_mesh_recheck :: proc(pin: lc.Dir_Pin, stop: tui.Inspect_Stop) -> tui.Inspect_Status {
	if tui.inspect_stopped(stop) {return .Refused}
	pins := [1]lc.Dir_Pin{pin}
	return .Ready if lc.pins_unchanged(pins[:]) else .Removed
}

@(private)
Inspect_Pipe :: struct {
	start: time.Tick,
	stop: tui.Inspect_Stop,
}

@(private)
inspect_quota_clock :: proc(user: rawptr) -> (u64, u64, bool) {
	pipe := (^Inspect_Pipe)(user)
	nanos := time.to_unix_nanoseconds(time.now())
	elapsed := time.tick_since(pipe.start) / time.Millisecond
	if nanos <= 0 || elapsed < 0 {return 0, 0, false}
	return u64(elapsed) + 1, u64(nanos / 1_000_000), true
}

@(private)
inspect_quota_read :: proc(user: rawptr, buf: []u8, wait_ms: u64) -> (int, quota.Io_Status) {
	pipe := (^Inspect_Pipe)(user)
	if tui.inspect_stopped(pipe.stop) {return 0, .Failed}
	poll := posix.pollfd{fd = 3, events = {.IN}}
	s := posix.poll(&poll, 1, c.int(min(wait_ms, 50)))
	if s < 0 {return 0, .Ok if posix.errno() == .EINTR else .Failed}
	if s == 0 {return 0, .Ok}
	if poll.revents & {.ERR, .NVAL} != {} {return 0, .Failed}
	n := posix.read(3, raw_data(buf), c.size_t(len(buf)))
	if n < 0 {return 0, .Ok if posix.errno() == .EINTR || posix.errno() == .EAGAIN else .Failed}
	if n == 0 {return 0, .Eof}
	return int(n), .Ok
}

@(private)
inspect_quota_value :: proc(buf: []u8, value: q.Optional_U64) -> string {
	return fmt.bprintf(buf, "%d", value.value) if value.present else "unknown"
}

@(private)
inspect_quota :: proc(ctx: ^Inspect_Context, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	if ctx.cfg.quota.kind != .Run {return .Unconfigured}
	if ctx.quota_owned {
		// lifetime: the quota reader consumes pipe and its stop stamp in this call.
		pipe := Inspect_Pipe{time.tick_now(), stop}
		snapshot, problem := quota.sample(ctx.cfg.quota, {ctx = &pipe, clock = {&pipe, inspect_quota_clock}, read = inspect_quota_read})
		ctx.quota_owned = false
		if posix.close(3) != .OK {problem = "cleanup_failed"}
		if tui.inspect_stopped(stop) {problem = "cancelled"}
		ctx.quota_problem = problem
		if problem == "" {ctx.quota_sample = snapshot}
	}
	if ctx.quota_problem != "" {
		inspect_line(page, "Quota sample unavailable (%s)", ctx.quota_problem)
		return .Ready
	}
	s := ctx.quota_sample
	utc := time.to_unix_nanoseconds(time.now()) / 1_000_000
	if utc <= 0 || u64(utc) < s.observed_ms {return .Failed}
	age := u64(utc) - s.observed_ms
	inspect_line(page, "Quota sample  %v / %v  %s", quota.route_name(s.key.route), quota.source_name(s.key.source),
		"stale" if age > quota.MAX_AGE_MS || s.freshness == .Stale else "fresh")
	inspect_line(page, "Observed %d ms  received %d ms  age %d ms", s.observed_ms, s.received_ms, age)
	for w in s.windows[:s.window_count] {
		a, b, r, d: [32]u8
		inspect_line(page, "%s  duration %s s  used %s  remaining %s millionths of a percentage point",
			quota.window_name(w.name), inspect_quota_value(d[:], w.duration_seconds),
			inspect_quota_value(a[:], w.used_percent), inspect_quota_value(b[:], w.remaining_percent))
		inspect_line(page, "Reset %s Unix ms (%v)  limit hit %v", inspect_quota_value(r[:], w.reset_ms),
			quota.reset_state(w.reset_ms.present, w.reset_ms.value, u64(utc)), w.hit)
	}
	if s.credits.present {
		a, b, d, r: [32]u8
		c := s.credits
		inspect_line(page, "Credits  used %s  limit %s  balance %s millionths of %v",
			inspect_quota_value(a[:], c.used), inspect_quota_value(b[:], c.limit),
			inspect_quota_value(d[:], c.balance), c.unit)
		inspect_line(page, "Credit reset %s Unix ms", inspect_quota_value(r[:], c.reset_ms))
	}
	return .Ready
}
