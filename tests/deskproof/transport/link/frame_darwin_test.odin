package link

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:encoding/json"
import "core:mem"
import "core:os"
import px "core:sys/posix"
import "core:testing"

@(private)
test_identity :: proc() -> Identity {
	return {
		lane = .Approval, schema = .Current, start = .Init, rows = 2,
		nonce = {0 = 1}, launch = {0 = 2}, inventory = {0 = 3}, entry = {0 = 4},
		model = {0 = 5}, trace = {0 = 6}, build = {0 = 7},
	}
}

@(test)
frame_encoding_and_refusals :: proc(t: ^testing.T) {
	check_selector_matrix(t)
	id := test_identity()
	body := [3]u8{1, 0, 0}
	buf: [HEADER_SIZE+3+32+1]u8
	packet, err := encode_frame(buf[:], id, .Request, 0, body[:])
	if !testing.expect_value(t, err, .None) do return
	prefix := [22]u8{'N','D','P','F',0,1,1,3,3,1,0,0,0,2,0,0,0,0,0,0,0,3}
	testing.expect(t, bytes.equal(prefix[:], buf[:22]))
	frame, actual := decode_frame(packet, id, .Request, 0)
	testing.expect_value(t, actual, .None)
	testing.expect(t, bytes.equal(body[:], frame.body))
	_, actual = decode_frame(packet, id, .Reply, 0)
	testing.expect_value(t, actual, .Sequence)
	_, actual = decode_frame(packet, id, .Request, 1)
	testing.expect_value(t, actual, .Sequence)
	identity_offsets := [?]int{9, 22, 54, 214}
	for at in identity_offsets {
		buf[at] ~= 1
		_, actual = decode_frame(packet, id, .Request, 0)
		testing.expect_value(t, actual, .Identity)
		buf[at] ~= 1
	}
	_, actual = decode_frame(packet[:len(packet)-1], id, .Request, 0)
	testing.expect_value(t, actual, .EOF)
	_, actual = decode_frame(buf[:], id, .Request, 0)
	testing.expect_value(t, actual, .Trailing)
	buf[18] = 255
	_, actual = decode_frame(packet, id, .Request, 0)
	testing.expect_value(t, actual, .Size)
	buf[18] = 0
	buf[len(packet)-1] ~= 1
	_, actual = decode_frame(packet, id, .Request, 0)
	testing.expect_value(t, actual, .Digest)

	scalar: [11]u8
	cur := Cursor{data = scalar[:]}
	put_bool(&cur, true)
	put_be(&cur, u16(0x1234))
	put_i64(&cur, -1)
	testing.expect(t, exact(&cur))
	cur.offset = 0
	testing.expect(t, get_bool(&cur))
	testing.expect_value(t, get_be(&cur, u16), 0x1234)
	testing.expect_value(t, get_i64(&cur), -1)
	testing.expect(t, exact(&cur))
	scalar[0] = 2
	cur.offset = 0
	testing.expect(t, !get_bool(&cur) && cur.bad)
}

@(private)
check_selector_matrix :: proc(t: ^testing.T) {
	id := test_identity()
	// Bits 0..3 are Init, Physical, Serial, and Independent.
	expected := [4][3]u8{{0, 0, 3}, {1, 15, 15}, {0, 0, 3}, {0, 0, 3}}
	for lane in 1..=4 {
		for schema in 1..=3 {
			for start in 1..=4 {
				id.lane, id.schema, id.start = Lane(lane), Schema(schema), Start(start)
				testing.expect_value(t, identity_valid(id), expected[lane-1][schema-1] & (1<<u8(start-1)) != 0)
			}
		}
	}
}

@(test)
absolute_deadline_arithmetic :: proc(t: ^testing.T) {
	end, err := hard_end(40, 2, 7000)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, end, 47040)
	end, err = expiry_end(100, 101, 3000, 3101, 10000)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, end, 7101)
	end, err = expiry_end(100, 101, 302000, 302100, 400000)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, end, 306100)
	_, err = expiry_end(100, 101, 302000, 302102, 400000)
	testing.expect_value(t, err, .Timeout)
	_, err = expiry_end(max(u64)-10, max(u64)-1, 3000, max(u64)-1, max(u64))
	testing.expect_value(t, err, .Timeout)
	_, err = hard_end(max(u64)-10, 1, 0)
	testing.expect_value(t, err, .Timeout)
	_, err = hard_end(1, 1, max(u64))
	testing.expect_value(t, err, .Timeout)
}

