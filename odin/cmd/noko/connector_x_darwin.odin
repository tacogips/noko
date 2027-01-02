package main

import "core:mem"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../approot"
import auth "../../connectors/auth"
import sa "../../connectors/socialauth"
import soc "../../connectors/soceffects"
import "../../connectors/x"
import xs "../../connectors/x/spec"
import "../../connectors/transport"
import "../../pdfcli"

@(init, private = "file")
register_x_cli :: proc "contextless" () {
	connector_cli_add({xs.FAMILY, x_connector_help, x_connector_run})
}

@(private)
X_CLI_Host :: struct {
	credentials: auth.Store,
	account: sa.Env,
	effects: x.Environment,
	dir: posix.FD,
	key: soc.Digest,
}

@(private)
x_cli_active :: proc(_: rawptr) -> bool {return !transport.cancelled(&service_cancel)}

@(private)
x_cli_now :: proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())}

@(private)
x_cli_open :: proc(host: ^X_CLI_Host, timeout_ms: u32, origin: sa.Origin, credential: sa.Credential_Kind,
                   effects, create: bool, allocator: mem.Allocator, local_only := false, import_login := false, anchor := false) -> bool {
	host.dir = -1
	home := os.get_env("HOME", allocator)
	root_buf: [approot.MAX_PATH]u8
	root, located := approot.locate(home, .App, root_buf[:])
	if !located {return false}
	if !local_only && !x_cli_open_credentials(host, root, allocator, import_login) {return false}
	deadline := time.tick_add(time.tick_now(), time.Duration(timeout_ms) * time.Millisecond)
	host.account = {store = &host.credentials, owner = "local", catalog = x.account_catalog, scopes_allow = x.account_scopes_allow,
		now = x_cli_now, gate = {live = x_cli_active, active = x_cli_active, deadline = deadline}}
	host.effects = {account = &host.account, origin = origin, credential = credential,
		effects = {dir = -1, cancel = &service_cancel, deadline = deadline, live = x_cli_active, wall_seconds = x_cli_now}}
	if effects || local_only || import_login || anchor {
		dir, opened := approot.open(home, .App, false)
		if opened != .Ready {return false}
		host.dir = posix.FD(dir)
		host.effects.effects.dir = host.dir
		if effects {
			if !x.open_key(host.dir, create, &host.key) {return false}
			host.effects.effects.key = &host.key
		}
	}
	return true
}

@(private)
x_cli_open_credentials :: proc(host: ^X_CLI_Host, root: string, a: mem.Allocator, create: bool) -> bool {
	credentials, joined := strings.concatenate({root, "/credentials"}, a)
	if joined != nil {return false}
	status: auth.Status
	host.credentials, status = auth.open(credentials, create)
	return status == .Ok
}

@(private)
x_cli_close :: proc(host: ^X_CLI_Host) -> bool {
	auth.close(&host.credentials)
	closed := host.dir < 0 || posix.close(host.dir) == .OK
	mem.zero_explicit(&host.key, size_of(host.key))
	host.dir = -1
	return closed
}

@(private)
x_connector_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 3 || args[0] != "x" {return 0, false}
	if args[1] == "auth" {return help_write(x.Account_Help), true}
	if args[1] == "graphql" {return help_write(x.READER_HELP + x.WRITER_HELP + "\n"), true}
	if args[1] == "sdk-query" || args[1] == "stream" {return help_write(x.READER_HELP), true}
	if args[1] == "capabilities" && len(args) == 4 && args[2] == "list" {
		return help_write("capabilities list prints the native operation names\n"), true
	}
	if args[1] == "version" || args[1] == "--version" || args[1] == "-V" {return help_write("version prints the native X interface version\n"), true}
	if args[1] == "health" {
		return help_write("health validates X operation identities and the separate grant catalog locally.\n"), true
	}
	return 0, false
}

