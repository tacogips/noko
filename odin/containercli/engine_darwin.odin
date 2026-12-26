#+build darwin
package containercli

// Local engine selection, runner lookup and the one bounded availability check
// `image inspect IMAGE`. Nothing here runs, pulls or starts a container.

import "base:runtime"
import libc "core:c"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode"
import "../childfds"
import reg "../containerregistry"

DOCKER_ENDPOINT :: "unix:///var/run/docker.sock"
PROBE_STREAM_BYTES :: 65536
PROBE_DEADLINE :: 5 * time.Second
CONTEXT_BYTES :: 64 * 1024

ENDPOINT_MESSAGE :: "container engine selection must name a local socket as unix:///absolute/path; remote engines are not supported"
CONTEXT_MESSAGE :: "DOCKER_CONTEXT does not name a readable local Docker context"

@(private)
environment :: proc(name: cstring) -> string {
	value := posix.getenv(name)
	return string(value) if value != nil else ""
}

valid_endpoint :: proc(endpoint: string) -> bool {
	if !strings.has_prefix(endpoint, "unix://") {return false}
	path := endpoint[len("unix://"):]
	if len(path) == 0 || len(path) > 4095 || path[0] != '/' {return false}
	for r in path {
		if unicode.is_space(r) || unicode.is_control(r) {return false}
	}
	return true
}

@(private)
regular_file :: proc(path: string, executable: bool) -> bool {
	c, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return false}
	s: posix.stat_t
	if posix.stat(c, &s) != .OK {return false}
	mode := u32(transmute(posix._mode_t)s.st_mode)
	return mode & 0o170000 == 0o100000 && (!executable || mode & 0o111 != 0)
}

// The Docker host stored for a named context. The result is temporary.
@(private)
context_host :: proc(name: string) -> (host: string, ok: bool) {
	directory := environment("DOCKER_CONFIG")
	if directory == "" {
		home := environment("HOME")
		if home == "" {return "", false}
		directory = strings.concatenate({home, "/.docker"}, context.temp_allocator)
	}
	if !strings.has_prefix(directory, "/") {return "", false}
	digest: [32]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)name)
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	encoded: [64]u8
	for b, i in digest {
		encoded[2 * i] = hex[b >> 4]
		encoded[2 * i + 1] = hex[b & 15]
	}
	path := strings.concatenate({directory, "/contexts/meta/", string(encoded[:]), "/meta.json"}, context.temp_allocator)
	c := strings.clone_to_cstring(path, context.temp_allocator)
	// Nonblocking so that a FIFO at this name cannot stall the command.
	fd := posix.open(c, {.NONBLOCK, .CLOEXEC})
	if fd < 0 {return "", false}
	defer posix.close(fd)
	s: posix.stat_t
	if posix.fstat(fd, &s) != .OK || u32(transmute(posix._mode_t)s.st_mode) & 0o170000 != 0o100000 {return "", false}
	if s.st_size <= 0 || i64(s.st_size) > CONTEXT_BYTES {return "", false}
	data := make([]u8, int(s.st_size), context.temp_allocator)
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := posix.read(fd, raw_data(data[done:]), libc.size_t(left))
		if n <= 0 {return "", false}
		done += int(n)
	}
	value, err := json.parse(data, json.DEFAULT_SPECIFICATION, false, context.temp_allocator)
	if err != .None {return "", false}
	top := value.(json.Object) or_return
	stored := top["Name"].(json.String) or_return
	if string(stored) != name {return "", false}
	endpoints := top["Endpoints"].(json.Object) or_return
	docker := endpoints["docker"].(json.Object) or_return
	text := docker["Host"].(json.String) or_return
	return string(text), true
}

// The admitted endpoint of one runtime. present is false for Podman without
// CONTAINER_HOST. A non-empty message refuses the selection.
@(private)
engine_endpoint :: proc(runtime: reg.Runtime) -> (endpoint: string, present: bool, message: string) {
	variable: cstring = "DOCKER_HOST" if runtime == .Docker else "CONTAINER_HOST"
	value := environment(variable)
	if value == "" {
		if runtime != .Docker {return "", false, ""}
		name := environment("DOCKER_CONTEXT")
		if name == "" || name == "default" {return DOCKER_ENDPOINT, true, ""}
		host, ok := context_host(name)
		if !ok {return "", false, CONTEXT_MESSAGE}
		value = host
	}
	if !valid_endpoint(value) {return "", false, ENDPOINT_MESSAGE}
	return value, true, ""
}