@(test)
diagnostic_report_persistence :: proc(t: ^testing.T) {
	tmp := px.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil) do return
	seed := control_path(string(tmp), "/run.report.XXXXXXXX")
	name := px.mkdtemp(raw_data(seed[:]))
	if !testing.expect(t, name != nil) do return
	root := string(name)
	defer testing.expect(t, os.remove_all(root) == nil)
	now, err := now_ms()
	if !testing.expect_value(t, err, .None) do return
	end := now+STEP_MS
	logs: Diagnostic_Logs
	_, err = create_diagnostics(&logs, root, end)
	defer for &fd in logs.fds do testing.expect_value(t, close_fd(&fd), .None)
	if !testing.expect_value(t, err, .None) do return
	client: Client
	id := test_identity()
	cut := First_Cut{row = 2, occurrence = 1, field = "quoted \"field\"\n", remoteError = -17}
	cleanup := [?]Error{.Close}
	err = finish_diagnostics(&logs, &client, id, root, end, .Remote, &cut, cleanup[:])
	testing.expect_value(t, err, .Remote)
	testing.expect_value(t, logs.fds, [2]px.FD{-1, -1})
	testing.expect_value(t, finish_diagnostics(&logs, &client, id, root, end, .Remote), .State)

	path := output_path(root, "companion.json")
	fd, st, open_err := walk(path_text(&path), false, end)
	if !testing.expect_value(t, open_err, .None) do return
	defer testing.expect_value(t, close_fd(&fd), .None)
	testing.expect(t, private_mode(st) && native_pin(st).mode == 0o100600 && st.st_nlink == 1)
	buf: [4096]u8
	if !testing.expect(t, st.st_size > 0 && st.st_size <= px.off_t(len(buf))) do return
	data := buf[:int(st.st_size)]
	if !testing.expect_value(t, read_fd_exact(fd, data, 0, end), .None) do return
	if !testing.expect_value(t, file_end(fd, len(data), st, end), .None) do return
	value, parse_err := json.parse(data, .JSON, parse_integers = true)
	if !testing.expect_value(t, parse_err, .None) do return
	defer json.destroy_value(value)
	report, object := value.(json.Object)
	if !testing.expect(t, object) do return
	for key in ([?]string{"rawStatus", "exitStatus"}) {
		field, present := report[key]
		_, null := field.(json.Null)
		testing.expect(t, present && null, key)
	}
	testing.expect_value(t, report["pid"].(json.Integer), 0)
	testing.expect_value(t, report["firstError"].(json.String), "Remote")
	testing.expect(t, report["logsComplete"].(json.Boolean))
	testing.expect_value(t, report["cleanupCount"].(json.Integer), 1)
	errors := report["cleanupErrors"].(json.Array)
	if testing.expect_value(t, len(errors), 1) {
		testing.expect_value(t, errors[0].(json.String), "Close")
	}
	first := report["firstCut"].(json.Object)
	testing.expect_value(t, first["row"].(json.Integer), 2)
	testing.expect_value(t, first["occurrence"].(json.Integer), 1)
	testing.expect_value(t, first["field"].(json.String), cut.field)
	testing.expect_value(t, first["remoteError"].(json.Integer), cut.remoteError)
	empty_hash := digest_text(digest(nil))
	for key, i in ([?]string{"stdout", "stderr"}) {
		log := report[key].(json.Object)
		testing.expect_value(t, log["path"].(json.String), path_text(&logs.paths[i]))
		testing.expect_value(t, log["size"].(json.Integer), 0)
		testing.expect_value(t, log["sha256"].(json.String), string(empty_hash[:]))
	}
}

@(test)
diagnostic_report_refuses_existing_names :: proc(t: ^testing.T) {
	tmp := px.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil) do return
	for alias in ([?]string{"regular", "symlink", "hardlink"}) {
		seed := control_path(string(tmp), "/run.report.XXXXXXXX")
		name := px.mkdtemp(raw_data(seed[:]))
		if !testing.expect(t, name != nil) do return
		root := string(name)
		defer testing.expect(t, os.remove_all(root) == nil)
		now, err := now_ms()
		if !testing.expect_value(t, err, .None) do return
		end := now+STEP_MS
		logs: Diagnostic_Logs
		_, err = create_diagnostics(&logs, root, end)
		defer for &fd in logs.fds do testing.expect_value(t, close_fd(&fd), .None)
		if !testing.expect_value(t, err, .None) do return
		report := output_path(root, "companion.json")
		target := output_path(root, "existing")
		if alias == "regular" do target = report
		sentinel := "{\"invalid\":"
		if !testing.expect(t, control_file(&target, transmute([]u8)sentinel)) do return
		switch alias {
		case "symlink":
			if !testing.expect(t, os.symlink(path_text(&target), path_text(&report)) == nil) do return
		case "hardlink":
			if !testing.expect(t, os.link(path_text(&target), path_text(&report)) == nil) do return
		}
		client: Client
		// Complete process evidence isolates the failure to the report destination.
		client.wire.evidence = {first = .None, pid = 2, closed_frame = true, eof = true, reaped = true}
		err = finish_diagnostics(&logs, &client, test_identity(), root, end, .None)
		testing.expect(t, err == .Write, alias)
		remainder, read_err := os.read_entire_file(path_text(&target), context.allocator)
		if !testing.expect(t, read_err == nil) do return
		defer delete(remainder)
		testing.expect(t, string(remainder) == sentinel, alias)
	}
}

