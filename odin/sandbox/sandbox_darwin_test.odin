#+test
#+build darwin
package sandbox

// Admission and removal against real files below TMPDIR. Only the replaced
// grant reaches run, and it is refused before anything starts.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// home holds .noko/nokoapp and work; every string is temporary.
@(private = "file")
Fixture :: struct {
	home, app, work: string,
}

@(private = "file")
text :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
join :: proc(a, b: string) -> string {
	return strings.concatenate({a, "/", b}, context.temp_allocator)
}

@(private = "file")
bits :: proc(mode: u16) -> posix.mode_t {
	return transmute(posix.mode_t)mode
}

@(private = "file")
folder :: proc(t: ^testing.T, path: string) -> string {
	testing.expectf(t, posix.mkdir(text(path), bits(0o700)) == .OK, "mkdir %s", path)
	return path
}

@(private = "file")
file :: proc(t: ^testing.T, path, content: string, mode: u16 = 0o600) -> string {
	fd := posix.open(text(path), {.WRONLY, .CREAT, .EXCL}, bits(0o600))
	testing.expectf(t, fd >= 0, "create %s", path)
	if fd < 0 {return path}
	n := posix.write(fd, raw_data(content), len(content))
	testing.expect_value(t, int(n), len(content))
	testing.expect(t, posix.fchmod(fd, bits(mode)) == .OK)
	posix.close(fd)
	return path
}

@(private = "file")
exists :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(text(path), &st) == .OK
}

@(private = "file")
fixture :: proc(t: ^testing.T, label: string) -> Fixture {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" {base = "."}
	resolved: [4096]u8
	real := posix.realpath(text(base), raw_data(resolved[:]))
	testing.expect(t, real != nil)
	home := folder(t, fmt.tprintf("%s/sandbox-%s-%d", string(real), label, posix.getpid()))
	folder(t, join(home, ".noko"))
	app := folder(t, join(home, ".noko/nokoapp"))
	return {home = home, app = app, work = folder(t, join(home, "work"))}
}

@(private = "file")
discard :: proc(f: Fixture) {
	_ = os.remove_all(f.home)
}

@(private = "file")
basic :: proc(f: Fixture) -> Request {
	return {program = "/usr/bin/true", working_dir = f.work, timeout_ms = 1000}
}

// Prepares and releases; the returned path borrows request.
@(private = "file")
admitted :: proc(f: Fixture, request: ^Request) -> Refusal {
	plan: Plan
	refusal := prepare(&plan, request, {app_root = f.app, owner_home = f.home})
	destroy(&plan)
	return refusal
}

@(private = "file")
expect_refusal :: proc(t: ^testing.T, f: Fixture, request: ^Request, reason: Reason, path: string, loc := #caller_location) {
	got := admitted(f, request)
	testing.expect_value(t, got.reason, reason, loc = loc)
	testing.expect_value(t, got.path, path, loc = loc)
}

@(test)
only_esrch_proves_absence :: proc(t: ^testing.T) {
	testing.expect_value(t, group_state(true, .NONE), Group.Live)
	testing.expect_value(t, group_state(false, .EINVAL), Group.Live)
	testing.expect_value(t, group_state(false, .EINTR), Group.Live)
	testing.expect_value(t, group_state(false, .EPERM), Group.Ending)
	testing.expect_value(t, group_state(false, .ESRCH), Group.Gone)
}

@(test)
grants_are_admitted_by_kind :: proc(t: ^testing.T) {
	f := fixture(t, "kinds")
	defer discard(f)
	dir := folder(t, join(f.work, "d"))
	folder(t, join(dir, "inner"))
	regular := file(t, join(f.work, "f"), "x")
	request := basic(f)
	good := []string{dir, regular}
	request.reads = good
	expect_refusal(t, f, &request, .None, "")

	fifo := join(f.work, "pipe")
	testing.expect(t, posix.mkfifo(text(fifo), bits(0o600)) == .OK)
	linked := join(f.work, "l")
	testing.expect(t, posix.symlink(text(dir), text(linked)) == .OK)
	Bad :: struct {
		path:   string,
		reason: Reason,
	}
	bad := []Bad {
		{join(f.work, "missing"), .Unavailable},
		{fifo, .Wrong_Type},
		{linked, .Wrong_Type},
		{join(linked, "inner"), .Unavailable},
	}
	for b in bad {
		one := []string{b.path}
		request.reads = one
		expect_refusal(t, f, &request, b.reason, b.path)
	}
	relative := []string{"work/d"}
	request.reads = relative
	expect_refusal(t, f, &request, .Bad_Path, "")

	// Only where the volume ignores case does another spelling name the folder.
	folder(t, join(f.work, "MixedCase"))
	other := join(f.work, "mixedcase")
	if exists(other) {
		one := []string{other}
		request.reads = one
		plan: Plan
		refusal := prepare(&plan, &request, {app_root = f.app, owner_home = f.home})
		defer destroy(&plan)
		testing.expect_value(t, refusal.reason, Reason.None)
		if refusal.reason == .None {
			testing.expect_value(t, plan.pinned[1].path, join(f.work, "MixedCase"))
		}
	}
}

