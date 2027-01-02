package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import px "core:sys/posix"
import link "../../link"

BOUND :: #config(DESKPROOF_BOUND, false)

Control_Trace :: struct {
	scenario: string,
	states: []string,
}

main :: proc() {
	os.exit(run())
}

run :: proc() -> int {
	if !BOUND || len(os.args) != 3 do return reject("argv", .Identity)
	lane: link.Lane
	switch os.args[1] {
	case "owner": lane = .Owner
	case "handoff": lane = .Handoff
	case "approval": lane = .Approval
	case "custody": lane = .Custody
	case: return reject("lane", .Identity)
	}
	record := link.RECORD_FD
	defer px.close(record)
	projection := link.PROJECTION_FD
	// The fixture's launch supervisor passes projection only for private trials.
	// A public slot is not owned and must not be closed.
	projection_owned := px.fcntl(projection, .GETFD) >= 0
	defer if projection_owned do px.close(projection)

	selected, err := link.launch_identity()
	if err != .None do return reject("identity", err)
	trace_path := os.args[2]
	trace_buf: [4096]u8
	bytes, read_err := read_control_trace(trace_path, trace_buf[:])
	if read_err != .None do return reject("read trace", read_err)
	trace: Control_Trace
	defer {
		for state in trace.states do delete(state)
		delete(trace.states)
		delete(trace.scenario)
	}
	if json.unmarshal(bytes, &trace, .JSON) != nil || len(trace.states) != 3 ||
	   trace.states[0] != "init" || trace.states[1] != "dispatch" || trace.states[2] != "dispatch" ||
	   selected.start != .Init {
		return reject("trace init", .Identity)
	}
	plan, bind_err := link.bind(trace_path, bytes, lane, .Current, selected.start, u32(len(trace.states)))
	if bind_err != .None do return reject("bind", bind_err)
	id, private_route, root, _, info_err := link.launch_info(&plan)
	if info_err != .None || selected != id do return reject("bound identity", .Identity)
	hash := link.digest_text(id.launch)
	fmt.println("CHECKOUT launch", string(hash[:]))
	if !private_route {
		if projection_owned do return reject("public projection", .Identity)
		fmt.println("CHECKOUT public")
		return 0
	}
	output := trace_path[:strings.last_index_byte(trace_path, '/')]
	return private_control(&plan, id, &root, output, trace.scenario, &projection_owned)
}

