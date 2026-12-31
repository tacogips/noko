package main

import "core:os"
import "core:sys/posix"
import "core:time"
import sa "../../connectors/socialauth"
import transport "../../connectors/transport"
import youtube "../../connectors/youtube"
import spec "../../connectors/youtube/spec"
import "../../flowrun"

@(init, private = "file")
register_youtube_cli :: proc "contextless" () {
	connector_cli_add({"youtube", youtube_family_help, youtube_family_run})
}

@(private = "file")
youtube_family_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != "youtube" || args[1] != "auth" {return 0, false}
	if len(args) == 2 || len(args) == 3 && args[2] == "--help" {return help_write(spec.AUTH_HELP), true}
	return 0, false
}

@(private)
youtube_cancel: transport.Cancel

@(private = "file")
youtube_stop :: proc "c" (_: posix.Signal) {
	transport.cancel(&youtube_cancel)
}

@(private = "file")
youtube_family_run :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != "youtube" {return 0, false}
	if code, handled := youtube_family_help(args); handled {return code, true}
	if len(args) < 2 {return service_error("noko: youtube: invalid arguments\n", 2), true}
	flowrun.native_ignore_sigpipe()
	posix.signal(.SIGINT, youtube_stop)
	posix.signal(.SIGTERM, youtube_stop)
	if args[1] == "auth" {return youtube_auth_main(args[2:]), true}
	command, parsed := spec.parse(args[1:])
	if !parsed {return service_error("noko: youtube: invalid arguments\n", 2), true}
	if command.snapshot != "" {return youtube_snapshot_preview(command), true}
	return youtube_local_command(command), true
}

@(private = "file")
youtube_auth_main :: proc(args: []string) -> int {
	request, valid := youtube.parse_auth(args)
	if !valid {return service_error("noko: youtube auth: invalid arguments\n", 2)}
	command, parsed := sa.parse_auth(.YouTube, request.args[:request.count])
	if !parsed {return 2}
	if command.verb == .Help {return help_write(spec.AUTH_HELP)}
	local: youtube.Local
	home := os.get_env("HOME", context.temp_allocator)
	deadline := time.tick_add(time.tick_now(), request.timeout)
	if !youtube.open_local(&local, home, deadline, &youtube_cancel, {}, command.verb == .Login, false, false, context.allocator) {
		_ = youtube.close_local(&local)
		return service_error("noko: youtube auth: private store unavailable\n", 1)
	}
	return youtube_auth_opened(&local, request)
}

@(private)
youtube_auth_opened :: proc(local: ^youtube.Local, request: youtube.Auth_Request) -> int {
	out: [256]byte
	code, n := youtube.run_auth_local(local, request, proc(_: rawptr, line: string) {
		_ = service_error(line, 0)
		_ = service_error("\n", 0)
	}, out[:])
	if n != 0 && help_write(string(out[:n])) != 0 {code = 1}
	return youtube_close_exit(local, code)
}

@(private = "file")
youtube_local_command :: proc(command: spec.Command) -> int {
	// Parse and check all standalone authority before opening any root.
	if !spec.command_valid(command) {return service_error("noko: youtube: invalid authority\n", 2)}
	row := spec.get(command.id)
	capacity := int(row.bounds.response)
	if row.effect == .Mutation {capacity = 2048}
	a := context.allocator
	out, err := make([]byte, capacity, a)
	if err != nil {return 1}
	defer delete(out, a)
	local: youtube.Local
	home := os.get_env("HOME", context.temp_allocator)
	deadline := time.tick_add(time.tick_now(), 120*time.Second)
	journal := row.effect == .Mutation || row.bounds.file != 0
	if !youtube.open_local(&local, home, deadline, &youtube_cancel, {}, false, journal,
	                       command.mode == .Plan || command.id == .Collect, a) {
		_ = youtube.close_local(&local)
		return service_error("noko: youtube: private store unavailable\n", 1)
	}
	return youtube_command_opened(&local, command, out)
}

@(private)
youtube_command_opened :: proc(local: ^youtube.Local, command: spec.Command, out: []byte) -> int {
	code, result := youtube.run(&local.host, command, out, context.allocator)
	if result.written != 0 {
		if help_write(string(out[:result.written])) != 0 ||
		   out[result.written-1] != '\n' && help_write("\n") != 0 {code = 1}
	} else if code != 0 {
		_ = service_error("noko: youtube: operation unavailable or refused\n", code)
	}
	return youtube_close_exit(local, code)
}

@(private)
youtube_close_exit :: proc(local: ^youtube.Local, code: int) -> int {
	if !youtube.close_local(local) && code == 0 {return 1}
	return code
}
