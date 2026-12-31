#+build darwin
package webcli

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import lw "../localweb"
import wc "../webconfig"
import "../webhost"

@(private)
QUOTA_HELP :: `Usage: noko serve --profile SERVICE --profile-dir ROOT --graphql-quota-fd N [--host 127.0.0.1] [--port PORT]
       noko serve --help --quota

Mount only the subscriptionUsage query on authenticated loopback POST /graphql.
SERVICE selects the server partition. ROOT is the absolute quota catalog.
N is an inherited private read pipe carrying the explicit process grants for
subjects delegated to SERVICE. Port 0 asks the operating system for a free port.
This mode excludes all other option and environment resource grants.
`

// Installed before dispatch. The factory takes custody of fd on entry and
// returns an opened quota mount on success. webhost owns the mount thereafter.
Quota_Mount :: enum { Refused, Opened, Cleanup_Failed }
Quota_Factory :: #type proc(profile, profile_dir: string, fd: i32, allocator: mem.Allocator) -> (webhost.Graphql, Quota_Mount)

@(private)
quota_factory: Quota_Factory

graphql_quota_install :: proc "contextless" (factory: Quota_Factory) {
	quota_factory = factory
}

@(private)
quota_requested :: proc(tail: []string) -> bool {
	for arg in tail {
		flag, _, _ := strings.partition(arg, "=")
		if flag == "--graphql-quota-fd" || flag == "--quota" {return true}
	}
	return false
}

@(private)
Quota_Option :: enum { Profile, Root, Grant, Host, Port }

@(private)
parse_quota :: proc(tail: []string, defaults: Request) -> (Request, string) {
	request := defaults
	if len(tail) == 2 && tail[0] == "--help" && tail[1] == "--quota" {
		request.command, request.help = .Help, QUOTA_HELP
		return request, ""
	}
	seen: bit_set[Quota_Option]
	for i := 0; i < len(tail); i += 1 {
		flag, separator, value := strings.partition(tail[i], "=")
		option: Quota_Option
		switch flag {
		case "--profile": option = .Profile
		case "--profile-dir": option = .Root
		case "--graphql-quota-fd": option = .Grant
		case "--host": option = .Host
		case "--port": option = .Port
		case: return {}, "invalid quota serve option"
		}
		if option in seen {return {}, "duplicate quota serve option"}
		seen += {option}
		if separator == "" {
			i += 1
			if i >= len(tail) {return {}, "missing option value"}
			value = tail[i]
		}
		if len(value) == 0 || value[0] == '-' {return {}, "missing option value"}
		switch option {
		case .Profile:
			if !lw.profile_valid(value) {return {}, "invalid profile"}
			request.profile = value
		case .Root:
			if !wc.root_admitted(value) {return {}, "--profile-dir needs an absolute directory"}
			request.profile_dir = value
		case .Grant:
			fd, ok := parse_run_number(value)
			if !ok || fd < 3 || fd > u64(max(i32)) {return {}, "invalid quota grant descriptor"}
			request.quota_fd = i32(fd)
		case .Host:
			if value != lw.LOOPBACK_HOST {return {}, "only --host 127.0.0.1 is supported"}
		case .Port:
			port, ok := parse_port(value)
			if !ok {return {}, "invalid port"}
			request.port = port
		}
	}
	if !({.Profile, .Root, .Grant} <= seen) {
		return {}, "quota serve needs --profile, --profile-dir and --graphql-quota-fd"
	}
	return request, ""
}

@(private)
quota_environment_clear :: proc() -> bool {
	for name in ([?]cstring{
		"NOKO_WEB_INSTANCE_WRITES", "NOKO_WEB_INSTANCE_DEFINITION", "NOKO_WEB_INSTANCE_RUNS",
		"NOKO_WORKERS_PROFILE", "NOKO_WORKERS_WRITE_PROFILE", "NOKO_SETTINGS_PROFILE",
		"NOKO_SETTINGS_WRITE_PROFILE", "NOKO_DEVICE_AUTH_ROOT",
	}) {
		if posix.getenv(name) != nil {return false}
	}
	return true
}

@(private)
quota_help :: proc() -> int {
	since := time.tick_now()
	ops := fd_output_ops(&since)
	ops.budget = time.Second
	if write_bounded(ops, 1, transmute([]u8)string(QUOTA_HELP)) {return 0}
	_ = write_bounded(ops, 2, transmute([]u8)string("noko serve: error: writing the result failed\n"))
	return 1
}

@(private)
run_quota :: proc(home: string, request: Request) -> int {
	if quota_factory == nil {
		if posix.close(posix.FD(request.quota_fd)) != .OK {
			return report("cannot close the quota grant descriptor", 1)
		}
		return report("no quota query service is available", 1)
	}
	if !webhost.serve_stop_arm() {
		if posix.close(posix.FD(request.quota_fd)) != .OK {
			return report("cannot close the quota grant descriptor", 1)
		}
		return report("cannot initialize server cancellation", 1)
	}
	adapter, mounted := quota_factory(request.profile, request.profile_dir, request.quota_fd, context.allocator)
	switch mounted {
	case .Opened:
	case .Refused: return report("cannot mount the quota query service", 1)
	case .Cleanup_Failed: return report("cannot clean up the quota grant", 1)
	}
	// The catalog belongs solely to the quota adapter. In particular, the
	// ordinary configuration mount receives its empty default.
	return serve_exit(webhost.serve(home, request.profile, request.port, announce, graphql = adapter))
}