@(private)
Control :: enum u8 {
	Roundtrip, Fragmented, Trailing_Close, Nonzero_Exit, Stuck,
	Late_EOF, Bad_Close, Child_Leak, Bad_Build, Bad_Record, Allocation,
	Replay, Pipeline, Dirty, Exit_Before_Drain, Expired_Checkpoint, Bad_Projection,
	Short_Reply, Oversize_Reply, Broken_Pipe, Peer_Allocation, Parent_Service,
	Build_Descriptors, Unpaired_Build_Descriptors, Duplicate_Parent_Fd,
	Reserved_Parent_Fd, Wrong_Run_Pin, Unsafe_Parent_Mode, Parent_Service_Refusal,
}

@(private)
control_path :: proc(root, leaf: string) -> (out: Path) {
	if len(root) < len(out) && len(leaf) < len(out)-len(root) {
		copy(out[:], transmute([]u8)root)
		copy(out[len(root):], transmute([]u8)leaf)
	}
	return
}

@(private)
control_image :: proc(path: Path, dir: bool, end: u64) -> (Image, Error) {
	image := Image{path = path}
	fd, st, err := walk(path_text(&image.path), dir, end)
	if err != .None do return {}, err
	image.pin = native_pin(st)
	err = close_fd(&fd)
	if err != .None do return {}, err
	if !dir {
		bytes, read_err := os.read_entire_file(path_text(&image.path), context.allocator)
		if read_err != nil {
			return {}, .Read
		}
		image.sha = digest(bytes)
		delete(bytes)
	}
	return image, .None
}

@(private)
control_put_path :: proc(cur: ^Cursor, path: ^Path) {
	s := path_text(path)
	put_be(cur, u32(len(s)))
	put_bytes(cur, transmute([]u8)s)
}

@(private)
control_put_pin :: proc(cur: ^Cursor, pin: Pin) {
	put_be(cur, pin.device)
	put_be(cur, pin.inode)
	put_be(cur, pin.uid)
	put_be(cur, pin.mode)
}

@(private)
control_put_image :: proc(cur: ^Cursor, image: ^Image) {
	control_put_path(cur, &image.path)
	control_put_pin(cur, image.pin)
	put_bytes(cur, image.sha[:])
}

@(private)
control_record :: proc(cur: ^Cursor, p: ^Plan, projection: bool) {
	b := &p.projection
	put_be(cur, u32(0x4e445050 if projection else 0x4e44504c))
	put_be(cur, u16(1))
	put_be(cur, u8(b.id.lane))
	put_be(cur, u8(b.id.schema))
	put_be(cur, u8(b.id.start))
	put_be(cur, b.id.rows)
	if projection {
		put_identity_tail(cur, b.id)
	} else {
		put_bytes(cur, b.id.nonce[:])
		put_bytes(cur, b.id.inventory[:])
		put_bytes(cur, b.id.entry[:])
		put_bytes(cur, b.id.model[:])
		put_bytes(cur, b.id.trace[:])
		put_bytes(cur, b.id.build[:])
		control_put_image(cur, &p.runner)
	}
	if projection {
		control_put_pin(cur, b.sibling.pin)
		put_bytes(cur, b.sibling.sha[:])
		control_put_pin(cur, b.worker.pin)
		put_bytes(cur, b.worker.sha[:])
	} else {
		control_put_image(cur, &b.sibling)
		control_put_image(cur, &b.worker)
		control_put_path(cur, &b.root.path)
	}
	control_put_pin(cur, b.root.pin)
	if !projection {
		control_put_path(cur, &p.trace.path)
		control_put_pin(cur, p.trace.pin)
		put_be(cur, p.trace_size)
	}
	put_be(cur, b.started)
	put_be(cur, b.end)
	put_be(cur, b.wait_budget)
}

@(private)
control_file :: proc(path: ^Path, data: []u8) -> bool {
	return os.write_entire_file(path_text(path), data) == nil &&
	       px.chmod(cstring(raw_data(path[:])), transmute(px.mode_t)u16(0o400)) == {}
}

@(private)
control_mount :: proc(path: ^Path, target: px.FD) -> bool {
	f := px.open(cstring(raw_data(path[:])), {.CLOEXEC, .NOFOLLOW})
	if f < 0 do return false
	if f == target do return true
	ok := px.dup2(f, target) == target
	return close_fd(&f) == .None && ok
}

