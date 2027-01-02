// Darwin host of `noko storage container` and `noko setup container`. Decisions
// come from odin/containerops. See docs/migration/noko-legacy-container-ops.md.
package main

import cli "../../containercli"
import ops "../../containerops"
import reg "../../containerregistry"
import store "../../containerregistry/store"
import "core:c"
import "core:crypto/sha2"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

foreign import cops_libc "system:c"

// fsblkcnt_t is 32 bits wide on Darwin.
Cops_Statvfs :: struct {
	f_bsize, f_frsize:                                          u64,
	f_blocks, f_bfree, f_bavail, f_files, f_ffree, f_favail:   u32,
	f_fsid, f_flag, f_namemax:                                  u64,
}

@(default_calling_convention = "c")
foreign cops_libc {
	@(link_name = "statvfs")
	cops_statvfs :: proc(path: cstring, buf: ^Cops_Statvfs) -> i32 ---
}

COPS_STREAM_BYTES :: 1024 * 1024
COPS_OPENER :: "/usr/bin/open"
COPS_OPENER_SECONDS :: 120

Cops_Opener :: proc(program, url: string) -> bool

@(private = "file")
cops_write :: proc(fd: i32, text: string) -> bool {
	data := transmute([]u8)text
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(left))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

@(private = "file")
cops_env :: proc(name: string) -> (value: string, present: bool) {
	raw := posix.getenv(strings.clone_to_cstring(name, context.temp_allocator))
	if raw == nil {return "", false}
	return string(raw), true
}

@(private = "file")
cops_join :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

@(private = "file")
cops_cstring :: proc(text: string) -> cstring {
	return strings.clone_to_cstring(text, context.temp_allocator)
}

// Run argv with only HOME, PATH and XDG_RUNTIME_DIR. An empty reason means a
// normal exit 0 within the deadline with both streams inside their bound. The
// child group is killed and the child reaped on every failure.
cops_run :: proc(args: []string, timeout_seconds: u64) -> (out: string, reason: string) {
	argv := make([]cstring, len(args) + 1, context.temp_allocator)
	for arg, i in args {argv[i] = cops_cstring(arg)}
	envp: [4]cstring
	count := 0
	for name in ([?]string{"HOME", "PATH", "XDG_RUNTIME_DIR"}) {
		value, present := cops_env(name)
		if !present {continue}
		envp[count] = cops_cstring(cops_join(name, "=", value))
		count += 1
	}
	stdout_pipe, stderr_pipe: [2]posix.FD
	if posix.pipe(&stdout_pipe) != .OK {return "", "container command could not start"}
	if posix.pipe(&stderr_pipe) != .OK {
		posix.close(stdout_pipe[0])
		posix.close(stdout_pipe[1])
		return "", "container command could not start"
	}
	limit := time.Duration(clamp(timeout_seconds, 1, ops.TIMEOUT_MAX)) * time.Second
	started := time.tick_now()
	pid := posix.fork()
	if pid == 0 {
		// Only async signal safe calls from here.
		_ = posix.setpgid(0, 0)
		null := posix.open("/dev/null", {.RDWR})
		_ = posix.dup2(null, 0)
		_ = posix.dup2(stdout_pipe[1], 1)
		_ = posix.dup2(stderr_pipe[1], 2)
		for fd in 3 ..< 1024 {
			posix.close(posix.FD(fd))
		}
		_ = posix.execve(argv[0], raw_data(argv), raw_data(envp[:]))
		posix._exit(127)
	}
	posix.close(stdout_pipe[1])
	posix.close(stderr_pipe[1])
	defer {
		posix.close(stdout_pipe[0])
		posix.close(stderr_pipe[0])
	}
	if pid < 0 {return "", "container command could not start"}
	_ = posix.setpgid(pid, pid)

	captured := strings.builder_make(context.temp_allocator)
	fds := [2]posix.pollfd{{fd = stdout_pipe[0], events = {.IN}}, {fd = stderr_pipe[0], events = {.IN}}}
	seen: [2]int
	open_streams := 2
	buf: [4096]u8
	for reason == "" && open_streams > 0 {
		left := limit - time.tick_since(started)
		if left <= 0 {
			reason = "container command timed out"
			break
		}
		wait := c.int(min(time.duration_milliseconds(left), 100)) + 1
		if posix.poll(raw_data(fds[:]), 2, wait) <= 0 {continue}
		for &p, i in fds {
			if p.fd < 0 || p.revents == {} {continue}
			n := posix.read(p.fd, raw_data(buf[:]), len(buf))
			if n > 0 {
				seen[i] += int(n)
				if seen[i] > COPS_STREAM_BYTES {
					reason = "container command output is too large"
				} else if i == 0 {
					strings.write_bytes(&captured, buf[:int(n)])
				}
			} else if n == 0 {
				p.fd = -1
				open_streams -= 1
			} else if posix.errno() != .EINTR {
				reason = "container command failed"
			}
		}
	}
	status: i32
	for reason == "" {
		reaped := posix.waitpid(pid, &status, {.NOHANG})
		if reaped == pid {
			if posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0 {
				return strings.to_string(captured), ""
			}
			_ = posix.kill(posix.pid_t(-i32(pid)), .SIGKILL)
			return "", "container command failed"
		}
		if reaped < 0 && posix.errno() != .EINTR {
			reason = "container command failed"
		} else if time.tick_since(started) >= limit {
			reason = "container command timed out"
		} else {
			time.sleep(2 * time.Millisecond)
		}
	}
	_ = posix.kill(posix.pid_t(-i32(pid)), .SIGKILL)
	_ = posix.kill(pid, .SIGKILL)
	_ = posix.waitpid(pid, &status, {})
	return "", reason
}