// The request with path in one of its four grant lists.
@(private = "file")
granted :: proc(f: Fixture, list: int, one: []string) -> Request {
	request := basic(f)
	switch list {
	case 0: request.working_dir = one[0]
	case 1: request.reads = one
	case 2: request.writes = one
	case 3: request.credentials = one
	}
	return request
}

@(private = "file")
expect_reserved :: proc(t: ^testing.T, f: Fixture, path: string, loc := #caller_location) {
	for list in 0 ..< 4 {
		one := []string{path}
		request := granted(f, list, one)
		expect_refusal(t, f, &request, .Reserved, path, loc)
	}
}

@(test)
reserved_places_are_refused :: proc(t: ^testing.T) {
	f := fixture(t, "reserved")
	defer discard(f)
	folder(t, join(f.app, "plugin"))
	places := []string {
		join(f.app, "control.sock"),
		join(f.app, "operator"),
		join(f.app, "api-auth"),
		join(f.app, "credentials"),
		join(f.app, "google-client.json"),
		join(f.app, "plugin/plugin-api.sock"),
		join(f.home, ".noko/web-auth"),
	}
	// Folders, so that each can have a child to grant.
	for place in places {
		folder(t, place)
		child := folder(t, join(place, "child"))
		expect_reserved(t, f, place)
		expect_reserved(t, f, child)
		expect_reserved(t, f, place[:strings.last_index_byte(place, '/')])
	}
	expect_reserved(t, f, f.home)

	// A hard link is a second name of a reserved file.
	client := join(f.app, "google-client.json")
	testing.expect(t, posix.rmdir(text(join(client, "child"))) == .OK)
	testing.expect(t, posix.rmdir(text(client)) == .OK)
	file(t, client, "{}")
	alias := join(f.work, "alias")
	testing.expect(t, posix.link(text(client), text(alias)) == .OK)
	one := []string{alias}
	request := granted(f, 1, one)
	expect_refusal(t, f, &request, .Reserved, alias)

	// The target of a link in a reserved place is reserved too.
	operator := join(f.app, "operator")
	testing.expect(t, posix.rmdir(text(join(operator, "child"))) == .OK)
	testing.expect(t, posix.rmdir(text(operator)) == .OK)
	elsewhere := folder(t, join(f.home, "elsewhere"))
	testing.expect(t, posix.symlink(text(elsewhere), text(operator)) == .OK)
	expect_reserved(t, f, elsewhere)
	expect_reserved(t, f, folder(t, join(elsewhere, "child")))

	auth := join(f.app, "api-auth")
	testing.expect(t, posix.rmdir(text(join(auth, "child"))) == .OK)
	testing.expect(t, posix.rmdir(text(auth)) == .OK)
	testing.expect(t, posix.symlink(text(join(f.home, "nowhere")), text(auth)) == .OK)
	plain := basic(f)
	expect_refusal(t, f, &plain, .Reserved_Unresolved, "")
}

@(test)
credentials_cannot_be_writable :: proc(t: ^testing.T) {
	f := fixture(t, "credentials")
	defer discard(f)
	parent := folder(t, join(f.work, "c"))
	key := folder(t, join(parent, "k"))
	child := folder(t, join(key, "child"))
	secret := file(t, join(f.work, "secret"), "x")
	alias := join(f.work, "alias")
	testing.expect(t, posix.link(text(secret), text(alias)) == .OK)
	free := folder(t, join(f.work, "free"))

	Pair :: struct {
		credential, write: string,
	}
	for p in ([]Pair{{key, key}, {key, parent}, {key, child}, {secret, alias}}) {
		credentials := []string{p.credential}
		writes := []string{p.write}
		request := basic(f)
		request.credentials, request.writes = credentials, writes
		expect_refusal(t, f, &request, .Credential_Writable, p.credential)
	}
	credentials := []string{key}
	writes := []string{free}
	request := basic(f)
	request.credentials, request.writes = credentials, writes
	expect_refusal(t, f, &request, .None, "")
}

