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

// A fake of commandrun.run that counts launches. The stop it is told about is
// raised before the first probe or during the launch named by raise_at.
@(private = "file")
Engine_Fake :: struct {
	raise_at: int, // 1-based launch during which the stop arrives; 0 is never
	lost:     bool, // that launch could not be reaped
	stopped:  bool,
	launches: int,
	verbs:    [8]string,
	watched:  [8]bool, // whether the launch was given a stop to watch
}

@(private = "file", thread_local) fake: Engine_Fake

@(private = "file")
HEX_16 :: "0123456789abcdef"

@(private = "file")
fake_stopped :: proc(ctx: rawptr) -> bool {
	return (^Engine_Fake)(ctx).stopped
}

@(private = "file")
fake_command :: proc(guard: string, r: cr.Request, l: cr.Limits, cancelled: cr.Cancel_Check, ctx: rawptr, out: ^cr.Capture, a: mem.Allocator) -> (cr.End, cr.Run_Status) {
	verb := r.argv[3] // RUNNER --host --config VERB
	if fake.launches < len(fake.verbs) {
		fake.verbs[fake.launches] = verb
		fake.watched[fake.launches] = cancelled != nil
	}
	fake.launches += 1
	out.n, out.total = 0, 0
	if fake.launches == fake.raise_at {
		fake.stopped = true
		if cancelled != nil && cancelled(ctx) {return {}, .Lost if fake.lost else .Cancelled}
	}
	answer := ""
	switch verb {
	case "info": answer = "linux true true true true\n/var/lib/docker\n"
	case "image": answer = "sha256:" + HEX_16 + HEX_16 + HEX_16 + HEX_16 + " linux 0\n"
	}
	out.n = copy(out.data[:], answer)
	out.total = u64(out.n)
	return {kind = .Exited, code = 0}, .Ended
}

@(private = "file")
two_images :: proc() -> [3]Probe {
	return {{engine = ENGINE, image = "tools:1"}, {engine = ENGINE, image = "other:3"}, {engine = ENGINE, image = "tools:1"}}
}

@(test)
a_stop_ends_the_admission_probes :: proc(t: ^testing.T) {
	stop := Stop{fake_stopped, &fake}
	// Healthy: one info for the runner, then one inspect for each image.
	fake = {}
	probes := two_images()
	_, reason := probe_with(fake_command, "/bin/noko", probes[:], stop, context.allocator)
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, fake.launches, 3)
	testing.expect(t, fake.verbs[0] == "info" && fake.verbs[1] == "image" && fake.verbs[2] == "image")
	testing.expect(t, fake.watched[0] && fake.watched[1] && fake.watched[2])
	testing.expect(t, probes[0].id == probes[2].id && string(probes[1].id[:7]) == "sha256:")

	// Already raised, during info, during the first image and during the last.
	Row :: struct {raised: bool, raise_at, launches: int}
	for row in ([?]Row{{true, 0, 0}, {false, 1, 1}, {false, 2, 2}, {false, 3, 3}}) {
		fake = {stopped = row.raised, raise_at = row.raise_at}
		probes = two_images()
		_, got := probe_with(fake_command, "/bin/noko", probes[:], stop, context.allocator)
		testing.expectf(t, got == .Cancelled, "%v: %v", row, got)
		testing.expectf(t, fake.launches == row.launches, "%v: %d launches", row, fake.launches)
	}

	// A stop whose guard is lost stays the refusal of that probe.
	fake = {raise_at = 1, lost = true}
	probes = two_images()
	_, reason = probe_with(fake_command, "/bin/noko", probes[:], stop, context.allocator)
	testing.expect_value(t, reason, Reason.Engine_Unavailable)
	testing.expect_value(t, fake.launches, 1)

	// A removal ignores the stop.
	fake = {stopped = true}
	testing.expect(t, remove_with(fake_command, "/bin/noko", ENGINE, "noko-abc", context.allocator))
	testing.expect_value(t, fake.launches, 1)
	testing.expect(t, fake.verbs[0] == "rm" && !fake.watched[0])
}