@(private = "file")
cops_available :: proc(path: string) -> (bytes: u64, ok: bool) {
	s: Cops_Statvfs
	if cops_statvfs(cops_cstring(path), &s) != 0 {return 0, false}
	blocks := u64(s.f_bavail)
	if s.f_frsize != 0 && blocks > max(u64) / s.f_frsize {return 0, false}
	return blocks * s.f_frsize, true
}

@(private = "file")
cops_measure :: proc(report: ^ops.Report, paths: []string, after_reclaim: bool) {
	for path in paths {
		if path == "" {continue}
		if bytes, ok := cops_available(path); ok {
			ops.observe_volume(report, path, bytes)
		} else {
			ops.observe_failure(report, "statvfs failed", after_reclaim)
		}
	}
}

// Project `.noko/config.toml` without following either link. A missing
// component is absent. Anything unusual fails.
@(private = "file")
cops_project_config :: proc(workspace: string) -> (data: string, ok: bool) {
	flags := posix.O_Flags{.DIRECTORY, .CLOEXEC, .NONBLOCK}
	top := posix.open(cops_cstring(workspace), flags)
	if top < 0 {return "", posix.errno() == .ENOENT}
	defer posix.close(top)
	dir := posix.openat(top, ".noko", flags + {.NOFOLLOW})
	if dir < 0 {return "", posix.errno() == .ENOENT}
	defer posix.close(dir)
	fd := posix.openat(dir, "config.toml", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return "", posix.errno() == .ENOENT}
	defer posix.close(fd)
	s: posix.stat_t
	if posix.fstat(fd, &s) != .OK || u32(transmute(posix._mode_t)s.st_mode) & 0o170000 != 0o100000 {return "", false}
	if s.st_size < 0 || i64(s.st_size) > cli.CONFIG_BYTES {return "", false}
	buf := make([]u8, int(s.st_size), context.temp_allocator)
	done := 0
	for done < len(buf) {
		left := len(buf) - done
		n := posix.read(fd, raw_data(buf[done:]), c.size_t(left))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return "", false}
		done += int(n)
	}
	return string(buf), true
}

// The file mode of a followed path, or zero.
@(private = "file")
cops_mode :: proc(path: string) -> u32 {
	s: posix.stat_t
	if posix.stat(cops_cstring(path), &s) != .OK {return 0}
	return u32(transmute(posix._mode_t)s.st_mode)
}

@(private = "file")
cops_executable :: proc(path: string) -> bool {
	mode := cops_mode(path)
	return mode & 0o170000 == 0o100000 && mode & 0o111 != 0
}

