package pluginrun

// The guard: noko itself under GUARD_VERB. It runs the program in the sandbox
// and outlives a killed noko only long enough to stop it. Noko stops it by
// closing its stdin, which its death also does.

import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:thread"
import approot "../approot"
import "../sandbox"

// Set by the signal handler and by the helper thread. Lives for the process.
@(private = "file")
guard_cancel: sandbox.Cancel

@(private = "file")
on_signal :: proc "c" (_: posix.Signal) {
	sandbox.cancel(&guard_cancel)
}

// Shared with the helper thread. n and over are read only after the join.
@(private = "file")
Capture :: struct {
	stop_fd, pipe_fd: posix.FD,
	buffer:           []u8, // lifetime: owned by serve, which outlives the thread
	n:                int,
	over:             bool, // more than the buffer holds, or output was lost
}

// Watches the owner's pipe and collects the program's output until every
// writer of the pipe is closed.
@(private = "file")
capture_main :: proc(cap: ^Capture) {
	chunk: [16 * 1024]u8
	watching := true
	for {
		fds: [2]posix.pollfd
		fds[0] = {fd = cap.pipe_fd, events = {.IN}}
		count := 1
		if watching {
			fds[1] = {fd = cap.stop_fd, events = {.IN}}
			count = 2
		}
		if posix.poll(raw_data(fds[:]), posix.nfds_t(count), c.int(-1)) < 0 {
			if posix.errno() == .EINTR {continue}
			cap.over = true
			sandbox.cancel(&guard_cancel)
			return
		}
		// Data or the end of the owner's pipe: stop, and stop watching it.
		if watching && fds[1].revents != {} {
			sandbox.cancel(&guard_cancel)
			watching = false
		}
		if fds[0].revents == {} {continue}
		got := posix.read(cap.pipe_fd, raw_data(chunk[:]), len(chunk))
		if got < 0 {
			if posix.errno() == .EINTR || posix.errno() == .EAGAIN {continue}
			cap.over = true
			sandbox.cancel(&guard_cancel)
			return
		}
		if got == 0 {return}
		take := min(len(cap.buffer) - cap.n, int(got))
		copy(cap.buffer[cap.n:], chunk[:take])
		cap.n += take
		if int(got) > take && !cap.over {
			cap.over = true
			sandbox.cancel(&guard_cancel)
		}
	}
}

@(private = "file")
send_message :: proc "contextless" (tag: u8, head_bytes, body: []u8) -> bool {
	head: [MESSAGE_HEAD]u8
	message_head(&head, tag, len(head_bytes) + len(body))
	return write_all(1, head[:]) && write_all(1, head_bytes) && write_all(1, body)
}

@(private = "file")
send_end :: proc(end: End, output: []u8) -> int {
	head: [END_HEAD]u8
	encode_end_head(&head, end)
	return 0 if send_message('E', head[:], output) else 1
}

@(private = "file")
Run_Paths :: struct {
	app:    string, // HOME/.noko/nokoapp
	folder: string, // the private folder of this run
	copy:   string, // the pinned program inside it
	name:   cstring, // its base name
}

// Confines and runs the pinned copy. output is a view of buffer and is set only
// for a clean exit.
@(private = "file")
confine_and_run :: proc(r: ^Request, paths: Run_Paths, input: posix.FD, buffer: []u8) -> (end: End, output: []u8) {
	env, env_err := make([]sandbox.Env_Entry, len(r.env))
	if env_err != nil {return {kind = .Refused}, nil}
	defer delete(env)
	for entry, i in r.env {env[i] = {entry.name, entry.value}}
	reads := [1]string{paths.folder}
	request := sandbox.Request {
		program     = paths.copy,
		args        = r.args,
		working_dir = r.working_dir,
		reads       = reads[:],
		writes      = r.writes,
		host_env    = env,
		network     = false,
		timeout_ms  = r.timeout_ms,
	}
	// The plan stays in this frame: it is never copied.
	plan: sandbox.Plan
	if refusal := sandbox.prepare(&plan, &request, {app_root = paths.app, owner_home = r.home}); refusal.reason != .None {
		return {kind = .Refused}, nil
	}
	defer sandbox.destroy(&plan)

	ends: [2]posix.FD
	if posix.pipe(&ends) != .OK {return {kind = .Refused}, nil}
	reader, writer := ends[0], ends[1]
	defer posix.close(reader)
	writer_open := true
	defer if writer_open {posix.close(writer)}
	if posix.fcntl(reader, .SETFD, c.int(posix.FD_CLOEXEC)) == -1 ||
	   posix.fcntl(writer, .SETFD, c.int(posix.FD_CLOEXEC)) == -1 {
		return {kind = .Refused}, nil
	}
	null := posix.open("/dev/null", {.WRONLY, .CLOEXEC})
	if null < 0 {return {kind = .Refused}, nil}
	defer posix.close(null)

	capture := Capture{stop_fd = 0, pipe_fd = reader, buffer = buffer}
	// lifetime: capture lives in this frame; thread.destroy joins before it ends.
	helper := thread.create_and_start_with_poly_data(&capture, capture_main)
	if helper == nil {return {kind = .Refused}, nil}
	// Without this message noko may treat the program as never started, so it
	// does not start unless the message was written.
	announced := send_message('G', nil, nil)
	result: sandbox.Result
	if announced {
		result = sandbox.run(&plan, {input = i32(input), output = i32(writer), errors = i32(null)}, &guard_cancel)
	}
	// Only this thread held a writer, so the helper reaches the end.
	posix.close(writer)
	writer_open = false
	thread.destroy(helper)
	if !announced {return {kind = .Refused}, nil}
	end = guard_end(result, capture.over)
	if end.kind == .Exited && end.code == 0 {output = capture.buffer[:capture.n]}
	return end, output
}