// What each removal command was handed, and how rm and the list answer.
@(private = "file")
Removal :: struct {
	commands:  int,
	watched:   [2]bool,
	verbs:     [2]string,
	listed:    string,
	list_code: i32,
	budgeted:  bool, // a command was given a probe budget
}

@(private = "file")
removal_command :: proc(guard: string, r: cr.Request, l: cr.Limits, cancelled: cr.Cancel_Check, ctx: rawptr, out: ^cr.Capture, a: mem.Allocator) -> (cr.End, cr.Run_Status) {
	// lifetime: ctx is the Removal of the calling test.
	f := (^Removal)(ctx)
	// RUNNER --host --config VERB
	verb := r.argv[3]
	out.n, out.total = 0, 0
	if f.commands < len(f.verbs) {
		f.verbs[f.commands] = "rm" if verb == "rm" else "list"
		f.watched[f.commands] = cancelled != nil
	}
	f.commands += 1
	if l.budget.left != nil {f.budgeted = true}
	if verb == "rm" {return {kind = .Exited, code = 1}, .Ended}
	out.n = copy(out.data[:], f.listed)
	out.total = u64(out.n)
	return {kind = .Exited, code = f.list_code}, .Ended
}

// A failed rm is confirmed only by a successful empty list. Both commands get
// the caller's context and neither can be cancelled.
@(test)
a_failed_removal_is_confirmed_by_an_empty_list :: proc(t: ^testing.T) {
	Row :: struct {listed: string, list_code: i32, absent: bool}
	for row in ([?]Row{{"", 0, true}, {"\n", 0, true}, {"abc123\n", 0, false}, {"", 1, false}}) {
		f := Removal{listed = row.listed, list_code = row.list_code}
		got := remove_with(removal_command, "/bin/noko", ENGINE, "noko-abc", context.allocator, &f)
		testing.expectf(t, got == row.absent, "%v: %v", row, got)
		testing.expectf(t, f.commands == 2 && f.verbs[0] == "rm" && f.verbs[1] == "list", "%v: %d commands %v", row, f.commands, f.verbs)
		testing.expectf(t, !f.watched[0] && !f.watched[1], "%v: a removal watched a stop", row)
		testing.expectf(t, !f.budgeted, "%v: a removal took a probe budget", row)
	}
}

// A machine whose commands take stated times on a scripted clock.
@(private = "file")
Timed :: struct {
	now:              u64, // zero is a clock that cannot be read
	takes:            [3]u64,
	lose, reverse:    int, // 1-based command during which the clock is lost or goes back; 0 is never
	cut:              int, // 1-based command that its time limit ends
	launches:         int,
	limits, greeting: [3]u64,
	left:             [3]u64, // what each command's budget answered at its launch
}

@(private = "file")
timed_now :: proc(ctx: rawptr) -> u64 {
	return (^Timed)(ctx).now
}

@(private = "file")
timed_command :: proc(guard: string, r: cr.Request, l: cr.Limits, cancelled: cr.Cancel_Check, ctx: rawptr, out: ^cr.Capture, a: mem.Allocator) -> (cr.End, cr.Run_Status) {
	// lifetime: ctx is the Timed of the calling test.
	f := (^Timed)(ctx)
	out.n, out.total = 0, 0
	at := f.launches
	f.launches += 1
	if at >= len(f.takes) {return {}, .Lost}
	f.limits[at], f.greeting[at] = l.timeout_ms, l.hello_ms
	if l.budget.left != nil {f.left[at], _ = l.budget.left(l.budget.ctx)}
	f.now += f.takes[at]
	if f.lose == at + 1 {f.now = 0}
	if f.reverse == at + 1 {f.now -= f.takes[at] + 1}
	if f.cut == at + 1 {return {kind = .Timed_Out, timeout_ms = l.timeout_ms}, .Ended}
	// RUNNER --host --config VERB
	answer := "linux true true true true\n/var/lib/docker\n" if r.argv[3] == "info" else
		"sha256:" + HEX_16 + HEX_16 + HEX_16 + HEX_16 + " linux 0\n"
	out.n = copy(out.data[:], answer)
	out.total = u64(out.n)
	return {kind = .Exited, code = 0}, .Ended
}