@(test)
programs_must_be_readable_and_not_writable :: proc(t: ^testing.T) {
	f := fixture(t, "programs")
	defer discard(f)
	tools := folder(t, join(f.home, "tools"))
	out := folder(t, join(tools, "out"))
	other := folder(t, join(f.home, "other"))
	SCRIPT :: "#!/bin/sh\nexit 0\n"
	good := file(t, join(tools, "run.sh"), SCRIPT, 0o700)
	written := file(t, join(out, "run.sh"), SCRIPT, 0o700)
	outside := file(t, join(other, "run.sh"), SCRIPT, 0o700)
	plain := file(t, join(tools, "data"), SCRIPT, 0o600)
	local := file(t, join(f.work, "run.sh"), SCRIPT, 0o700)

	reads := []string{tools}
	writes := []string{out}
	request := basic(f)
	expect_refusal(t, f, &request, .None, "")
	request.reads, request.writes = reads, writes
	Want :: struct {
		program: string,
		reason:  Reason,
	}
	for w in ([]Want {
			{good, .None},
			{local, .None},
			{written, .Program_Writable},
			{outside, .Program_Outside},
			{plain, .Program_Unavailable},
			{join(tools, "missing"), .Program_Unavailable},
		}) {
		request.program = w.program
		expect_refusal(t, f, &request, w.reason, w.reason == .None ? "" : w.program)
	}
}

@(test)
a_replaced_grant_is_refused :: proc(t: ^testing.T) {
	f := fixture(t, "replaced")
	defer discard(f)
	dir := folder(t, join(f.work, "d"))
	reads := []string{dir}
	request := basic(f)
	request.reads = reads
	plan: Plan
	refusal := prepare(&plan, &request, {app_root = f.app, owner_home = f.home})
	defer destroy(&plan)
	testing.expect_value(t, refusal.reason, Reason.None)
	if refusal.reason != .None {return}

	other := folder(t, join(f.work, "other"))
	testing.expect_value(t, posix.rename(text(other), text(dir)), 0)
	result := run(&plan, {input = -1, output = 1, errors = 2}, nil)
	testing.expect_value(t, result.outcome, Outcome.Not_Run)
	testing.expect_value(t, result.refusal.reason, Reason.Changed)
	testing.expect_value(t, result.refusal.path, dir)
	// A plan runs once.
	again := run(&plan, {input = -1, output = 1, errors = 2}, nil)
	testing.expect_value(t, again.outcome, Outcome.Not_Run)
	testing.expect_value(t, again.refusal.reason, Reason.None)

	// A program named by an unprintable link is admitted, but its name is
	// never handed back.
	script := file(t, join(f.work, "run.sh"), "#!/bin/sh\nexit 0\n", 0o700)
	link := join(f.work, "a\nb")
	testing.expect(t, posix.symlink(text(script), text(link)) == .OK)
	odd := basic(f)
	odd.program = link
	second: Plan
	odd_refusal := prepare(&second, &odd, {app_root = f.app, owner_home = f.home})
	defer destroy(&second)
	testing.expect_value(t, odd_refusal.reason, Reason.None)
	if odd_refusal.reason != .None {return}
	replacement := file(t, join(f.work, "replacement"), "#!/bin/sh\nexit 0\n", 0o700)
	testing.expect_value(t, posix.rename(text(replacement), text(script)), 0)
	changed := run(&second, {input = -1, output = 1, errors = 2}, nil)
	testing.expect_value(t, changed.outcome, Outcome.Not_Run)
	testing.expect_value(t, changed.refusal.reason, Reason.Changed)
	testing.expect_value(t, changed.refusal.path, "")
}

@(test)
private_folders_are_removed :: proc(t: ^testing.T) {
	f := fixture(t, "removal")
	defer discard(f)
	keep := file(t, join(f.work, "keep"), "kept")
	keep_dir := folder(t, join(f.work, "keep-dir"))
	kept := file(t, join(keep_dir, "inside"), "kept")

	request := basic(f)
	plan: Plan
	refusal := prepare(&plan, &request, {app_root = f.app, owner_home = f.home})
	testing.expect_value(t, refusal.reason, Reason.None)
	if refusal.reason != .None {return}
	state := strings.clone(state_path(&plan), context.temp_allocator)
	tmp := join(state, "tmp")
	testing.expect(t, exists(join(state, "home")) && exists(tmp))

	deep := tmp
	for _ in 0 ..< 100 {
		deep = folder(t, join(deep, "d"))
	}
	file(t, join(deep, "bottom"), "x")
	locked := folder(t, join(tmp, "locked"))
	file(t, join(locked, "inner"), "x")
	testing.expect(t, posix.chmod(text(locked), bits(0)) == .OK)
	testing.expect(t, posix.symlink(text(keep), text(join(tmp, "to-file"))) == .OK)
	testing.expect(t, posix.symlink(text(keep_dir), text(join(tmp, "to-folder"))) == .OK)

	testing.expect(t, destroy(&plan))
	testing.expect(t, !exists(state))
	content, err := os.read_entire_file(keep, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, string(content), "kept")
	testing.expect(t, exists(kept))
}