@(private)
Control_Service :: struct { fd: px.FD, enabled, used: bool }

@(private)
control_interests :: proc(data: rawptr) -> px.Poll_Event {
	service := cast(^Control_Service)data
	return {.IN} if service != nil && service.enabled else {}
}

@(private)
control_service :: proc(data: rawptr, events: px.Poll_Event, end: u64) -> Error {
	service := cast(^Control_Service)data
	if service == nil || service.used || .IN not_in events do return .Parent
	byte: [1]u8
	got := px.read(service.fd, raw_data(byte[:]), 1)
	if got != 1 || byte[0] != 0x52 do return .Parent
	byte[0] = 0x53
	if px.write(service.fd, raw_data(byte[:]), 1) != 1 do return .Parent
	service.used = true
	_, err := remaining(end)
	return err
}

@(private)
control_no_memory :: proc(_: rawptr, _: mem.Allocator_Mode, _: int, _: int, _: rawptr, _: int, _: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(private)
control_parent :: proc(t: ^testing.T, root: string, variant: Control) -> bool {
	plan: Plan
	p := &plan.projection
	p.id = test_identity()
	now, err := now_ms()
	if !testing.expect_value(t, err, .None) do return false
	end, budget_error := hard_end(now, p.id.rows, 0)
	if !testing.expect_value(t, budget_error, .None) do return false
	p.started, p.end = now, end
	p.root, err = control_image(control_path(root, ""), true, end)
	if !testing.expect_value(t, err, .None) do return false
	// proc_pidpath can write unrelated bytes after the terminating NUL. NDPL
	// carries only the name, and the expected Plan must have a zero-filled tail.
	raw_runner: Path
	for &b in raw_runner do b = 0xff
	if !testing.expect(t, pid_path(px.getpid(), raw_data(raw_runner[:]), MAX_PATH) > 0) do return false
	runner_len := bytes.index_byte(raw_runner[:], 0)
	if !testing.expect(t, runner_len >= 2) do return false
	runner: Path
	copy(runner[:], raw_runner[:runner_len])
	plan.runner, err = control_image(runner, false, end)
	if !testing.expect_value(t, err, .None) do return false
	if !testing.expect(t, plan.runner.pin.mode == 0o100500,
	                   "seal the private link-control executable to mode 0500 before running it") {
		return false
	}
	sibling := control_path(root, "/peer")
	if !testing.expect(t, os.copy_file(path_text(&sibling), path_text(&runner)) == nil &&
	   px.chmod(cstring(raw_data(sibling[:])), transmute(px.mode_t)u16(0o500)) == {}) {
		return false
	}
	p.sibling, err = control_image(sibling, false, end)
	if !testing.expect_value(t, err, .None) do return false
	if variant == .Bad_Build do p.sibling.sha[0] ~= 1
	trace := [?]u8{'{','}'}
	trace_path := control_path(root, "/trace")
	scenario := control_path(root, "/scenario")
	mode := [1]u8{u8(variant)}
	if !testing.expect(t, control_file(&trace_path, trace[:]) && control_file(&scenario, mode[:])) {
		return false
	}
	plan.trace, err = control_image(trace_path, false, end)
	if !testing.expect_value(t, err, .None) do return false
	plan.trace_size = len(trace)
	p.id.trace = plan.trace.sha
	record, projection: [MAX_RECORD]u8
	w := Cursor{data = record[:]}
	control_record(&w, &plan, false)
	// NDPL has 473 fixed bytes and four present paths for this Approval fixture.
	sibling_len := len(path_text(&sibling))
	launch_size := 473 + runner_len + sibling_len + len(root) + len(path_text(&trace_path))
	if !testing.expect(t, !w.bad && w.offset == launch_size) do return false
	p.id.launch = digest(record[:w.offset])
	r := Cursor{data = projection[:]}
	control_record(&r, &plan, true)
	if !testing.expect(t, !r.bad && r.offset == 397) do return false
	if variant == .Roundtrip {
		worker_offset := 205 + 60 + runner_len + 60 + sibling_len
		absent_image: [60]u8
		absent_short: [56]u8
		if !testing.expect(t, bytes.equal(record[worker_offset:worker_offset+60], absent_image[:])) ||
		   !testing.expect(t, bytes.equal(projection[293:349], absent_short[:])) {
			return false
		}
	}
	if variant == .Bad_Record do w.offset += 1
	if variant == .Bad_Projection do r.offset += 1
	record_path := control_path(root, "/record")
	project_path := control_path(root, "/projection")
	if !testing.expect(t, control_file(&record_path, record[:w.offset]) &&
	   control_file(&project_path, projection[:r.offset])) {
		return false
	}
	if !testing.expect(t, px.fcntl(RECORD_FD, .GETFD) < 0 && px.fcntl(PROJECTION_FD, .GETFD) < 0) do return false
	record_fd, projection_fd := RECORD_FD, PROJECTION_FD
	if !testing.expect(t, control_mount(&record_path, record_fd)) do return false
	defer testing.expect_value(t, close_fd(&record_fd), .None)
	if !testing.expect(t, control_mount(&project_path, projection_fd)) do return false
	defer testing.expect_value(t, close_fd(&projection_fd), .None)
	if variant == .Roundtrip {
		// Compare bytes read through both mounted ABI slots before binding the trace.
		for fd, i in ([2]px.FD{record_fd, projection_fd}) {
			want := record[:w.offset] if i == 0 else projection[:r.offset]
			read_buf: [MAX_RECORD]u8
			got, record_err := read_record(fd, read_buf[:], end)
			if !testing.expect_value(t, record_err, .None) || !testing.expect(t, bytes.equal(got, want)) do return false
		}
	}
	bound, bind_err := bind(path_text(&trace_path), trace[:], .Approval, .Current, .Init, p.id.rows)
	if variant == .Bad_Record do return testing.expect_value(t, bind_err, .Record)
	if !testing.expect_value(t, bind_err, .None) do return false
	if !testing.expect_value(t, bound, plan) do return false

	parent := Parent_Fds{service = control_service, interests = control_interests}
	dirs := [?]string{"/workspace", "/install", "", "/source", "/toolchain"}
	held: [len(dirs)]px.FD
	for &fd in held do fd = -1
	defer for &fd in held do testing.expect_value(t, close_fd(&fd), .None)
	for leaf, i in dirs {
		path := control_path(root, leaf)
		held[i] = px.open(cstring(raw_data(path[:])), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
		if !testing.expect(t, held[i] >= 3, leaf) do return false
	}
	sockets: [2]px.FD
	if !testing.expect(t, px.socketpair(.UNIX, .STREAM, {}, &sockets) == {}) do return false
	defer for &fd in sockets do testing.expect_value(t, close_fd(&fd), .None)
	for fd in sockets {
		if !testing.expect(t, px.fcntl(fd, .SETFD, c.int(1)) >= 0) {
			return false
		}
	}
	service := Control_Service{fd = sockets[0]}
	parent.peer = sockets[0]
	parent.service_data = &service
	parent.approval = {held[0], held[1], sockets[1], held[2], 0, 0}
	bad_parent := true
	#partial switch variant {
	case .Unpaired_Build_Descriptors: parent.approval[4] = held[3]
	case .Duplicate_Parent_Fd: parent.approval[1] = held[0]
	case .Reserved_Parent_Fd: parent.approval[3] = RECORD_FD
	case .Wrong_Run_Pin: parent.approval[3] = held[3]
	case .Unsafe_Parent_Mode:
		if !testing.expect(t, px.fchmod(held[0], transmute(px.mode_t)u16(0o755)) == {}) do return false
	case:
		bad_parent = false
		if variant == .Build_Descriptors {
			parent.approval[4], parent.approval[5] = held[3], held[4]
		}
	}
	out, log_err := control_log(root, "/stdout")
	if !testing.expect_value(t, log_err, .None) do return false
	defer testing.expect_value(t, close_fd(&out), .None)
	err_log, err_log_error := control_log(root, "/stderr")
	if !testing.expect_value(t, err_log_error, .None) do return false
	defer testing.expect_value(t, close_fd(&err_log), .None)
	parent.stdout, parent.stderr = out, err_log
	client: Client
	allocator := context.allocator
	if variant == .Allocation do allocator = {control_no_memory, nil}
	open_err := open(&client, &bound, parent, allocator)
	defer abort(&client)
	if variant == .Bad_Projection do return testing.expect(t, open_err == .Record && client.pid == 0)
	// Successful projection validation transfers this descriptor to open.
	if !testing.expect(t, client.projection_consumed) do return false
	projection_fd = -1
	if bad_parent {
		e := client_evidence(&client)
		return testing.expect(t, open_err == .Parent && e.first == .Parent && e.pid == 0 &&
		                      !e.reaped && e.cleanup_count == 0 && client.wire.buf == nil)
	}
	if variant == .Allocation || variant == .Bad_Build {
		expect := Error.Allocate if variant == .Allocation else .Digest
		return testing.expect(t, open_err == expect && client.pid == 0 && client.wire.buf == nil)
	}
	if !testing.expect_value(t, open_err, .None) do return false
	if !testing.expect_value(t, close_fd(&sockets[1]), .None) do return false
	ok := control_exchange(t, &client, variant, &service)
	return ok && testing.expect_value(t, service.used, variant == .Parent_Service)
}

@(private)
control_log :: proc(root, leaf: string) -> (px.FD, Error) {
	path := control_path(root, leaf)
	fd := px.open(cstring(raw_data(path[:])), {.WRONLY, .CREAT, .EXCL, .APPEND, .CLOEXEC},
	              transmute(px.mode_t)u16(0o600))
	return fd, (.None if fd >= 0 else .Path)
}

@(private)
control_exchange :: proc(t: ^testing.T, client: ^Client, variant: Control, service: ^Control_Service) -> bool {
	for i in 0..<2 {
		now, err := now_ms()
		if !testing.expect_value(t, err, .None) {
			return false
		}
		req := [3]u8{1, 0, 0} if i == 0 else [3]u8{2, 0, 1}
		end := now+STEP_MS
		if (variant == .Stuck || variant == .Expired_Checkpoint) && i == 1 do end = now+200
		service.enabled = i == 1 && (variant == .Parent_Service || variant == .Parent_Service_Refusal)
		body, exchange_err := exchange(client, u32(i), req[:], end)
		if variant == .Peer_Allocation {
			e := abort(client)
			return testing.expect(t, i == 0 && exchange_err == .EOF && e.reaped && !e.forced)
		}
		if i == 1 {
			if variant == .Parent_Service_Refusal {
				e := abort(client)
				return testing.expect(t, exchange_err == .Parent && e.first == .Parent && e.reaped &&
				                      !e.forced && !e.uncertain && px.WIFEXITED(e.status) && px.WEXITSTATUS(e.status) == 0)
			}
			expect := Error.None
			#partial switch variant {
			case .Stuck: expect = .Timeout
			case .Replay: expect = .Sequence
			case .Dirty: expect = .Digest
			case .Pipeline: expect = .Trailing
			case .Short_Reply: expect = .EOF
			case .Oversize_Reply: expect = .Size
			case .Broken_Pipe: expect = .Write
			}
			if expect != .None {
				e := abort(client)
				return testing.expect(t, exchange_err == expect && e.first == expect && e.reaped && !e.uncertain)
			}
		}
		if !testing.expect(t, exchange_err == .None && len(body) == 37 && body[36] == u8(i)) {
			return false
		}
		if variant == .Expired_Checkpoint && i == 1 {
			for {
				ms, remaining_err := remaining(end)
				if remaining_err == .Timeout do break
				if px.poll(nil, 0, ms) < 0 && px.errno() != .EINTR do return false
			}
			checkpoint_err := checkpoint(client)
			e := abort(client)
			return testing.expect(t, checkpoint_err == .Timeout && e.first == .Timeout && e.reaped && !e.uncertain)
		}
		if !testing.expect_value(t, checkpoint(client), .None) {
			return false
		}
	}
	if variant == .Bad_Close {
		// Lose the real request descriptor while its owner still holds the number.
		if !testing.expect(t, px.close(client.wire.output) == {}) {
			return false
		}
		e := abort(client)
		return testing.expect(t, .Close in e.cleanup && e.reaped && !e.uncertain)
	}
	if variant == .Exit_Before_Drain || variant == .Late_EOF {
		return control_drain(t, client, variant)
	}
	result := finish(client)
	e := client_evidence(client)
	#partial switch variant {
	case .Trailing_Close: return testing.expect(t, result == .Trailing && e.reaped && !e.eof)
	case .Nonzero_Exit: return testing.expect(t, result == .Exit && e.reaped && e.eof)
	case .Child_Leak: return testing.expect(t, result == .Group && e.reaped && e.forced && e.eof)
	case: return testing.expect(t, result == .None && e.reaped && e.eof && !e.forced && e.cleanup_count == 0)
	}
}