// The first absolute PATH entry holding a regular file of that name.
@(private)
find_runner :: proc(name: string) -> (path: string, ok: bool) {
	rest := environment("PATH")
	for len(rest) > 0 {
		entry := rest
		if at := strings.index_byte(rest, ':'); at >= 0 {
			entry = rest[:at]
			rest = rest[at + 1:]
		} else {
			rest = ""
		}
		if !strings.has_prefix(entry, "/") {continue}
		candidate := strings.concatenate({entry, "/", name}, context.temp_allocator)
		if regular_file(candidate, false) {return candidate, true}
	}
	return "", false
}

// Where the leader of the probe group stands. Looking does not reap it, so the
// group number stays this probe's until the reap.
@(private)
Leader :: enum u8 {
	Lost, // it is no longer a child of this process: nothing may be signalled
	Running,
	Succeeded,
	Failed,
}

// The look, the kill and the reap of the probe's leader, which a test scripts.
@(private)
Probe_Ops :: struct {
	data: rawptr, // lifetime: owned by the caller of probe for the call
	look: proc(data: rawptr, pid: posix.pid_t) -> Leader,
	kill: proc(data: rawptr, pid: posix.pid_t), // the whole group
	reap: proc(data: rawptr, pid: posix.pid_t) -> bool,
	// Test only. Stands in for the closing of inherited descriptors in the child.
	close:      childfds.Close,
	close_data: rawptr, // lifetime: owned by the caller of probe for the call
}

@(private)
os_look :: proc(_: rawptr, pid: posix.pid_t) -> Leader {
	info: posix.siginfo_t
	if posix.waitid(.P_PID, posix.id_t(pid), &info, {.EXITED, .NOHANG, .NOWAIT}) != 0 {
		return .Running if posix.errno() == .EINTR else .Lost
	}
	if info.si_pid != pid {return .Running}
	return .Succeeded if info.si_code.chld == .EXITED && info.si_status == 0 else .Failed
}

@(private)
os_kill_group :: proc(_: rawptr, pid: posix.pid_t) {
	_ = posix.kill(posix.pid_t(-i32(pid)), .SIGKILL)
	_ = posix.kill(pid, .SIGKILL)
}

@(private)
os_reap :: proc(_: rawptr, pid: posix.pid_t) -> bool {
	status: i32
	for {
		got := posix.waitpid(pid, &status, {})
		if got == pid {return true}
		if got >= 0 || posix.errno() != .EINTR {return false}
	}
}

@(private)
OS_PROBE :: Probe_Ops{look = os_look, kill = os_kill_group, reap = os_reap}

// The words of one probe, built and checked before anything is opened.
// lifetime: the slice and every string live in the allocator of probe_words,
// which outlives the fork.
@(private)
Probe_Words :: struct {
	argv: []cstring, // ends in nil
	envp: [4]cstring, // ends in nil
}

// The parts joined and terminated, or nothing: a lost, cut or NUL-bearing word
// would otherwise end the vector early.
@(private)
probe_word :: proc(memory: runtime.Allocator, parts: ..string) -> (cstring, bool) {
	size := 1
	for part in parts {
		if strings.index_byte(part, 0) >= 0 {return nil, false}
		size += len(part)
	}
	text, error := make([]u8, size, memory)
	if error != nil || len(text) != size {return nil, false}
	at := 0
	for part in parts {at += copy(text[at:], part)}
	return cstring(raw_data(text)), true
}

// The arguments and only HOME, PATH and XDG_RUNTIME_DIR of the environment.
@(private)
probe_words :: proc(args: []string, memory: runtime.Allocator) -> (out: Probe_Words, ok: bool) {
	argv, error := make([]cstring, len(args) + 1, memory)
	if error != nil || len(argv) != len(args) + 1 {return}
	for arg, i in args {argv[i] = probe_word(memory, arg) or_return}
	built := Probe_Words{argv = argv}
	names := [?]cstring{"HOME", "PATH", "XDG_RUNTIME_DIR"}
	keys := [?]string{"HOME=", "PATH=", "XDG_RUNTIME_DIR="}
	count := 0
	for name, i in names {
		value := posix.getenv(name)
		if value == nil {continue}
		built.envp[count] = probe_word(memory, keys[i], string(value)) or_return
		count += 1
	}
	return built, true
}

