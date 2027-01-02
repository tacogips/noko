package main

import "core:fmt"
import "core:os"
import "core:time"
import px "core:sys/posix"
import link "../../link"

LANE :: #config(DESKPROOF_CONTROL_LANE, 1)
WORKER :: #config(DESKPROOF_CONTROL_WORKER, false)

main :: proc() {
	if WORKER {
		fmt.println("CONTROL worker")
		return
	}
	os.exit(serve(link.Lane(LANE)))
}

serve :: proc(lane: link.Lane) -> int {
	server: link.Server
	defer link.abort_server(&server)
	if err := link.accept(&server, lane); err != .None {
		fmt.eprintln("PEER reject", err)
		return 1
	}
	id := link.server_identity(&server)
	launch := link.digest_text(id.launch)
	projection := link.digest_text(link.server_projection_digest(&server))
	fmt.println("PEER launch", string(launch[:]))
	fmt.eprintln("PEER projection", string(projection[:]))
	if !observe_case() do return 1
	mode: u16
	observed: u8
	held_writer := px.FD(-1)
	defer if held_writer >= 0 do px.close(held_writer)
	for {
		req, err := link.next(&server)
		if err != .None {
			fmt.eprintln("PEER stop", err)
			return 2
		}
		if req.closing {
			fmt.println("PEER request EOF", req.index)
			if mode == 4 {
				held_writer = px.dup(11)
				if held_writer < 0 do return 3
			}
			if link.closed(&server, 0, 0) != .None do return 3
			fmt.eprintln("PEER closed", req.index)
			if mode == 4 do time.sleep(9*time.Second)
			if mode == 5 do return 7
			if mode == 6 {
				fmt.eprintln("Test #1 main.unreviewed changed state to Successful.")
			}
			return 0
		}
		fmt.println("PEER request", req.index)
		cur := link.Cursor{data = req.frame.body}
		action := link.get_be(&cur, u8)
		op := link.get_be(&cur, u16)
		if req.index == 0 {
			if action != 1 || op != 0 || observed != 0 do return 4
			observed = 10
			if lane == .Approval && !approval_service(link.server_deadline(&server)) do return 4
			if lane == .Handoff {
				path, _, worker_sha, worker_err := link.server_worker(&server)
				if worker_err != .None || path == {} || worker_sha == {} do return 4
				hash := link.digest_text(worker_sha)
				fmt.eprintln("PEER worker", string(hash[:]))
			}
		} else {
			if action != 2 || op < 1 || op > 7 || observed > 13 do return 4
			observed += 3
		}
		fmt.println("PEER observed", observed)
		if op > 1 do mode = op
		if mode == 7 do time.sleep(9*time.Second)
		body: [37]u8
		copy(body[:32], req.frame.hash[:])
		copy(body[32:35], req.frame.body)
		body[35] = 1
		body[36] = observed
		if mode == 2 {
			packet: [link.HEADER_SIZE+len(body)+len(link.Digest{})]u8
			raw, bad_err := link.encode_frame(packet[:], id, .Reply, req.index, body[:])
			if bad_err != .None do return 5
			raw[len(raw)-1] ~= 1
			if px.write(11, raw_data(raw), uint(len(raw))) != len(raw) do return 5
			continue
		}
		if mode == 3 do body[36] += 1
		if link.reply(&server, body[:]) != .None do return 5
		fmt.println("PEER sent", req.index)
		fmt.eprintln("PEER reply", req.index)
	}
}

observe_case :: proc() -> bool {
	root: link.Path
	if px.getcwd(raw_data(root[:]), len(root)) == nil || root[len(root)-1] != 0 do return false
	cwd := string(cstring(raw_data(root[:])))
	keys := [?]cstring{"HOME", "TMPDIR", "TMP", "TEMP", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"}
	leaves := [?]string{"/home", "/scratch", "/scratch", "/scratch", "/config", "/data", "/state", "/cache"}
	for key, i in keys {
		value := px.getenv(key)
		if value == nil do return false
		path := string(value)
		if len(path) != len(cwd)+len(leaves[i]) || path[:len(cwd)] != cwd || path[len(cwd):] != leaves[i] do return false
	}
	if px.getenv("OTEL_SDK_DISABLED") == nil || string(px.getenv("OTEL_SDK_DISABLED")) != "true" do return false
	fmt.println("PEER cwd", cwd)
	return true
}

approval_service :: proc(end: u64) -> bool {
	for fd in ([?]px.FD{3, 4, 6}) {
		st: px.stat_t
		if px.fstat(fd, &st) != {} || !px.S_ISDIR(st.st_mode) do return false
	}
	ch := [1]u8{0x52}
	if px.write(5, raw_data(ch[:]), 1) != 1 do return false
	for {
		now, err := link.now_ms()
		if err != .None || now >= end do return false
		poll := px.pollfd{fd = 5, events = {.IN}}
		n := px.poll(&poll, 1, i32(min(8000, end-now)))
		if n < 0 && px.errno() == .EINTR do continue
		if n <= 0 do return false
		return px.read(5, raw_data(ch[:]), 1) == 1 && ch[0] == 0x53
	}
}