@(private)
control_drain :: proc(t: ^testing.T, client: ^Client, variant: Control) -> bool {
	now, err := now_ms()
	if !testing.expect_value(t, err, .None) do return false
	if variant == .Late_EOF {
		if !testing.expect_value(t, close_request(client, now+200), .None) do return false
		err = collect_closed(client)
		e := abort(client)
		return testing.expect(t, err == .Timeout && e.closed_frame && !e.eof && e.reaped && !e.forced)
	}
	if !testing.expect_value(t, close_request(client, now+STEP_MS), .None) do return false
	for {
		ready, peek_err := peek_child(client, client.wire.step)
		if !testing.expect_value(t, peek_err, .None) do return false
		if ready do break
		if !testing.expect(t, px.poll(nil, 0, 5) >= 0) do return false
	}
	if !testing.expect(t, !client.wire.evidence.eof && !client.wire.evidence.reaped) do return false
	if !testing.expect_value(t, collect_closed(client), .None) do return false
	close_wire(&client.wire)
	cleanup(&client.wire, close_fd(&client.image))
	client.wire.phase = .Done
	e := client_evidence(client)
	return testing.expect(t, e.eof && e.reaped && e.cleanup_count == 0)
}

@(test)
private_link_sessions :: proc(t: ^testing.T) {
	tmp := px.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil) do return
	root := string(tmp)
	// TMPDIR must be a coordinator-owned canonical private run directory.
	now, err := now_ms()
	if !testing.expect_value(t, err, .None) do return
	dir, st, walk_err := walk(root, true, now+STEP_MS)
	if !testing.expect_value(t, walk_err, .None) do return
	close_err := close_fd(&dir)
	if !testing.expect(t, close_err == .None && private_mode(st)) do return
	for variant in Control {
		seed := control_path(root, "/run.link.XXXXXXXX")
		name := px.mkdtemp(raw_data(seed[:]))
		if !testing.expect(t, name != nil) {
			return
		}
		case_root := string(name)
		dirs := [?]string{"/home", "/scratch", "/config", "/data", "/state", "/cache",
		                 "/workspace", "/install", "/source", "/toolchain"}
		for leaf in dirs {
			path := control_path(case_root, leaf)
			if !testing.expect(t, px.mkdir(cstring(raw_data(path[:])), transmute(px.mode_t)u16(0o700)) == {}) {
				return
			}
		}
		if !testing.expect(t, control_parent(t, case_root, variant), case_root) {
			return
		}
		if !testing.expect(t, os.remove_all(case_root) == nil) {
			return
		}
	}
}