// Run argv with only HOME, PATH and XDG_RUNTIME_DIR. True only for a normal
// exit 0 within the deadline with both streams inside their bound. The child
// group is killed and the child reaped on every failure.
@(private)
probe :: proc(
	args: []string,
	ops := OS_PROBE,
	deadline := PROBE_DEADLINE,
	memory := context.temp_allocator,
) -> bool {
	words, ready := probe_words(args, memory)
	if !ready {return false}
	out, errs: [2]posix.FD
	if posix.pipe(&out) != .OK {return false}
	if posix.pipe(&errs) != .OK {
		posix.close(out[0])
		posix.close(out[1])
		return false
	}
	started := time.tick_now()
	pid := posix.fork()
	if pid == 0 {
		// Only async signal safe calls from here.
		_ = posix.setpgid(0, 0)
		null := posix.open("/dev/null", {.RDWR})
		if posix.dup2(null, 0) != 0 || posix.dup2(out[1], 1) != 1 || posix.dup2(errs[1], 2) != 2 {posix._exit(127)}
		if !childfds.close_inherited(ops.close, ops.close_data) {posix._exit(127)}
		_ = posix.execve(words.argv[0], raw_data(words.argv), raw_data(words.envp[:]))
		posix._exit(127)
	}
	posix.close(out[1])
	posix.close(errs[1])
	defer {
		posix.close(out[0])
		posix.close(errs[0])
	}
	if pid < 0 {return false}
	_ = posix.setpgid(pid, pid)

	fds := [2]posix.pollfd{{fd = out[0], events = {.IN}}, {fd = errs[0], events = {.IN}}}
	seen: [2]int
	open_streams := 2
	healthy := true
	buf: [4096]u8
	for healthy && open_streams > 0 {
		left := deadline - time.tick_since(started)
		if left <= 0 {
			healthy = false
			break
		}
		wait := libc.int(min(time.duration_milliseconds(left), 100)) + 1
		if posix.poll(raw_data(fds[:]), 2, wait) <= 0 {continue}
		for &p, i in fds {
			if p.fd < 0 || p.revents == {} {continue}
			n := posix.read(p.fd, raw_data(buf[:]), len(buf))
			if n > 0 {
				seen[i] += int(n)
				if seen[i] > PROBE_STREAM_BYTES {healthy = false}
			} else {
				if n < 0 {healthy = false}
				p.fd = -1
				open_streams -= 1
			}
		}
	}
	for healthy {
		switch ops.look(ops.data, pid) {
		case .Succeeded: return ops.reap(ops.data, pid)
		case .Lost: return false
		case .Failed: healthy = false
		case .Running:
			if time.tick_since(started) >= deadline {
				healthy = false
			} else {
				time.sleep(2 * time.Millisecond)
			}
		}
	}
	// The unreaped leader still holds the group number, so only members of this
	// probe are signalled. A lost child is left alone.
	if ops.look(ops.data, pid) == .Lost {return false}
	ops.kill(ops.data, pid)
	_ = ops.reap(ops.data, pid)
	return false
}

// Admit the engine and runner of a decided target, then inspect its image once.
// The returned runner_path is temporary. Replay calls this production check.
check_availability :: proc(target: reg.Target) -> (resolved: reg.Target, message: string) {
	resolved = target
	endpoint, present, refusal := engine_endpoint(target.runtime)
	if refusal != "" {return {}, refusal}
	if target.runner_path == "" {
		path, ok := find_runner(reg.runtime_name(target.runtime))
		if !ok || !reg.valid_path(path) {return {}, UNAVAILABLE_RUNNER}
		resolved.runner_path = path
	}
	if !regular_file(resolved.runner_path, true) {return {}, UNAVAILABLE_RUNNER}
	args: [8]string
	n := 0
	args[n] = resolved.runner_path
	n += 1
	if present {
		args[n] = "--host" if target.runtime == .Docker else "--url"
		args[n + 1] = endpoint
		n += 2
	}
	args[n] = "image"
	args[n + 1] = "inspect"
	args[n + 2] = target.image
	n += 3
	if !probe(args[:n]) {return {}, UNAVAILABLE_IMAGE}
	return resolved, ""
}

UNAVAILABLE_RUNNER :: "the selected container runtime or runner is unavailable"
UNAVAILABLE_IMAGE :: "the selected container image is unavailable in the chosen runtime"