@(private)
x_connector_run :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != "x" {return 0, false}
	if len(args) == 2 {
		switch args[1] {
		case "version", "--version", "-V": return help_write("x native v1\n"), true
		case "health":
			if xs.table_valid() {return help_write("x local operation table valid\n"), true}
			return service_error("noko: x: invalid operation table\n", 1), true
		}
	}
	if len(args) == 3 && args[1] == "capabilities" && args[2] == "list" {
		for id in xs.ID {
			if xs.routable(id) && (!pdfcli.write_all(.Out, "noko.connector.x.") || !pdfcli.write_all(.Out, xs.get(id).name) || !pdfcli.write_all(.Out, "\n")) {return 1, true}
		}
		return 0, true
	}
	if len(args) > 1 && args[1] == "auth" {return x_connector_auth(args[2:]), true}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	allocator := mem.dynamic_arena_allocator(&scratch)
	limit, allowed := x.cli_input_limit(args[1:])
	if !allowed {return service_error("noko: x: invalid input route or grant\n", 2), true}
	posix.signal(.SIGINT, service_stop)
	posix.signal(.SIGTERM, service_stop)
	input: []u8
	if limit > 0 {
		allocated, err := make([]u8, limit+1, allocator)
		if err != nil {return 1, true}
		deadline := time.tick_add(time.tick_now(), 30*time.Second)
		n, ready := x.input_read(0, deadline, x_cli_active, allocated)
		if !ready || n > limit {return service_error("noko: x: bounded input required\n", 2), true}
		input = allocated[:n]
	}
	invocation, parsed := x.cli_parse(args[1:], input, allocator)
	if !parsed {
		if invocation.unsupported {return service_error("noko: x: UNSUPPORTED (10) GraphQL operation\n", 2), true}
		return service_error("noko: x: invalid operation, operands or grant\n", 2), true
	}
	command := invocation.command
	host: X_CLI_Host
	timeout := command.operands.timeout_ms if command.verb != .Status else 30000
	streaming := xs.get(command.id).effect == .Stream
	if streaming {timeout = 1000 * x.stream_duration(command)}
	if command.id == .collect {timeout = min(timeout, 30_000)}
	collection_status := command.id == .collect && command.verb == .Status
	opened := x_cli_open(&host, timeout, command.origin, command.credential,
		command.verb != .Read, command.verb == .Plan, allocator, x_cli_local(command) || collection_status,
		anchor = x_cli_local_input(command) || len(command.read_grants) != 0)
	if opened && collection_status {
		local, checked := x.collection_status_local(&host.effects, command)
		if !checked { _ = x_cli_close(&host); return service_error("noko: x: collection intent refused\n", 2), true }
		if !local {
			root_buf: [approot.MAX_PATH]u8
			home := os.get_env("HOME", allocator)
			root, located := approot.locate(home, .App, root_buf[:])
			opened = located && x_cli_open_credentials(&host, root, allocator, false)
		}
	}
	if !opened {
		_ = x_cli_close(&host)
		return service_error("noko: x: private account or journal unavailable\n", 1), true
	}
	if streaming {
		code, result := x.stream(&host.effects, command, nil, proc(_: rawptr, selected: string) -> bool {
			return pdfcli.write_all(.Out, selected) && pdfcli.write_all(.Out, "\n")
		}, context.allocator)
		if !x_cli_close(&host) {return 1, true}
		text: [128]u8
		if !pdfcli.write_all(.Err, fmt.bprintf(text[:], "noko: x stream ended with %v after %d events\n", result.reason, result.count)) {
			return 1, true
		}
		return code, true
	}
	out, err := make([]u8, xs.MAX_JSON_BYTES + 512, allocator)
	if err != nil {
		_ = x_cli_close(&host)
		return 1, true
	}
	code, result := 0, soc.Outcome{}
	if invocation.reader {
		code, result = x.reader_execute_invocation(&host.effects, invocation.reader_call, out, context.allocator)
	} else {
		code, result = x.execute(&host.effects, command, out, context.allocator)
	}
	if !x_cli_close(&host) {return service_error("noko: x: private journal close failed\n", 1), true}
	if result.written == 0 {return service_error("noko: x: operation did not complete\n", code), true}
	text := string(out[:result.written])
	if invocation.pretty && !invocation.reader {
		formatted, ok := x.cli_format(text, len(out), allocator)
		if !ok {return 1, true}
		text = formatted
	}
	if !pdfcli.write_all(.Out, text) ||
	   (text[len(text)-1] != '\n' && !pdfcli.write_all(.Out, "\n")) {return 1, true}
	return code, true
}

@(private)
x_connector_auth :: proc(args: []string) -> int {
	command, parsed := sa.parse_auth(.X, args)
	if !parsed {return service_error("noko: x: invalid account arguments\n", 2)}
	if command.verb == .Help {return help_write(x.Account_Help)}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	posix.signal(.SIGINT, service_stop)
	posix.signal(.SIGTERM, service_stop)
	host: X_CLI_Host
	importing := command.verb == .Login || command.verb == .Refresh
	allocator := mem.dynamic_arena_allocator(&scratch)
	if !x_cli_open(&host, 30000, .X, .Bearer, false, false, allocator, false, command.verb == .Login) {
		_ = x_cli_close(&host)
		return service_error("noko: x: private account unavailable\n", 1)
	}
	if importing && host.dir < 0 {
		home := os.get_env("HOME", allocator)
		dir, ready := approot.open(home, .App, false)
		if ready != .Ready { _ = x_cli_close(&host); return 1 }
		host.dir = posix.FD(dir)
	}
	out: [1024]u8
	code, n := x.account_auth_at(&host.account, args, host.dir, 0 if importing else -1, out[:], allocator)
	if !x_cli_close(&host) {return 1}
	if n != 0 && !pdfcli.write_all(.Out, string(out[:n])) {return 1}
	return code
}

@(private)
x_cli_local :: proc(cmd: x.Command) -> bool {
	if cmd.id == .digest {return true}
	if mode, ok := cmd.operands.local.mode.(xs.Collect_Input_Mode); ok {
		return cmd.id == .collect && mode.empty_lookup
	}
	return false
}

@(private)
x_cli_local_input :: proc(cmd: x.Command) -> bool {
	_, pinned := cmd.operands.local.source.(xs.File_Ref)
	return pinned
}