@(private)
control_child_directory :: proc(fd: px.FD, leaf: cstring) -> bool {
	held, named: px.stat_t
	return px.fstat(fd, &held) == {} && px.S_ISDIR(held.st_mode) && private_mode(held) &&
	       px.fstatat(6, leaf, &named, {.SYMLINK_NOFOLLOW}) == {} && native_pin(held) == native_pin(named)
}

@(private)
control_scenario :: proc() -> (Control, Error) {
	now, clock_err := now_ms()
	if clock_err != .None do return {}, clock_err
	p, _, err := read_projection(RECORD_FD, now+STEP_MS)
	if err != .None || p.id.nonce != test_identity().nonce do return {}, first_error(err, .Record)
	root: Path
	st: px.stat_t
	if px.getcwd(raw_data(root[:]), MAX_PATH) == nil || root[MAX_PATH-1] != 0 ||
	   px.fstat(6, &st) != {} || native_pin(st) != p.root.pin {
		return {}, .Path
	}
	tmp := control_path(path_text(&root), "/scratch")
	if string(px.getenv("TMPDIR")) != path_text(&tmp) do return {}, .Path
	fd := px.openat(6, "scenario", {.CLOEXEC, .NOFOLLOW})
	if fd < 0 do return {}, .Path
	payload: [1]u8
	n, read_err := at_fd(fd, payload[:], 0, now+STEP_MS)
	err = read_err
	close_err := close_fd(&fd)
	if err != .None || close_err != .None || n != 1 || payload[0] > u8(max(Control)) {
		return {}, .Read
	}
	return Control(payload[0]), .None
}

