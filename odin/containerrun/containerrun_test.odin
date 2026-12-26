#+test
#+build darwin
package containerrun

import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import cr "../commandrun"

@(private = "file")
ENGINE :: Engine{runner = "/opt/engine/docker", endpoint = "unix:///private/fake.sock", config_dir = "/private/cfg"}

@(test)
run_arguments_are_exact :: proc(t: ^testing.T) {
	full := Launch{
		name = "noko-abc", label = "0000000000000007", image_id = "sha256:feed", cwd = "/src", workspace = "/workspace",
		args = []string{"wc", "-c", "a b"}, env_names = []string{"A", "B"}, cpus = 2, memory_mib = 256, pids = 64,
	}
	// Section 7.2, typed out.
	want := []string{
		"/bin/noko", "__container-client", "/private/cfg", "2", "A", "B", "/opt/engine/docker",
		"--host=unix:///private/fake.sock", "--config=/private/cfg", "run", "--rm", "--pull=never", "--read-only",
		"--privileged=false", "--cap-drop=ALL", "--security-opt=no-new-privileges",
		"--no-healthcheck", "--restart=no", "--log-driver=none", "--name=noko-abc", "--label=noko.run=0000000000000007",
		"--cpus=2", "--memory=256m", "--memory-swap=256m", "--pids-limit=64", "--env-file=/dev/fd/3",
		"--workdir=/src", "--entrypoint=wc", "--interactive", "--network=none",
		"--tmpfs=/tmp:rw,nosuid,nodev,mode=1777", "--tmpfs=/workspace:rw,nosuid,nodev,mode=1777",
		"--", "sha256:feed", "-c", "a b",
	}
	client: Client
	testing.expect(t, build_run(&client, "/bin/noko", ENGINE, full))
	testing.expectf(t, slice.equal(client.argv[:client.argc], want), "%v", client.argv[:client.argc])

	// No directory, no variables, and /tmp as workspace is mounted once.
	bare := Launch{
		name = "noko-abc", label = "0000000000000007", image_id = "sha256:feed", workspace = "/tmp",
		args = []string{"true"}, cpus = 1, memory_mib = 4096, pids = 512,
	}
	short := []string{
		"/bin/noko", "__container-client", "/private/cfg", "0", "/opt/engine/docker",
		"--host=unix:///private/fake.sock", "--config=/private/cfg", "run", "--rm", "--pull=never", "--read-only",
		"--privileged=false", "--cap-drop=ALL", "--security-opt=no-new-privileges",
		"--no-healthcheck", "--restart=no", "--log-driver=none", "--name=noko-abc", "--label=noko.run=0000000000000007",
		"--cpus=1", "--memory=4096m", "--memory-swap=4096m", "--pids-limit=512", "--env-file=/dev/fd/3",
		"--entrypoint=true", "--interactive", "--network=none", "--tmpfs=/tmp:rw,nosuid,nodev,mode=1777",
		"--", "sha256:feed",
	}
	testing.expect(t, build_run(&client, "/bin/noko", ENGINE, bare))
	testing.expectf(t, slice.equal(client.argv[:client.argc], short), "%v", client.argv[:client.argc])

	probe := []string{"/opt/engine/docker", "--host=unix:///private/fake.sock", "--config=/private/cfg"}
	testing.expect(t, build_info(&client, ENGINE))
	testing.expect(t, client.argc == 6 && slice.equal(client.argv[:3], probe) && client.argv[3] == "info" &&
		client.argv[4] == "--format" &&
		client.argv[5] == "{{.OSType}} {{.MemoryLimit}} {{.SwapLimit}} {{.CPUCfsQuota}} {{.PidsLimit}}\n{{.DockerRootDir}}")
	testing.expect(t, build_image(&client, ENGINE, "tools:1"))
	testing.expect(t, client.argc == 9 && slice.equal(client.argv[3:5], []string{"image", "inspect"}) &&
		client.argv[5] == "--format" && client.argv[7] == "--" && client.argv[8] == "tools:1" &&
		client.argv[6] == `{{.Id}} {{.Os}} {{with (index .Config "Volumes")}}{{len .}}{{else}}0{{end}}`)
	testing.expect(t, build_remove(&client, ENGINE, "noko-abc"))
	testing.expect(t, slice.equal(client.argv[3:client.argc], []string{"rm", "--force", "--volumes", "--", "noko-abc"}))
	testing.expect(t, build_list(&client, ENGINE, "noko-abc"))
	testing.expect(t, slice.equal(client.argv[3:client.argc], []string{"container", "ls", "--all", "--quiet", "--filter", "name=noko-abc"}))
}

