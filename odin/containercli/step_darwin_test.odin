#+test
#+build darwin
package containercli

// Selection of a container step against a private HOME. The environment is
// process wide, so this package's tests run on one thread.

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import reg "../containerregistry"
import store "../containerregistry/store"

@(private = "file")
NAMES := [?]cstring{"HOME", "PATH", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG"}

@(private = "file")
Saved :: struct {values: [5]string, present: [5]bool}

@(private = "file")
save_environment :: proc() -> (s: Saved) {
	for name, i in NAMES {
		value := posix.getenv(name)
		if value == nil {continue}
		s.values[i] = strings.clone(string(value), context.temp_allocator)
		s.present[i] = true
	}
	return
}

@(private = "file")
restore_environment :: proc(s: Saved) {
	saved := s
	for name, i in NAMES {
		if saved.present[i] {
			posix.setenv(name, strings.clone_to_cstring(saved.values[i], context.temp_allocator), true)
		} else {
			posix.unsetenv(name)
		}
	}
}

@(private = "file")
c :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
join :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

// A fresh real directory below TMPDIR.
@(private = "file")
fresh :: proc(t: ^testing.T) -> string {
	tmp := posix.getenv("TMPDIR")
	if tmp == nil {testing.fail_now(t, "TMPDIR must name a private run directory")}
	real: [posix.PATH_MAX + 1]u8
	if posix.realpath(tmp, raw_data(real[:])) == nil {testing.fail_now(t, "TMPDIR does not resolve")}
	template: [posix.PATH_MAX + 64]u8
	n := copy(template[:], string(cstring(raw_data(real[:]))))
	n += copy(template[n:], "/step-XXXXXX")
	if posix.mkdtemp(raw_data(template[:])) == nil {testing.fail_now(t, "cannot create fixture")}
	return strings.clone(string(template[:n]), context.temp_allocator)
}

@(private = "file")
write_file :: proc(t: ^testing.T, path, text: string, mode: u16) {
	_ = posix.unlink(c(path))
	fd := posix.open(c(path), {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)mode)
	if fd < 0 {testing.fail_now(t, "cannot create a fixture file")}
	defer posix.close(fd)
	data := transmute([]u8)text
	testing.expect(t, posix.write(fd, raw_data(data), len(data)) == len(data))
	testing.expect(t, posix.fchmod(fd, transmute(posix.mode_t)mode) == .OK)
}

@(private = "file")
commit :: proc(t: ^testing.T, root: string, change: reg.Change) {
	status, err := store.commit(root, change)
	testing.expectf(t, status == .Ok && err == .None, "registry change failed: %v %v", status, err)
}

@(private = "file")
expect_target :: proc(t: ^testing.T, want: Step_Select, runner, image: string, loc := #caller_location) {
	target, reason := step_target(want, context.allocator)
	defer step_target_destroy(&target, context.allocator)
	testing.expect_value(t, reason, Step_Reason.None, loc = loc)
	testing.expect_value(t, target.runner, runner, loc = loc)
	testing.expect_value(t, target.image, image, loc = loc)
}

@(private = "file")
expect_reason :: proc(t: ^testing.T, want: Step_Select, reason: Step_Reason, loc := #caller_location) {
	target, got := step_target(want, context.allocator)
	defer step_target_destroy(&target, context.allocator)
	testing.expect_value(t, got, reason, loc = loc)
	testing.expect_value(t, target, Step_Target{}, loc = loc)
}

@(private = "file")
refusing :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	#partial switch mode {
	case .Free, .Free_All: return nil, nil
	}
	return nil, .Out_Of_Memory
}