@(private)
control_fragment :: proc(server: ^Server, body: []u8) -> Error {
	ch := &server.wire
	packet, err := encode_frame(ch.buf, ch.id, .Reply, ch.index, body)
	if err != .None do return err
	if px.write(ch.output, raw_data(packet), 1) != 1 do return .Write
	if px.poll(nil, 0, 15) != 0 do return .Write
	if px.write(ch.output, raw_data(packet[1:]), uint(len(packet)-1)) != len(packet)-1 do return .Write
	ch.index += 1
	ch.phase = .Ready
	return .None
}

@(private)
control_bad_reply :: proc(server: ^Server, body: []u8, variant: Control) -> Error {
	ch := &server.wire
	index := u32(0) if variant == .Replay else ch.index
	packet, err := encode_frame(ch.buf, ch.id, .Reply, index, body)
	if err != .None do return err
	if variant == .Dirty do packet[len(packet)-1] ~= 1
	if variant == .Oversize_Reply do packet[18] = 255
	if variant == .Short_Reply do packet = packet[:HEADER_SIZE-1]
	if variant == .Pipeline {
		ch.buf[len(packet)] = 1
		packet = ch.buf[:len(packet)+1]
	}
	// One pipe write makes the extra byte visible with the reply itself.
	if px.write(ch.output, raw_data(packet), len(packet)) != len(packet) do return .Write
	if variant == .Short_Reply do return close_fd(&ch.output)
	probe: [1]u8
	n, read_err := wire_read(ch.input, probe[:], ch.step)
	if read_err != .None || n != 0 do return .Read
	return .None
}