@(private = "file")
cops_find_runner :: proc(name: string) -> string {
	path, _ := cops_env("PATH")
	for entry in strings.split_iterator(&path, ":") {
		if !strings.has_prefix(entry, "/") {continue}
		candidate := cops_join(entry, "/", name)
		if cops_executable(candidate) {return candidate}
	}
	return ""
}

@(private = "file")
cops_sha256_hex :: proc(text: string) -> (encoded: [64]u8) {
	digest: [32]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)text)
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	for b, i in digest {
		encoded[2 * i] = hex[b >> 4]
		encoded[2 * i + 1] = hex[b & 15]
	}
	return
}

// The Docker host stored for a named context.
@(private = "file")
cops_context_host :: proc(name: string) -> (host: string, ok: bool) {
	directory, _ := cops_env("DOCKER_CONFIG")
	if directory == "" {
		home, _ := cops_env("HOME")
		directory = cops_join(home, "/.docker")
	}
	if !strings.has_prefix(directory, "/") {return "", false}
	digest := cops_sha256_hex(name)
	path := cops_join(directory, "/contexts/meta/", string(digest[:]), "/meta.json")
	fd := posix.open(cops_cstring(path), {.NONBLOCK, .CLOEXEC})
	if fd < 0 {return "", false}
	defer posix.close(fd)
	s: posix.stat_t
	if posix.fstat(fd, &s) != .OK || u32(transmute(posix._mode_t)s.st_mode) & 0o170000 != 0o100000 {return "", false}
	if s.st_size <= 0 || i64(s.st_size) > cli.CONTEXT_BYTES {return "", false}
	buf := make([]u8, int(s.st_size), context.temp_allocator)
	done := 0
	for done < len(buf) {
		left := len(buf) - done
		n := posix.read(fd, raw_data(buf[done:]), c.size_t(left))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return "", false}
		done += int(n)
	}
	stored, _, named := ops.json_string_at(string(buf), "Name")
	if !named || stored != name {return "", false}
	value, _, found := ops.json_string_at(string(buf), "Endpoints", "docker", "Host")
	return value, found
}

// The local endpoint of a Docker or Podman target. An empty endpoint with an
// empty refusal means Podman without CONTAINER_HOST.
@(private = "file")
cops_endpoint :: proc(runtime: reg.Runtime) -> (endpoint: string, refusal: string) {
	value, _ := cops_env("DOCKER_HOST" if runtime == .Docker else "CONTAINER_HOST")
	if value == "" {
		if runtime != .Docker {return "", ""}
		name, _ := cops_env("DOCKER_CONTEXT")
		if name == "" || name == "default" {return cli.DOCKER_ENDPOINT, ""}
		host, ok := cops_context_host(name)
		if !ok {return "", cli.CONTEXT_MESSAGE}
		value = host
	}
	if !cli.valid_endpoint(value) {return "", cli.ENDPOINT_MESSAGE}
	return value, ""
}

Cops_Engine :: struct {
	runtime:  reg.Runtime,
	runner:   string,
	endpoint: string,
}

@(private = "file")
cops_call :: proc(engine: Cops_Engine, timeout: u64, words: ..string) -> (out: string, reason: string) {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, engine.runner)
	if engine.endpoint != "" {
		append(&args, "--host" if engine.runtime == .Docker else "--url", engine.endpoint)
	}
	append(&args, ..words)
	return cops_run(args[:], timeout)
}

// The data directory of the engine. A macOS engine keeps its data inside a
// virtual machine below HOME, so an absent VM path measures HOME.
@(private = "file")
cops_engine_volume :: proc(engine: Cops_Engine, home: string, timeout: u64) -> (path: string, reason: string) {
	out, failure := cops_call(engine, timeout, "info", "--format", "json")
	if failure != "" {return "", failure}
	value: string
	valid, found: bool
	if engine.runtime == .Docker {
		value, valid, found = ops.json_string_at(out, "DockerRootDir")
	} else {
		value, valid, found = ops.json_string_at(out, "store", "graphRoot")
		if valid && !found {value, valid, found = ops.json_string_at(out, "store", "graphroot")}
	}
	if !valid {return "", "invalid runtime info response"}
	if !found {return "", "runtime data volume unavailable"}
	if !strings.has_prefix(value, "/") {return "", "runtime data volume is not absolute"}
	if cops_mode(value) == 0 {return home, ""}
	return value, ""
}