// Builds the private folder, runs, removes the folder and only then answers.
@(private = "file")
serve :: proc(r: ^Request) -> int {
	refused := End{kind = .Refused}
	app, status, _ := approot.open_explained(r.home, .App, true)
	if status != .Ready {return send_end(refused, nil)}
	app_fd := posix.FD(app)
	defer posix.close(app_fd)
	app_buf: [approot.MAX_PATH]u8
	app_path, located := approot.locate(r.home, .App, app_buf[:])
	if !located {return send_end(refused, nil)}
	base := r.program[strings.last_index_byte(r.program, '/') + 1:]
	if base == "" || base == "." || base == ".." {return send_end(refused, nil)}
	buffer, buffer_err := make([]u8, MAX_OUTPUT)
	if buffer_err != nil {return send_end(refused, nil)}
	defer delete(buffer)

	name: [FOLDER_NAME_BYTES + 1]u8
	dir, made := make_folder(app_fd, &name)
	if !made {return send_end(refused, nil)}
	end := refused
	output: []u8
	base_name, base_err := strings.clone_to_cstring(base)
	source, source_err := strings.clone_to_cstring(r.program)
	folder, folder_err := strings.concatenate({app_path, "/", string(cstring(&name[0]))})
	copy_path, copy_err := strings.concatenate({folder, "/", base})
	if base_err == nil && source_err == nil && folder_err == nil && copy_err == nil {
		input := input_file(dir, r.input)
		if input >= 0 {
			if pin_program(dir, source, base_name, r.digest, context.allocator) {
				end, output = confine_and_run(r, {app_path, folder, copy_path, base_name}, input, buffer)
				_ = posix.unlinkat(dir, base_name, {})
			}
			posix.close(input)
		}
	}
	posix.close(dir)
	_ = posix.unlinkat(app_fd, cstring(&name[0]), {.REMOVEDIR})
	return send_end(end, output)
}

// The whole guard process. Its memory ends with it.
guard_main :: proc() -> int {
	// A closed reader must be EPIPE, and an ignored SIGCHLD would discard the
	// status the sandbox waits for.
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	reap := posix.SIG_DFL
	posix.signal(.SIGCHLD, cast(proc "c" (posix.Signal))reap)
	posix.signal(.SIGTERM, on_signal)
	posix.signal(.SIGINT, on_signal)
	posix.signal(.SIGHUP, on_signal)
	hello := HELLO
	if !send_message('H', nil, transmute([]u8)hello) {return 1}

	head: [MESSAGE_HEAD]u8
	if !read_exact(0, head[:]) {return 1}
	size := int(load_u32(head[1:]))
	if head[0] != 'R' || size < 1 || size > MAX_REQUEST {return 1}
	body, body_err := make([]u8, size)
	if body_err != nil {return 1}
	defer {
		mem.zero_explicit(raw_data(body), len(body))
		delete(body)
	}
	if !read_exact(0, body) {return 1}
	lists, lists_err := new(Decoded_Lists)
	if lists_err != nil {return 1}
	defer free(lists)
	request, ok := decode_request(body, lists)
	if !ok {return 1}
	return serve(&request)
}