// info and both images of two_images share PROBE_MS: each command is limited to
// what is left, an answer at the end is no answer, and nothing is launched on a
// spent, lost or reversed clock. Time never makes an image missing.
@(test)
the_probes_of_one_list_share_one_allowance :: proc(t: ^testing.T) {
	Row :: struct {
		what:              string,
		start:             u64,
		takes:             [3]u64,
		lose, reverse, cut: int,
		reason:            Reason,
		at, launches:      int,
		limits:            [3]u64,
	}
	rows := [?]Row{
		{what = "just in time", start = 50, takes = {6000, 3999, 0}, launches = 3, limits = {10000, 4000, 1}},
		{what = "first image ends at the end", start = 50, takes = {6000, 4000, 0}, reason = .Engine_Unavailable, launches = 2, limits = {10000, 4000, 0}},
		{what = "second image ends at the end", start = 50, takes = {6000, 3999, 1}, reason = .Engine_Unavailable, at = 1, launches = 3, limits = {10000, 4000, 1}},
		{what = "info takes all", start = 50, takes = {10000, 0, 0}, reason = .Engine_Unavailable, launches = 1, limits = {10000, 0, 0}},
		{what = "no clock", start = 0, reason = .Engine_Unavailable},
		{what = "clock lost", start = 50, takes = {1, 0, 0}, lose = 1, reason = .Engine_Unavailable, launches = 1, limits = {10000, 0, 0}},
		{what = "clock reversed", start = 50, takes = {1, 0, 0}, reverse = 1, reason = .Engine_Unavailable, launches = 1, limits = {10000, 0, 0}},
		{what = "image cut off", start = 50, takes = {1, 2, 0}, cut = 2, reason = .Engine_Unavailable, launches = 2, limits = {10000, 9999, 0}},
	}
	for row in rows {
		f := Timed{now = row.start, takes = row.takes, lose = row.lose, reverse = row.reverse, cut = row.cut}
		allowance := Allowance{now = timed_now, ctx = &f}
		probes := two_images()
		at, reason := probe_with(timed_command, "/bin/noko", probes[:], {ctx = &f}, context.allocator, &allowance)
		testing.expectf(t, reason == row.reason && at == row.at, "%s: %v at %d", row.what, reason, at)
		testing.expectf(t, f.launches == row.launches, "%s: %d launches", row.what, f.launches)
		testing.expectf(t, f.limits == row.limits, "%s: limits %v", row.what, f.limits)
		// The runner is handed the allowance itself, not only its first cap.
		testing.expectf(t, f.left == row.limits, "%s: budgets %v", row.what, f.left)
		for limit, i in f.limits {
			testing.expectf(t, f.greeting[i] == min(limit, u64(cr.DEFAULT_HELLO_MS)), "%s: greeting %d", row.what, f.greeting[i])
		}
		if reason == .None {testing.expect(t, probes[0].id == probes[2].id && string(probes[1].id[:7]) == "sha256:")}
		// What one list spent stays spent for the next. A cut command leaves time.
		if reason != .None && row.cut == 0 {
			launched := f.launches
			_, again := probe_with(timed_command, "/bin/noko", probes[:], {ctx = &f}, context.allocator, &allowance)
			testing.expectf(t, again == .Engine_Unavailable && f.launches == launched, "%s: a spent allowance launched", row.what)
		}
	}
}