@(test)
argument_bounds_refuse_and_never_cut :: proc(t: ^testing.T) {
	testing.expect_value(t, MAX_ARGV, cr.MAX_ARGS)
	args: [200]string
	names: [33]string
	for &a in args {a = "x"}
	for &n in names {n = "N"}
	launch := Launch{
		name = "noko-abc", label = "1", image_id = "sha256:feed", cwd = "/a", workspace = "/w",
		args = args[:64], env_names = names[:32], cpus = 4, memory_mib = 64, pids = 16,
	}
	client: Client
	testing.expect(t, build_run(&client, "/bin/noko", ENGINE, launch))
	testing.expect_value(t, client.argc, 36 + 91)
	testing.expect_value(t, client.argv[client.argc - 1], "x")

	many := launch
	many.env_names = names[:33]
	testing.expect(t, !build_run(&client, "/bin/noko", ENGINE, many))
	many = launch
	many.args = args[:200]
	testing.expect(t, !build_run(&client, "/bin/noko", ENGINE, many))
	many = launch
	many.args = nil
	testing.expect(t, !build_run(&client, "/bin/noko", ENGINE, many))
	long := strings.repeat("a", 9000, context.temp_allocator)
	defer free_all(context.temp_allocator)
	many = launch
	many.cwd = long
	testing.expect(t, !build_run(&client, "/bin/noko", ENGINE, many))
	testing.expect(t, !build_list(&client, ENGINE, long))
}

@(test)
names_are_the_first_half_of_the_digest :: proc(t: ^testing.T) {
	digest := [32]u8{0 = 0x01, 1 = 0xab, 15 = 0xff, 16 = 0x77}
	name: [NAME_BYTES]u8
	step_name(&name, digest)
	testing.expect_value(t, string(name[:]), "noko-01ab00000000000000000000000000ff")
}

@(test)
probe_answers_are_parsed_strictly :: proc(t: ^testing.T) {
	testing.expect(t, parse_info("linux true true true true\n/var/lib/docker\n"))
	for bad in ([]string{
		"", "linux true true true true\n", "linux true true true true\n\n", "linux true true true true\n/d",
		"linux true true true true\n/d\n\n", "linux true true true true\n/d\nmore\n", "linux true true true true\nd\n",
		"linux true true false true\n/d\n", "true linux true true true\n/d\n", "windows true true true true\n/d\n",
		"linux true true true true true\n/d\n",
	}) {
		testing.expectf(t, !parse_info(bad), "%q admitted", bad)
	}
	ID :: "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	testing.expect_value(t, len(ID), IMAGE_ID_BYTES)
	id, ok := parse_image(ID + " linux 0\n")
	testing.expect(t, ok && id == ID)
	for bad in ([]string{
		"", ID + " linux 0", ID + " linux 1\n", ID + " windows 0\n", ID + " linux 0\nx",
		ID[:70] + " linux 0\n", "sha512:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef linux 0\n",
		"sha256:0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef linux 0\n",
	}) {
		_, admitted := parse_image(bad)
		testing.expectf(t, !admitted, "%q admitted", bad)
	}
}