@(private)
control_close :: proc(server: ^Server, scenario: Control) -> Error {
	ch := &server.wire
	payload: [12]u8
	cur := Cursor{data = payload[:]}
	put_be(&cur, ch.index)
	if scenario != .Trailing_Close && scenario != .Late_EOF && scenario != .Child_Leak {
		return closed(server, 0, 0)
	}
	if _, err := send(ch, .Closed, payload[:]); err != .None do return err
	if scenario == .Late_EOF {
		if px.poll(nil, 0, 500) != 0 {
			return .Close
		}
	} else if scenario == .Trailing_Close {
		if px.write(ch.output, raw_data(payload[:]), 1) != 1 {
			return .Write
		}
	} else {
		// The deliberately faulty peer's short-lived descendant stays in its
		// private group. The outer link owns containment and can never reap it.
		args := [3]cstring{"/bin/sleep", "4", nil}
		env := [1]cstring{nil}
		pid: px.pid_t
		attr: rawptr
		if attr_init(&attr) != 0 do return .Spawn
		configured := attr_flags(&attr, 0x4000) == 0
		spawned := configured && px.posix_spawn(&pid, args[0], nil, &attr, raw_data(args[:]), raw_data(env[:])) == {}
		released := attr_destroy(&attr) == 0
		if !spawned || !released do return .Spawn
	}
	close_wire(ch)
	ch.phase = .Done
	return .None
}

// The same test executable is copied into private scratch and spawned by
// open. The coordinator selects the parent tests explicitly.
@(test)
deskproof_session :: proc(t: ^testing.T) {
	scenario, err := control_scenario()
	if !testing.expect_value(t, err, .None) do return
	if !testing.expect(t, control_child_directory(3, "workspace") && control_child_directory(4, "install")) do return
	if scenario == .Build_Descriptors {
		if !testing.expect(t, control_child_directory(7, "source") && control_child_directory(8, "toolchain")) do return
	}
	server: Server
	if scenario == .Peer_Allocation {
		now, clock_err := now_ms()
		if !testing.expect_value(t, clock_err, .None) do return
		// Let the real writer finish the small init frame before closing either pipe.
		if !testing.expect_value(t, poll_io(10, {.IN}, now+STEP_MS, nil), .None) do return
		testing.expect_value(t, accept(&server, .Approval, {control_no_memory, nil}), .Allocate)
		return
	}
	if !testing.expect_value(t, accept(&server, .Approval), .None) do return
	defer abort_server(&server)
	for i in 0..<2 {
		req, recv_err := next(&server)
		if !testing.expect(t, recv_err == .None && !req.closing && req.index == u32(i)) {
			return
		}
		if (scenario == .Parent_Service || scenario == .Parent_Service_Refusal) && i == 1 {
			byte := [1]u8{0x52 if scenario == .Parent_Service else 0x51}
			if !testing.expect(t, px.write(5, raw_data(byte[:]), 1) == 1) do return
			n, parent_err := wire_read(5, byte[:], server.wire.step)
			if scenario == .Parent_Service_Refusal {
				testing.expect(t, n == 0 && parent_err == .None)
				return
			}
			if !testing.expect(t, n == 1 && parent_err == .None && byte[0] == 0x53) do return
		}
		if scenario == .Stuck && i == 1 {
			byte: [1]u8
			n, read_err := wire_read(server.wire.input, byte[:], server.wire.step)
			testing.expect(t, n == 0 && read_err == .None)
			return
		}
		body: [37]u8
		cur := Cursor{data = body[:]}
		put_bytes(&cur, req.frame.hash[:])
		put_be(&cur, req.frame.body[0])
		put_be(&cur, u16(i))
		put_be(&cur, u8(1))
		put_be(&cur, u8(i))
		if scenario == .Broken_Pipe && i == 0 {
			if !testing.expect_value(t, close_fd(&server.wire.input), .None) do return
			_, err = send(&server.wire, .Reply, body[:])
			if !testing.expect_value(t, err, .None) do return
			testing.expect(t, px.poll(nil, 0, 500) == 0)
			return
		}
		if i == 1 && (scenario == .Replay || scenario == .Pipeline || scenario == .Dirty ||
		   scenario == .Short_Reply || scenario == .Oversize_Reply) {
			testing.expect_value(t, control_bad_reply(&server, body[:], scenario), .None)
			return
		}
		err = control_fragment(&server, body[:]) if scenario == .Fragmented else reply(&server, body[:])
		if !testing.expect_value(t, err, .None) {
			return
		}
		if scenario == .Expired_Checkpoint && i == 1 {
			byte: [1]u8
			n, read_err := wire_read(server.wire.input, byte[:], server.wire.step)
			testing.expect(t, n == 0 && read_err == .None)
			return
		}
	}
	_, err = next(&server)
	if !testing.expect_value(t, err, .None) do return
	if !testing.expect_value(t, control_close(&server, scenario), .None) do return
	if scenario == .Nonzero_Exit do os.exit(23)
}