@(private = "file")
cops_fail :: proc(message: string) -> int {
	_ = cops_write(2, cops_join("noko: error: ", message, "\n"))
	return 1
}

@(private = "file")
cops_policy :: proc(user, project: string) -> (policy: ops.Policy, message: string) {
	policy = ops.policy_default()
	if !ops.policy_apply_toml(&policy, user) || !ops.policy_apply_toml(&policy, project) {
		return {}, ops.CONFIG_MESSAGE
	}
	names := [ops.Policy_Key]string {
		.Minimum_Free       = ops.ENV_MINIMUM,
		.Build_Cache_Budget = ops.ENV_BUDGET,
		.Command_Timeout    = ops.ENV_TIMEOUT,
	}
	for name, key in names {
		value, present := cops_env(name)
		if present && !ops.policy_apply_env(&policy, key, value) {
			return {}, cops_join("invalid ", name)
		}
	}
	return policy, ""
}

@(private = "file")
cops_workspace :: proc(requested: string) -> (string, bool) {
	if strings.has_prefix(requested, "/") {return requested, true}
	buf: [4096]u8
	if posix.getcwd(raw_data(buf[:]), len(buf)) == nil {return "", false}
	cwd := strings.clone(string(cstring(raw_data(buf[:]))), context.temp_allocator)
	if requested == "" {return cwd, true}
	return cops_join(cwd, "/", requested), true
}

container_storage_main :: proc(args: []string) -> int {
	context.allocator = context.temp_allocator
	cmd, usage := ops.parse_storage(args)
	if usage != "" {
		_ = cops_write(2, cops_join(usage, "\n"))
		return 2
	}
	if cmd.help {
		return 0 if cops_write(1, ops.STORAGE_USAGE) else cops_fail("writing the result failed")
	}
	home, _ := cops_env("HOME")
	if !strings.has_prefix(home, "/") {return cops_fail("HOME must be an absolute path")}
	root := cops_join(home, "/.noko")
	user, _, user_err := store.read_root_file(root, "config.toml", cli.CONFIG_BYTES, context.temp_allocator)
	if user_err != .None {return cops_fail(ops.CONFIG_MESSAGE)}
	workspace, located := cops_workspace(cmd.working_dir)
	if !located {return cops_fail("the working directory is unavailable")}
	project, project_ok := cops_project_config(workspace)
	if !project_ok {return cops_fail(ops.CONFIG_MESSAGE)}
	policy, policy_message := cops_policy(string(user), project)
	if policy_message != "" {return cops_fail(policy_message)}

	snapshot: reg.Snapshot
	reg.snapshot_init(&snapshot, context.temp_allocator)
	if store.load(root, &snapshot) != .None {return cops_fail("the container registry is unavailable")}
	overrides, overrides_ok := cli.parse_overrides(string(user))
	if !overrides_ok {return cops_fail(ops.CONFIG_MESSAGE)}
	target, resolution := reg.resolve(&snapshot, "", false, overrides)

	report: ops.Report
	ops.report_init(&report, policy, context.temp_allocator)
	timeout := policy.command_timeout_seconds
	state := ops.Engine.None
	engine: Cops_Engine
	volume, volume_reason: string
	#partial switch resolution {
	case .Ok:
		report.runtime = target.runtime
		engine.runtime = target.runtime
		refusal: string
		engine.endpoint, refusal = cops_endpoint(target.runtime)
		engine.runner = target.runner_path
		if engine.runner == "" {engine.runner = cops_find_runner(reg.runtime_name(target.runtime))}
		if refusal == "" && (engine.runner == "" || !cops_executable(engine.runner)) {
			refusal = cli.UNAVAILABLE_RUNNER
		}
		if refusal != "" {
			state = .Unreachable
			volume_reason = refusal
		} else {
			state = .Admitted
			volume, volume_reason = cops_engine_volume(engine, home, timeout)
		}
		cops_measure(&report, {volume, workspace}, false)
		if volume_reason != "" {ops.observe_no_engine_volume(&report, volume_reason)}
	case .No_Default:
		ops.add_diagnostic(&report, "no container runtime found")
		cops_measure(&report, {workspace}, false)
	case .Apple_Not_Admitted:
		state = .Apple_Not_Admitted
		report.runtime = reg.Runtime.Apple_Container
		ops.add_diagnostic(&report, reg.resolution_text(resolution))
		cops_measure(&report, {workspace}, false)
	case:
		return cops_fail(reg.resolution_text(resolution))
	}

	if state == .Admitted {
		out, failure := cops_call(engine, timeout, "system", "df", "--format", "json")
		if failure != "" {
			ops.add_diagnostic(&report, "container usage unavailable: ", failure)
		} else if usage_json, ok := ops.canonical_json(out, context.temp_allocator); ok {
			report.usage = usage_json
		} else {
			ops.add_diagnostic(&report, "invalid container usage response")
		}
	}

	keep := ops.effective_budget(cmd.keep, policy.build_cache_budget_mib)
	decision := ops.decide_reclaim(cmd.reclaim, state, keep, .Not_Run)
	if decision == .Probe {
		help, failure := cops_call(engine, timeout, "builder", "prune", "--help")
		probe := ops.Probe.Unsupported
		if failure == "" && ops.help_advertises_keep_storage(help) {probe = .Supported}
		decision = ops.decide_reclaim(cmd.reclaim, state, keep, probe)
	}
	succeeded := false
	if decision == .Prune {
		amount: [24]u8
		size := cops_join(strconv.write_uint(amount[:], keep.?, 10), "MiB")
		_, failure := cops_call(engine, timeout, "builder", "prune", "--force", "--keep-storage", size)
		succeeded = failure == ""
		report.reclaim = succeeded
		ops.begin_recheck(&report)
		cops_measure(&report, {volume, workspace}, true)
		if volume_reason != "" {ops.observe_no_engine_volume(&report, volume_reason)}
		if !succeeded {ops.add_diagnostic(&report, "reclaim failed: ", failure)}
	} else if message := ops.reclaim_diagnostic(decision); message != "" {
		ops.add_diagnostic(&report, message)
	}

	output := ops.render_text(&report) if cmd.text else ops.render_json(&report)
	if !cops_write(1, output) {return cops_fail("writing the result failed")}
	return ops.exit_code(report.status, cmd.reclaim, succeeded)
}