@(private = "file")
Failing :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
}

// Every allocation from the fail_at'th on fails; releases always work.
@(private = "file")
failing :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls >= f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
private_folder_count :: proc(app: string) -> (count: int) {
	dir := posix.opendir(text(app))
	if dir == nil {return -1}
	defer posix.closedir(dir)
	for {
		entry := posix.readdir(dir)
		if entry == nil {break}
		if strings.has_prefix(string(cstring(&entry.d_name[0])), "sandbox-run-") {count += 1}
	}
	return count
}

@(test)
failed_allocations_leave_nothing :: proc(t: ^testing.T) {
	f := fixture(t, "memory")
	defer discard(f)
	reads := []string{folder(t, join(f.work, "d"))}
	args := []string{"one", "two"}
	env := []Env_Entry{{"PATH", "/usr/bin"}}
	request := basic(f)
	request.reads, request.args, request.env = reads, args, env

	succeeded := false
	for n in 1 ..< 200 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		state := Failing{backing = mem.tracking_allocator(&track), fail_at = n}
		plan: Plan
		refusal := prepare(&plan, &request, {app_root = f.app, owner_home = f.home}, {failing, &state})
		if refusal.reason == .None {
			succeeded = true
			testing.expect(t, n > 1)
			testing.expect(t, destroy(&plan))
		} else {
			testing.expect_value(t, refusal.reason, Reason.Out_Of_Memory)
			destroy(&plan)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "fail at %d: %d allocations left", n, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
		testing.expect_value(t, private_folder_count(f.app), 0)
		if succeeded {break}
	}
	testing.expect(t, succeeded)
}

// Two open relays without real descriptors: close(-1) does nothing harmful.
@(private = "file")
unbacked :: proc() -> (relays: [2]Relay) {
	for &r in relays {r = {reader = -1, sink = -1, open = true}}
	return
}

@(test)
a_failed_sink_or_reader_loses_output_even_when_drained :: proc(t: ^testing.T) {
	for stream in 0 ..< 2 {
		// A partial write, retries, a full disk, more bytes and the end.
		relays := unbacked()
		r := &relays[stream]
		received(r, 10, .NONE)
		wrote(r, 3, .NONE)
		testing.expect_value(t, r.off, 3)
		testing.expect_value(t, r.len, 10)
		wrote(r, -1, .EINTR)
		wrote(r, -1, .EAGAIN)
		testing.expect_value(t, r.off, 3)
		testing.expect(t, !delivery_lost(true, &relays), "a retry counted as loss")
		wrote(r, -1, .ENOSPC)
		received(r, 5, .NONE)
		testing.expect_value(t, r.len, 0)
		received(r, 0, .NONE)
		testing.expect(t, !r.open)
		received(&relays[1 - stream], 0, .NONE)
		testing.expect(t, delivery_lost(true, &relays), "a failed write was forgotten")

		// A read that fails.
		relays = unbacked()
		received(&relays[stream], -1, .EINTR)
		testing.expect(t, relays[stream].open && !delivery_lost(true, &relays))
		received(&relays[stream], -1, .EIO)
		testing.expect(t, !relays[stream].open)
		testing.expect(t, delivery_lost(true, &relays), "a failed read was forgotten")
	}
}

@(test)
whole_delivery_and_a_closed_reader_lose_nothing :: proc(t: ^testing.T) {
	relays := unbacked()
	for &r in relays {
		received(&r, 10, .NONE)
		wrote(&r, 10, .NONE)
		received(&r, 0, .NONE)
		testing.expect_value(t, r.len, 0)
	}
	testing.expect(t, !delivery_lost(true, &relays))
	// The drain limit counts by itself.
	testing.expect(t, delivery_lost(false, &relays))

	// The caller closed its reader: later bytes are dropped without a warning.
	relays = unbacked()
	received(&relays[0], 10, .NONE)
	wrote(&relays[0], -1, .EPIPE)
	received(&relays[0], 7, .NONE)
	testing.expect(t, relays[0].dead && relays[0].len == 0)
	testing.expect(t, !delivery_lost(true, &relays))
}