@(test)
settle_is_the_whole_table :: proc(t: ^testing.T) {
	ok := cr.End{kind = .Exited, code = 0}
	three := cr.End{kind = .Exited, code = 3}
	engine := cr.End{kind = .Exited, code = 125}
	signalled := cr.End{kind = .Signalled, code = 9}
	spawn := cr.End{kind = .Spawn_Failed, stage = .Exec, code = 2}
	timed := cr.End{kind = .Timed_Out, timeout_ms = 5}
	Row :: struct {status: cr.Run_Status, end: cr.End, removal: bool, removed, not_removed: Outcome}
	rows := [?]Row{
		{.Not_Launched, {}, false, .Not_Launched, .Not_Launched},
		{.Not_Launched, engine, false, .Not_Launched, .Not_Launched},
		{.Ended, ok, false, .Result, .Result},
		{.Ended, three, false, .Result, .Result},
		{.Ended, engine, true, .Engine_Failed, .Lost},
		{.Ended, signalled, true, .Engine_Failed, .Lost},
		{.Ended, spawn, true, .Engine_Failed, .Lost},
		{.Ended, timed, true, .Timed_Out, .Lost},
		{.Cancelled, {}, true, .Stopped, .Lost},
		{.Lost, {}, true, .Lost, .Lost},
	}
	for row in rows {
		testing.expectf(t, needs_removal(row.status, row.end) == row.removal, "removal of %v %v", row.status, row.end)
		testing.expectf(t, settle(row.status, row.end, true) == row.removed, "removed %v %v", row.status, row.end)
		testing.expectf(t, settle(row.status, row.end, false) == row.not_removed, "kept %v %v", row.status, row.end)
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

@(private = "file")
program :: proc(t: ^testing.T, path: string, mode: u16) {
	fd := posix.open(c(path), {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	if fd < 0 {testing.fail_now(t, "cannot create a fixture program")}
	posix.close(fd)
	testing.expect(t, posix.chmod(c(path), transmute(posix.mode_t)mode) == .OK)
}

// A refusal of the path itself, never of memory, and no published path.
@(private = "file")
trusted :: proc(path: string) -> (string, bool) {
	resolved, reason := trusted_runner(path, context.temp_allocator)
	if reason == .None {return resolved, true}
	// An impossible path marks a wrong reason or a path published with one.
	return "" if reason == .Runner_Untrusted && resolved == "" else "wrong refusal", false
}

// Refuses every allocation and counts the attempts.
@(private = "file")
refusing :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		(^int)(data)^ += 1
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

@(test)
runner_trust_follows_owner_and_mode :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := posix.getenv("TMPDIR")
	if tmp == nil {testing.fail_now(t, "TMPDIR must name a private run directory")}
	real: [posix.PATH_MAX + 1]u8
	if posix.realpath(tmp, raw_data(real[:])) == nil {testing.fail_now(t, "TMPDIR does not resolve")}
	template: [posix.PATH_MAX + 64]u8
	n := copy(template[:], string(cstring(raw_data(real[:]))))
	n += copy(template[n:], "/trust-XXXXXX")
	if posix.mkdtemp(raw_data(template[:])) == nil {testing.fail_now(t, "cannot create fixture")}
	base := strings.clone(string(template[:n]), context.temp_allocator)

	for mode in ([]u16{0o755, 0o700, 0o555}) {
		path := join(base, "/good")
		program(t, path, mode)
		resolved, ok := trusted(path)
		testing.expectf(t, ok && resolved == path, "mode %o refused", mode)
		testing.expect(t, posix.unlink(c(path)) == .OK)
	}
	// The only allocation is the copy of an admitted path.
	{
		path := join(base, "/admitted")
		program(t, path, 0o755)
		attempts := 0
		resolved, reason := trusted_runner(path, mem.Allocator{procedure = refusing, data = &attempts})
		testing.expect_value(t, reason, Reason.Out_Of_Memory)
		testing.expect(t, resolved == "" && attempts == 1)
		// A refused path never asks for memory.
		testing.expect(t, posix.chmod(c(path), transmute(posix.mode_t)u16(0o777)) == .OK)
		attempts = 0
		resolved, reason = trusted_runner(path, mem.Allocator{procedure = refusing, data = &attempts})
		testing.expect(t, reason == .Runner_Untrusted && resolved == "" && attempts == 0)
		testing.expect(t, posix.unlink(c(path)) == .OK)
	}
	for mode in ([]u16{0o775, 0o757, 0o777, 0o4755, 0o2755, 0o644}) {
		path := join(base, "/bad")
		program(t, path, mode)
		refusal, ok := trusted(path)
		testing.expectf(t, !ok && refusal == "", "mode %o admitted or refused for memory", mode)
		testing.expect(t, posix.unlink(c(path)) == .OK)
	}

	// A link is resolved and the target is judged.
	target, link := join(base, "/target"), join(base, "/link")
	program(t, target, 0o755)
	testing.expect(t, posix.symlink(c(target), c(link)) == .OK)
	resolved, ok := trusted(link)
	testing.expect(t, ok && resolved == target)
	_, ok = trusted(base)
	testing.expect(t, !ok) // a directory
	_, ok = trusted(join(base, "/absent"))
	testing.expect(t, !ok)
	_, ok = trusted("relative")
	testing.expect(t, !ok)

	// A directory others may write makes the program replaceable.
	open := join(base, "/open")
	testing.expect(t, posix.mkdir(c(open), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	inside := join(open, "/docker")
	program(t, inside, 0o755)
	testing.expect(t, posix.chmod(c(open), transmute(posix.mode_t)u16(0o707)) == .OK)
	_, ok = trusted(inside)
	testing.expect(t, !ok)
	info: posix.stat_t
	testing.expect(t, posix.stat(c(open), &info) == .OK)
	if group := u32(info.st_gid); group != 0 && group != 80 {
		testing.expect(t, posix.chmod(c(open), transmute(posix.mode_t)u16(0o770)) == .OK)
		_, ok = trusted(inside)
		testing.expect(t, !ok)
	}
	testing.expect(t, posix.chmod(c(open), transmute(posix.mode_t)u16(0o700)) == .OK)
	_, ok = trusted(inside)
	testing.expect(t, ok)
}

@(test)
the_private_configuration_directory_is_made_and_removed :: proc(t: ^testing.T) {
	dir: Config_Dir
	testing.expect(t, config_open(&dir) && dir.n > 0)
	path := cstring(raw_data(dir.path[:]))
	info: posix.stat_t
	testing.expect(t, posix.lstat(path, &info) == .OK)
	testing.expect_value(t, u32(transmute(posix._mode_t)info.st_mode), u32(0o040700))
	kept := dir
	config_close(&dir)
	config_close(&dir)
	testing.expect(t, dir.n == 0 && posix.lstat(cstring(raw_data(kept.path[:])), &info) != .OK)
}