@(private = "file")
cops_open_installer :: proc(program, url: string) -> bool {
	_, reason := cops_run({program, url}, COPS_OPENER_SECONDS)
	return reason == ""
}

// open is the only effect. Tests pass a recording one.
container_setup_run :: proc(args: []string, out_fd, err_fd: i32, open: Cops_Opener) -> int {
	cmd, usage := ops.parse_setup(args)
	if usage != "" {
		_ = cops_write(err_fd, cops_join(usage, "\n", ops.SETUP_USAGE))
		return 2
	}
	action := ops.decide_setup(cmd.modes)
	// The host file is Darwin only.
	platform := ops.Platform.Darwin
	opened := false
	output := ""
	switch {
	case cmd.help:
		output, action = ops.SETUP_USAGE, .Render_Plan
	case action == .Conflict:
		_ = cops_write(err_fd, cops_join(ops.CONFLICT_MESSAGE, "\n", ops.SETUP_USAGE))
	case action == .Refuse_No_Pinned_Installer:
		_ = cops_write(err_fd, cops_join(ops.YES_MESSAGE, "\n"))
	case action == .Launch_Opener:
		opened = open(COPS_OPENER, ops.installer_url(platform))
		if !opened {_ = cops_write(err_fd, cops_join(ops.OPEN_MESSAGE, "\n"))}
	case ops.setup_renders_json(action, cmd.json):
		output = ops.setup_json(platform, context.temp_allocator)
	case:
		output = ops.setup_script(platform, context.temp_allocator)
	}
	if output != "" && !cops_write(out_fd, output) {
		_ = cops_write(err_fd, "noko: error: writing the result failed\n")
		return 1
	}
	return ops.setup_exit(action, opened)
}

container_setup_main :: proc(args: []string) -> int {
	return container_setup_run(args, 1, 2, cops_open_installer)
}