@(test)
step_target_covers_every_selection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := save_environment()
	defer restore_environment(saved)
	home := fresh(t)
	root := join(home, "/.noko")
	bin := join(home, "/bin")
	testing.expect(t, posix.mkdir(c(bin), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	docker := join(bin, "/docker")
	write_file(t, docker, "#!/bin/sh\nexit 1\n", 0o700)
	posix.setenv("HOME", c(home), true)
	posix.setenv("PATH", c(bin), true)

	expect_reason(t, {}, .No_Default)
	expect_reason(t, {profile = "tools"}, .Profile_Unavailable)
	commit(t, root, reg.Register{name = "tools", target = {runtime = .Docker, image = "tools:1"}})
	expect_reason(t, {}, .No_Default)
	commit(t, root, reg.Select_Profile{name = "tools"})
	expect_target(t, {}, docker, "tools:1")
	expect_target(t, {profile = "tools"}, docker, "tools:1")
	expect_target(t, {profile = "tools", image = "other:3"}, docker, "other:3")
	expect_target(t, {runtime = "docker", image = "direct:4"}, docker, "direct:4")

	// The host configuration overrides the default only.
	config := join(root, "/config.toml")
	write_file(t, config, "[sandbox.default_container]\nimage = \"over:2\"\n", 0o600)
	expect_target(t, {}, docker, "over:2")
	expect_target(t, {profile = "tools"}, docker, "tools:1")
	write_file(t, config, "[sandbox.default_container]\nimage = 2\n", 0o600)
	expect_reason(t, {}, .Invalid_Config)
	_ = posix.unlink(c(config))

	// A recorded runner is used as it is, and must exist.
	recorded := join(home, "/engine")
	write_file(t, recorded, "#!/bin/sh\nexit 1\n", 0o700)
	commit(t, root, reg.Register{name = "own", target = {runtime = .Docker, image = "own:1", runner_path = recorded}})
	expect_target(t, {profile = "own"}, recorded, "own:1")
	_ = posix.unlink(c(recorded))
	expect_reason(t, {profile = "own"}, .Runner_Missing)

	commit(t, root, reg.Register{name = "pod", target = {runtime = .Podman, image = "p:1"}})
	commit(t, root, reg.Register{name = "apple", target = {runtime = .Apple_Container, image = "a:1"}})
	expect_reason(t, {profile = "pod"}, .Podman_Unsupported)
	expect_reason(t, {profile = "apple"}, .Apple_Unsupported)
	expect_reason(t, {runtime = "podman", image = "x"}, .Podman_Unsupported)
	expect_reason(t, {runtime = "apple-container", image = "x"}, .Apple_Unsupported)

	// The strings are the caller's: a failed allocation gives nothing.
	target, reason := step_target({runtime = "docker", image = "x"}, {procedure = refusing})
	testing.expect(t, reason == .Out_Of_Memory && target == {})

	posix.setenv("PATH", c(home), true)
	expect_reason(t, {runtime = "docker", image = "x"}, .Runner_Missing)
	posix.setenv("PATH", c(bin), true)

	// An explicit runtime and image reads no registry.
	write_file(t, join(root, "/containers.toml"), "not a registry", 0o600)
	expect_reason(t, {profile = "tools"}, .Registry_Unreadable)
	expect_target(t, {runtime = "docker", image = "direct:4"}, docker, "direct:4")
}

@(test)
step_endpoint_refuses_remote_engines :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := save_environment()
	defer restore_environment(saved)
	home := fresh(t)
	posix.setenv("HOME", c(home), true)
	posix.setenv("DOCKER_CONFIG", c(home), true)
	posix.unsetenv("DOCKER_HOST")
	posix.unsetenv("DOCKER_CONTEXT")

	found, reason := step_endpoint(context.allocator)
	testing.expect(t, reason == .None && found == "unix:///var/run/docker.sock")
	delete(found)
	posix.setenv("DOCKER_HOST", "unix:///private/other.sock", true)
	found, reason = step_endpoint(context.allocator)
	testing.expect(t, reason == .None && found == "unix:///private/other.sock")
	delete(found)

	long := join("unix:///", strings.repeat("a", 1024, context.temp_allocator))
	for bad in ([]string{"tcp://127.0.0.1:2375", "ssh://host", "unix://relative", long}) {
		posix.setenv("DOCKER_HOST", c(bad), true)
		refused, why := step_endpoint(context.allocator)
		testing.expectf(t, why == .Endpoint_Refused && refused == "", "%s was admitted", bad)
	}
	posix.unsetenv("DOCKER_HOST")
	posix.setenv("DOCKER_CONTEXT", "absent", true)
	_, reason = step_endpoint(context.allocator)
	testing.expect_value(t, reason, Step_Reason.Endpoint_Refused)
}