read_control_trace :: proc(path: string, buf: []u8) -> ([]u8, link.Error) {
	name: link.Path
	if len(path) == 0 || len(path) >= len(name) do return nil, .Path
	copy(name[:], transmute([]u8)path)
	fd := px.open(cstring(raw_data(name[:])), {.CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 do return nil, .Read
	st: px.stat_t
	if px.fstat(fd, &st) != {} || !px.S_ISREG(st.st_mode) || st.st_size <= 0 ||
	   st.st_size >= px.off_t(len(buf)) {
		close_one(&fd)
		return nil, .Size
	}
	size := int(st.st_size)
	at := 0
	for {
		n := px.read(fd, raw_data(buf[at:]), uint(size+1-at))
		if n < 0 && px.errno() == .EINTR do continue
		if n <= 0 || at+int(n) > size {
			close_err := close_one(&fd)
			if close_err != .None do return nil, close_err
			if n == 0 && at == size do return buf[:size], .None
			return nil, .Read
		}
		at += int(n)
	}
}

reject :: proc(cut: string, err: link.Error) -> int {
	fmt.eprintln("CHECKOUT reject", cut, err)
	return 1
}

Approval :: struct {
	dirs: [3]px.FD,
	sockets: [2]px.FD,
	used: bool,
}

approve :: proc(data: rawptr, events: px.Poll_Event, end: u64) -> link.Error {
	p := cast(^Approval)data
	if p == nil || p.used || .IN not_in events do return .Parent
	ch: [1]u8
	if px.read(p.sockets[0], raw_data(ch[:]), 1) != 1 || ch[0] != 0x52 do return .Parent
	ch[0] = 0x53
	if px.write(p.sockets[0], raw_data(ch[:]), 1) != 1 do return .Parent
	now, err := link.now_ms()
	if err != .None || now >= end do return .Timeout
	p.used = true
	fmt.println("CHECKOUT approval service")
	return .None
}

approval_resources :: proc(approval: ^Approval, parent: ^link.Parent_Fds, root: ^link.Path) -> link.Error {
	approval.dirs[2] = px.open(cstring(raw_data(root[:])), {.CLOEXEC, .NOFOLLOW, .DIRECTORY})
	if approval.dirs[2] < 0 do return .Parent
	for leaf, i in ([?]cstring{"home", "config"}) {
		approval.dirs[i] = px.openat(approval.dirs[2], leaf, {.CLOEXEC, .NOFOLLOW, .DIRECTORY})
		if approval.dirs[i] < 0 do return .Parent
	}
	if px.socketpair(.UNIX, .STREAM, {}, &approval.sockets) != {} do return .Parent
	for fd in approval.sockets {
		if px.fcntl(fd, .SETFD, i32(1)) < 0 do return .Parent
	}
	parent.approval = {approval.dirs[0], approval.dirs[1], approval.sockets[1], approval.dirs[2], 0, 0}
	parent.peer = approval.sockets[0]
	parent.service = approve
	parent.service_data = approval
	return .None
}

close_one :: proc(fd: ^px.FD) -> link.Error {
	if fd^ < 0 do return .None
	result := px.close(fd^)
	fd^ = -1
	return .None if result == {} else .Close
}

private_control :: proc(plan: ^link.Plan, id: link.Identity, root: ^link.Path, output, scenario: string,
                        projection_owned: ^bool) -> int {
	now, clock_err := link.now_ms()
	if clock_err != .None do return reject("clock", clock_err)
	logs: link.Diagnostic_Logs
	parent, err := link.create_diagnostics(&logs, output, now+link.STEP_MS)
	cut := link.First_Cut{field = "diagnostics"}
	client: link.Client
	approval := Approval{dirs = {-1, -1, -1}, sockets = {-1, -1}}
	cleanup: [6]link.Error
	count := 0
	if err == .None && id.lane == .Approval {
		cut.field = "approval resources"
		err = approval_resources(&approval, &parent, root)
	}
	if err == .None {
		cut.field = "open"
		err = link.open(&client, plan, parent)
		if client.projection_consumed do projection_owned^ = false
		if result := close_one(&approval.sockets[1]); result != .None {
			cleanup[count] = result
			count += 1
		}
	}
	close_end: u64
	if err == .None {
		hash := link.digest_text(link.client_projection_digest(&client))
		fmt.println("CHECKOUT projection", string(hash[:]))
		err, close_end = exchange_rows(&client, id, scenario, &cut)
	}
	link.abort(&client)
	for &fd in approval.dirs {
		if result := close_one(&fd); result != .None {
			cleanup[count] = result
			count += 1
		}
	}
	for &fd in approval.sockets {
		if result := close_one(&fd); result != .None {
			cleanup[count] = result
			count += 1
		}
	}
	if close_end == 0 || err != .None {
		aborted, _ := link.now_ms()
		close_end = aborted + link.STEP_MS
	}
	report_err := link.finish_diagnostics(&logs, &client, id, output, close_end, err,
	                                      &cut if err != .None else nil, cleanup[:count])
	if err != .None do return reject(cut.field, err)
	if report_err != .None do return reject("report", report_err)
	if scenario == "missing-log" || scenario == "alias-log" || scenario == "replaced-log" ||
	   scenario == "incomplete-report" || scenario == "malformed-report" || scenario == "alias-report" {
		if !damage_evidence(output, scenario) do return reject("control mutation", .Write)
	}
	fmt.println("CHECKOUT completed")
	return 0
}

exchange_rows :: proc(client: ^link.Client, id: link.Identity, scenario: string,
                      cut: ^link.First_Cut) -> (link.Error, u64) {
	for row in 0..<id.rows {
		op: u16 = 1
		if row == 1 {
			switch scenario {
			case "bad-reply": op = 2
			case "comparison": op = 3
			case "late-eof": op = 4
			case "nonzero": op = 5
			case "extra-state": op = 6
			case "timeout": op = 7
			}
		}
		if row == 0 do op = 0
		request := [3]u8{1 if row == 0 else 2, u8(op >> 8), u8(op)}
		cut^ = {row = row, occurrence = 1, field = "reply"}
		fmt.println("CHECKOUT send", row)
		now, clock_err := link.now_ms()
		if clock_err != .None do return clock_err, 0
		reply: []u8
		err: link.Error
		if row == 1 && scenario == "unreviewed-wait" {
			reply, err = link.exchange_expiry(client, row, request[:], now+link.STEP_MS,
			                                  {before = now, after = now, lifetime = 7000,
			                                   original = now+7000, generation = 28})
		} else {
			reply, err = link.exchange(client, row, request[:], now+link.STEP_MS)
		}
		if err != .None {
			if err == .Remote && len(reply) == 50 {
				remote := link.Cursor{data = reply, offset = 38}
				cut.remoteError = link.get_i64(&remote)
			}
			return err, 0
		}
		cut.field = "observation"
		want := [3]u8{10, 13, 16}
		if row >= len(want) || len(reply) != 37 || reply[36] != want[row] do return .Identity, 0
		fmt.println("CHECKOUT compare", row)
		cut.field = "checkpoint"
		if err = link.checkpoint(client); err != .None do return err, 0
		fmt.println("CHECKOUT checkpoint", row)
	}
	cut^ = {row = id.rows, occurrence = 1, field = "close"}
	now, clock_err := link.now_ms()
	if clock_err != .None do return clock_err, 0
	err := link.finish(client)
	if err == .None do fmt.println("CHECKOUT closed")
	return err, now+link.STEP_MS
}

damage_evidence :: proc(output, scenario: string) -> bool {
	stdout := fmt.aprintf("%s/companion.log", output)
	stderr := fmt.aprintf("%s/companion.stderr.log", output)
	report := fmt.aprintf("%s/companion.json", output)
	defer delete(stdout)
	defer delete(stderr)
	defer delete(report)
	switch scenario {
	case "missing-log": return os.remove(stderr) == nil
	case "replaced-log": return os.remove(stderr) == nil && os.write_entire_file(stderr, "substituted", {.Read_User, .Write_User}) == nil
	case "alias-log": return os.remove(stderr) == nil && os.link(stdout, stderr) == nil
	case "incomplete-report": return os.remove(report) == nil && os.write_entire_file(report, "{}", {.Read_User, .Write_User}) == nil
	case "malformed-report":
		return os.remove(report) == nil && os.write_entire_file(report, "{\"launchSha\":", {.Read_User, .Write_User}) == nil
	case "alias-report":
		original := fmt.aprintf("%s/companion.original.json", output)
		defer delete(original)
		return os.rename(report, original) == nil && os.link(original, report) == nil
	}
	return false
}
