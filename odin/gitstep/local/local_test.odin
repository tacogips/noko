#+test
#+build darwin
package gitstep_local

// What needs no git child: the file rules, the helper filter and the rule that
// turns a refusal into Lost. The effects themselves are exercised by
// tests/git_steps/check.py with the driver.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import gs ".."

// A private directory in its canonical spelling. The caller removes it.
@(private = "file")
scratch :: proc(buf: ^[1024]u8) -> (string, bool) {
	template: [1024]u8
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	n := copy(template[:], strings.trim_right(base, "/"))
	n += copy(template[n:], "/gitstep.XXXXXX")
	if posix.mkdtemp(raw_data(template[:])) == nil {return "", false}
	return resolve(string(template[:n]), buf)
}

@(private = "file")
path_in :: proc(dir, name: string) -> string {
	return strings.concatenate({dir, "/", name}, context.temp_allocator)
}

@(private = "file")
cpath :: proc(path: string) -> cstring {
	return strings.clone_to_cstring(path, context.temp_allocator)
}

@(test)
files_are_reached_without_following_links :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	posix.mkdir(cpath(path_in(dir, "sub")), {.IRUSR, .IWUSR, .IXUSR})
	file := path_in(dir, "sub/a.txt")
	testing.expect(t, write_private(file, transmute([]u8)string("hello")))
	link := path_in(dir, "link")
	posix.symlink(cpath(file), cpath(link))
	folder := path_in(dir, "alias")
	posix.symlink(cpath(path_in(dir, "sub")), cpath(folder))
	defer {
		for name in ([?]string{"sub/a.txt", "sub/b", "link", "alias", "copy"}) {remove_file(path_in(dir, name))}
		posix.rmdir(cpath(path_in(dir, "sub")))
		posix.rmdir(cpath(dir))
	}

	seen, found := look(dir, "sub/a.txt")
	testing.expect(t, found == .Found && seen.size == 5 && seen.links == 1)
	_, found = look(dir, "sub/none")
	testing.expect_value(t, found, Look.Missing)
	_, found = look(dir, "none/a")
	testing.expect_value(t, found, Look.Missing)
	for bad in ([?]string{"link", "alias/a.txt", "sub"}) {
		_, found = look(dir, bad)
		testing.expectf(t, found == .Refused, "%s: %v", bad, found)
	}
	// The usual volume ignores case; the stored spelling does not.
	_, found = look(dir, "sub/A.TXT")
	testing.expect(t, found != .Found)
	// A second link makes the file unacceptable.
	posix.link(cpath(file), cpath(path_in(dir, "sub/b")))
	_, found = look(dir, "sub/a.txt")
	testing.expect_value(t, found, Look.Refused)
	remove_file(path_in(dir, "sub/b"))

	data, read := read_bounded(file, 5, context.temp_allocator)
	testing.expect(t, read == .Found && string(data) == "hello")
	_, read = read_bounded(file, 4, context.temp_allocator)
	testing.expect_value(t, read, Look.Refused)
	_, read = read_bounded(link, 100, context.temp_allocator)
	testing.expect_value(t, read, Look.Refused)

	control := unlimited()
	testing.expect_value(t, copy_index(file, path_in(dir, "copy"), &control), Copy_Result.Done)
	copied, _ := read_bounded(path_in(dir, "copy"), 100, context.temp_allocator)
	testing.expect_value(t, string(copied), "hello")
	// A missing index leaves no copy behind.
	testing.expect_value(t, copy_index(path_in(dir, "none"), path_in(dir, "copy"), &control), Copy_Result.Done)
	testing.expect(t, !exists(path_in(dir, "copy")))
}

@(test)
the_index_lock_is_exclusive_and_installs_only_while_ours :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	index, lock, next := path_in(dir, "index"), path_in(dir, "index.lock"), path_in(dir, "next")
	defer {
		for name in ([?]string{"index", "index.lock", "next"}) {remove_file(path_in(dir, name))}
		posix.rmdir(cpath(dir))
	}
	read :: proc(path: string) -> string {
		data, found := read_bounded(path, 100, context.temp_allocator)
		return string(data) if found == .Found else "-"
	}
	testing.expect(t, write_private(index, transmute([]u8)string("old")))
	testing.expect(t, write_private(next, transmute([]u8)string("new")))

	// A foreign lock refuses and stays as it is.
	testing.expect(t, write_private(lock, transmute([]u8)string("theirs")))
	_, taken := index_lock_take(index, lock)
	testing.expect(t, !taken)
	testing.expect_value(t, read(lock), "theirs")
	remove_file(lock)

	// A released lock leaves the index alone.
	held, ok := index_lock_take(index, lock)
	testing.expect(t, ok && exists(lock))
	index_lock_release(&held)
	testing.expect(t, !exists(lock))
	testing.expect_value(t, read(index), "old")

	// Ownership lost: nothing is installed and the new holder's lock stays.
	held, ok = index_lock_take(index, lock)
	testing.expect(t, ok)
	remove_file(lock)
	testing.expect(t, write_private(lock, transmute([]u8)string("theirs")))
	control := unlimited()
	testing.expect(t, !index_lock_install(&held, next, &control))
	index_lock_release(&held)
	testing.expect_value(t, read(lock), "theirs")
	testing.expect_value(t, read(index), "old")
	remove_file(lock)

	held, ok = index_lock_take(index, lock)
	testing.expect(t, ok && index_lock_install(&held, next, &control))
	index_lock_release(&held)
	testing.expect(t, !exists(lock))
	testing.expect_value(t, read(index), "new")
}

@(private = "file")
refuse_memory :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Free, .Free_All: return nil, nil
	}
	(^int)(data)^ += 1
	return nil, .Out_Of_Memory
}

// The commit is published and no allocation succeeds from the sync on. The
// evidence must still name exactly that commit, and the index stays.
@(test)
the_published_hash_survives_an_exhausted_allocator :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	index := path_in(dir, "index")
	defer {
		for name in ([?]string{"index", "index.lock", "HEAD.lock"}) {remove_file(path_in(dir, name))}
		posix.rmdir(cpath(dir))
	}
	testing.expect(t, write_private(index, transmute([]u8)string("old")))
	HEX :: "1234567890abcdef1234567890abcdef12345678"
	oid, good := gs.oid_parse(HEX)
	if !testing.expect(t, good) {return}
	repo := Repo{git_dir = dir, common_dir = dir}
	for later in ([2]bool{false, true}) {
		asked := 0
		r := Run{a = mem.Allocator{refuse_memory, &asked}}
		c := Commit_Run{r = &r, at = {token = "0123"}, repo = &repo, branch = "refs/heads/main", updating = true}
		p := sync_index(&c, oid, later, nil, nil)
		testing.expect(t, asked > 0, "the allocator was never reached")
		testing.expect_value(t, p, refuse(.Index_Not_Updated))
		out: [512]u8
		n, outcome := conclude(&c, 0, p, out[:])
		testing.expect_value(t, outcome, Outcome.Refused)
		text := string(out[:n])
		testing.expectf(t, strings.contains(text, `"reason":"index_not_updated"`), "%s", text)
		testing.expectf(t, strings.contains(text, `"commitHash":"1234567890abcdef1234567890abcdef12345678"`), "%s", text)
		testing.expect(t, !exists(path_in(dir, "index.lock")) && !exists(path_in(dir, "HEAD.lock")))
		data, found := read_bounded(index, 100, context.temp_allocator)
		testing.expect(t, found == .Found && string(data) == "old")
	}
}

// A repeated ticket whose commit the branch holds: act_on is the production
// branch behind scan and relate. From there no allocation succeeds. The stale
// private index goes, and the outcome still names exactly that commit.
@(test)
a_resume_without_memory_keeps_the_confirmed_commit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	index, private := path_in(dir, "index"), path_in(dir, "noko-index-0123")
	defer {
		for name in ([?]string{"index", "index.lock", "noko-index-0123", "noko-index-0123.lock"}) {
			remove_file(path_in(dir, name))
		}
		posix.rmdir(cpath(dir))
	}
	testing.expect(t, write_private(index, transmute([]u8)string("old")))
	HEX :: "1234567890abcdef1234567890abcdef12345678"
	oid, good := gs.oid_parse(HEX)
	if !testing.expect(t, good) {return}
	repo := Repo{git_dir = dir, common_dir = dir}
	for at_tip in ([2]bool{true, false}) {
		testing.expect(t, write_private(private, transmute([]u8)string("stale")))
		asked := 0
		r := Run{a = mem.Allocator{refuse_memory, &asked}}
		out: [512]u8
		c := Commit_Run{
			r = &r, at = {token = "0123", repeated = true}, repo = &repo, branch = "refs/heads/main",
			in_ = {message = "m", files = {"a.txt"}}, out = out[:],
		}
		found := Scan{ok = true, entry = true, contained = true, at_tip = at_tip, chosen = oid}
		size, p := act_on(&c, &found)
		n, outcome := conclude(&c, size, p, out[:])
		text := string(out[:n])
		testing.expectf(t, strings.contains(text, `"commitHash":"` + HEX + `"`), "%s", text)
		if at_tip {
			testing.expect(t, asked > 0, "the sync was never reached")
			testing.expect_value(t, outcome, Outcome.Refused)
			testing.expectf(t, strings.contains(text, `"reason":"index_not_updated"`), "%s", text)
		} else {
			testing.expect_value(t, asked, 0)
			testing.expect_value(t, outcome, Outcome.Done)
			testing.expectf(t, strings.contains(text, `"status":"already-committed"`), "%s", text)
		}
		testing.expect(t, !exists(private), "the stale private index stayed")
		testing.expect(t, !exists(path_in(dir, "noko-index-0123.lock")) && !exists(path_in(dir, "index.lock")))
		data, read := read_bounded(index, 100, context.temp_allocator)
		testing.expect(t, read == .Found && string(data) == "old")
	}
}

@(private = "file")
Rival :: struct {
	lock:     cstring, // lifetime: temporary memory of the test
	replace:  bool, // put a sentinel in place of the held lock
	replaced: bool,
	ran:      int,
	entered:  bool, // the competing exclusive create succeeded
}

@(private = "file")
rival :: proc(ctx: rawptr, point: File_Point, _: posix.FD) -> bool {
	v := (^Rival)(ctx)
	if point != .Stale {return true}
	v.ran += 1
	if v.replace {
		if posix.unlink(v.lock) != .OK {return true}
		fd := posix.open(v.lock, {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd >= 0 {
			v.replaced = posix.write(fd, raw_data(string("theirs")), 6) == 6
			posix.close(fd)
		}
		return true
	}
	fd := posix.open(v.lock, {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd >= 0 {
		v.entered = true
		posix.close(fd)
	}
	return true
}

@(test)
stale_removal_excludes_a_writer_and_needs_its_own_lock :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	private, lock := path_in(dir, "noko-index-0123"), path_in(dir, "noko-index-0123.lock")
	defer {
		remove_file(private)
		remove_file(lock)
		posix.rmdir(cpath(dir))
	}
	testing.expect(t, write_private(private, transmute([]u8)string("stale")))
	v := Rival{lock = cpath(lock)}
	remove_stale_private(private, lock, rival, &v)
	testing.expect_value(t, v.ran, 1)
	testing.expect(t, !v.entered, "a writer got in between the look and the removal")
	testing.expect(t, !exists(private) && !exists(lock))
	// The name is free again afterwards.
	later, free := index_lock_take("", lock)
	testing.expect(t, free)
	index_lock_release(&later)

	testing.expect(t, write_private(private, transmute([]u8)string("stale")))
	before, after: posix.stat_t
	testing.expect_value(t, posix.lstat(cpath(private), &before), posix.result.OK)
	v = {lock = cpath(lock), replace = true}
	remove_stale_private(private, lock, rival, &v)
	testing.expect(t, v.ran == 1 && v.replaced)
	testing.expect_value(t, posix.lstat(cpath(private), &after), posix.result.OK)
	testing.expect(t, after.st_ino == before.st_ino && after.st_dev == before.st_dev)
	data, found := read_bounded(private, 100, context.temp_allocator)
	testing.expect(t, found == .Found && string(data) == "stale")
	data, found = read_bounded(lock, 100, context.temp_allocator)
	testing.expect(t, found == .Found && string(data) == "theirs")
}

@(test)
a_ref_lock_is_exclusive_and_leaves_foreign_locks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	head_lock := path_in(dir, "HEAD.lock")
	// Neither directory exists yet, as for a ref that is only packed.
	ref_lock := path_in(dir, "refs/heads/main.lock")
	defer {
		remove_file(head_lock)
		remove_file(ref_lock)
		for name in ([?]string{"refs/heads", "refs"}) {posix.rmdir(cpath(path_in(dir, name)))}
		posix.rmdir(cpath(dir))
	}
	head_held, head_ok := ref_lock_take(dir, head_lock)
	testing.expect(t, head_ok && exists(head_lock))
	first, ok := ref_lock_take(dir, ref_lock)
	testing.expect(t, ok && exists(ref_lock))
	_, again := ref_lock_take(dir, ref_lock)
	testing.expect(t, !again && index_lock_owned(&first))
	index_lock_release(&first)
	testing.expect(t, !exists(ref_lock))

	// Half a pair: the foreign branch lock stays and ours is given up.
	testing.expect(t, write_private(ref_lock, transmute([]u8)string("theirs")))
	_, second := ref_lock_take(dir, ref_lock)
	testing.expect(t, !second)
	index_lock_release(&head_held)
	testing.expect(t, !exists(head_lock))
	data, found := read_bounded(ref_lock, 100, context.temp_allocator)
	testing.expect(t, found == .Found && string(data) == "theirs")
}

@(test)
a_repeated_attempt_reports_no_unknown_failure :: proc(t: ^testing.T) {
	out: [256]u8
	try :: proc(out: []u8, repeated, started, known, updating: bool, p: Problem) -> Outcome {
		r := Run{started = started}
		_, o := finish(&r, {repeated = repeated}, .Commit, p, known, updating, out)
		return o
	}
	testing.expect_value(t, try(out[:], false, true, false, false, refuse(.Staged)), Outcome.Refused)
	testing.expect_value(t, try(out[:], true, true, false, false, refuse(.Staged)), Outcome.Lost)
	testing.expect_value(t, try(out[:], true, true, true, false, refuse(.Staged)), Outcome.Refused)
	testing.expect_value(t, try(out[:], false, true, true, false, {kind = .Lost}), Outcome.Lost)
	testing.expect_value(t, try(out[:], false, true, true, false, {kind = .Stopped}), Outcome.Stopped)
	testing.expect_value(t, try(out[:], false, false, false, false, {kind = .Not_Launched}), Outcome.Not_Launched)
	testing.expect_value(t, try(out[:], true, false, false, false, {kind = .Not_Launched}), Outcome.Lost)
	testing.expect_value(t, try(out[:], false, true, false, false, {kind = .Not_Launched}), Outcome.Refused)
	testing.expect_value(t, try(out[:], false, false, false, false, refuse(.Memory)), Outcome.Not_Launched)
	testing.expect_value(t, try(out[:], false, true, true, true, refuse(.Memory)), Outcome.Lost)
	testing.expect_value(t, try(out[:], false, true, false, false, refuse(.Memory)), Outcome.Refused)
}

@(test)
only_admitted_helpers_reach_git :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	r := Run{a = mem.dynamic_arena_allocator(&arena)}
	entries := []gs.User_Entry{
		{"credential.helper", "!sh -c evil"},
		{"credential.helper", "osxkeychain"},
		{"credential.https://other.example.helper", "osxkeychain"},
		{"credential.helper", "!/opt/homebrew/bin/gh auth git-credential"},
		{"http.sslcainfo", "/ca"},
	}
	kept, have, p := admitted_entries(&r, entries, "/no/such/exec", "https://host.example/r", "host.example", true)
	testing.expect(t, p.kind == .Go && have && len(kept) == 3)
	for e in kept {testing.expect(t, !strings.has_prefix(e.value, "!"))}
	// An empty value resets the list, as in git.
	_, have, _ = admitted_entries(&r, {{"credential.helper", "osxkeychain"}, {"credential.helper", ""}},
		"/no/such/exec", "https://host.example/r", "host.example", true)
	testing.expect(t, !have)
	// A helper of another URL does not count, and SSH keeps none.
	_, have, _ = admitted_entries(&r, {{"credential.https://other.example.helper", "osxkeychain"}}, "/no/such/exec",
		"https://host.example/r", "host.example", true)
	testing.expect(t, !have)
	kept, have, _ = admitted_entries(&r, entries, "/no/such/exec", "git@host.example:r", "host.example", false)
	testing.expect(t, !have && len(kept) == 1)
}

@(private = "file")
unlimited :: proc() -> Copy_Control {
	return {begun = start_tick(), limit = time.Hour}
}

@(private = "file")
Fail_At :: struct {n, fail: int}

@(private = "file")
fail_at :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	state := (^Fail_At)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.n += 1
		if state.n == state.fail {return nil, .Out_Of_Memory}
	}
	next := context.temp_allocator
	return next.procedure(next.data, mode, size, alignment, old_memory, old_size, loc)
}

// A request with an empty new id would delete the branch.
@(test)
an_update_request_names_both_commits_or_is_not_made :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for width in ([2]int{40, 64}) {
		made_hex := strings.repeat("a", width, context.temp_allocator)
		parent_hex := strings.repeat("b", width, context.temp_allocator)
		made, ok1 := gs.oid_parse(made_hex)
		parent, ok2 := gs.oid_parse(parent_hex)
		if !testing.expect(t, ok1 && ok2) {return}
		want := strings.concatenate({"start\x00option no-deref\x00update refs/heads/main\x00", made_hex, "\x00",
			parent_hex, "\x00prepare\x00commit\x00"}, context.temp_allocator)
		// The three texts of the request are the only allocations: no id is copied.
		for fail in 0 ..= 4 {
			state := Fail_At{fail = fail}
			r := Run{a = mem.Allocator{fail_at, &state}}
			c := Commit_Run{r = &r, at = {token = "0123"}, branch = "refs/heads/main", parent = parent}
			u, built := update_request(&c, &made)
			if fail >= 1 && fail <= 3 {
				testing.expectf(t, !built && u == {}, "width %d, allocation %d: %v", width, fail, u)
				continue
			}
			testing.expect(t, built)
			testing.expect_value(t, state.n, 3)
			testing.expect_value(t, u.transaction, want)
			testing.expect_value(t, u.message, "noko-git-step:0123")
			testing.expect_value(t, u.revision, "refs/heads/main^{commit}")
		}
	}
}

@(private = "file")
Change :: enum u8 {None, Grow, Truncate, Replace, Stop, Expire}

@(private = "file")
Drift :: struct {
	change:      Change,
	path, other: cstring, // lifetime: temporary memory of the test
	control:     ^Copy_Control, // lifetime: the test's local
	cut:         int, // the size after Truncate
	applied:     bool,
	stopped:     bool,
	written:     i64, // the largest size the written file had
}

// Applies the change once, at Sampled for a read and at the first Chunk for a copy.
@(private = "file")
drift :: proc(ctx: rawptr, point: File_Point, fd: posix.FD) -> bool {
	d := (^Drift)(ctx)
	if point == .Chunk {
		st: posix.stat_t
		if posix.fstat(fd, &st) == .OK {d.written = max(d.written, i64(st.st_size))}
	}
	if d.applied || point != .Sampled && point != .Chunk {return true}
	// A copy also passes Sampled; its change waits for the first chunk.
	if point == .Sampled && d.control != nil {return true}
	d.applied = true
	switch d.change {
	case .None:
	case .Grow:
		out := posix.open(d.path, {.WRONLY, .APPEND, .CLOEXEC})
		if out >= 0 {
			extra := [4]u8{'m', 'o', 'r', 'e'}
			posix.write(out, raw_data(extra[:]), len(extra))
			posix.close(out)
		}
	case .Truncate: posix.truncate(d.path, posix.off_t(d.cut))
	case .Replace:  posix.rename(d.other, d.path)
	case .Stop:     d.stopped = true
	case .Expire:   d.control.limit = 0
	}
	return true
}

@(private = "file")
drift_stopped :: proc(ctx: rawptr) -> bool {
	return (^Drift)(ctx).stopped
}

// size bytes of a fixed pattern. false leaves nothing: an empty source would
// let every copy of it pass.
@(private = "file")
patterned :: proc(size: int, a: mem.Allocator) -> ([]u8, bool) {
	body, err := make([]u8, size, a)
	if err != nil {return nil, false}
	for &b, i in body {b = u8(i % 251)}
	return body, true
}

@(private = "file")
no_body :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
a_refused_copy_source_is_reported :: proc(t: ^testing.T) {
	body, filled := patterned(3 * 32768 + 100, mem.Allocator{no_body, nil})
	testing.expect(t, !filled && body == nil)
}

@(test)
an_index_copy_is_bound_to_the_sampled_file :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	from, to, other := path_in(dir, "index"), path_in(dir, "copy"), path_in(dir, "other")
	defer {
		for name in ([?]string{"index", "copy", "other"}) {remove_file(path_in(dir, name))}
		posix.rmdir(cpath(dir))
	}
	// Three chunks of 32768 bytes and a rest.
	SIZE :: 3 * 32768 + 100
	body, filled := patterned(SIZE, context.temp_allocator)
	if !testing.expect(t, filled) {return}
	for change in Change {
		testing.expect(t, write_private(from, body))
		testing.expect(t, write_private(other, body))
		control := unlimited()
		d := Drift{change = change, path = cpath(from), other = cpath(other), control = &control, cut = 32768}
		control.probe, control.probe_ctx = drift, &d
		control.cancelled, control.ctx = drift_stopped, &d
		result := copy_index(from, to, &control)
		want := Copy_Result.Changed
		#partial switch change {
		case .None:   want = .Done
		case .Stop:   want = .Stopped
		case .Expire: want = .Expired
		}
		testing.expectf(t, result == want, "%v: %v", change, result)
		testing.expectf(t, d.written <= SIZE, "%v wrote %d", change, d.written)
		if change == .Stop || change == .Expire {testing.expect_value(t, d.written, i64(32768))}
		testing.expectf(t, exists(to) == (want == .Done), "%v left a partial copy", change)
		if want != .Done {continue}
		copied, found := read_bounded(to, SIZE, context.temp_allocator)
		testing.expect(t, found == .Found && string(copied) == string(body))
		a, b: posix.stat_t
		testing.expect(t, posix.stat(cpath(from), &a) == .OK && posix.stat(cpath(to), &b) == .OK)
		testing.expect(t, a.st_mtim.tv_sec == b.st_mtim.tv_sec && a.st_mtim.tv_nsec == b.st_mtim.tv_nsec)
	}
	// Only a regular file is an index.
	testing.expect_value(t, posix.mkdir(cpath(path_in(dir, "sub")), {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)
	control := unlimited()
	testing.expect_value(t, copy_index(path_in(dir, "sub"), to, &control), Copy_Result.Failed)
	posix.rmdir(cpath(path_in(dir, "sub")))
}

// A prefix that ends after a whole stanza parses, so the reader must refuse it.
@(test)
a_configuration_that_changes_while_read_is_refused :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	path, other := path_in(dir, "config"), path_in(dir, "other")
	defer {
		for name in ([?]string{"config", "other"}) {remove_file(path_in(dir, name))}
		posix.rmdir(cpath(dir))
	}
	FIRST :: "[core]\n\trepositoryformatversion = 0\n"
	TEXT :: FIRST + "[user]\n\tname = A\n\temail = a@example.invalid\n"
	for change in ([4]Change{.None, .Truncate, .Grow, .Replace}) {
		testing.expect(t, write_private(path, transmute([]u8)string(TEXT)))
		testing.expect(t, write_private(other, transmute([]u8)string(TEXT)))
		d := Drift{change = change, path = cpath(path), other = cpath(other), cut = len(FIRST)}
		data, found := read_bounded(path, len(TEXT) + 64, context.temp_allocator, drift, &d)
		testing.expectf(t, d.applied, "%v: the point was not reached", change)
		if change == .None {
			testing.expect(t, found == .Found && string(data) == TEXT)
		} else {
			testing.expectf(t, found == .Refused && data == nil, "%v: %v", change, found)
		}
		// Admission stops on the same refusal, before any git call.
		testing.expect(t, write_private(path, transmute([]u8)string(TEXT)))
		testing.expect(t, write_private(other, transmute([]u8)string(TEXT)))
		d.applied = false
		r := Run{a = context.temp_allocator, probe = drift, probe_ctx = &d}
		config: gs.Repo_Config
		p := admit_config(&r, path, false, true, &config)
		testing.expectf(t, p == (Problem{} if change == .None else refuse(.Repository_Config)), "%v: %v", change, p)
		testing.expect(t, !r.started)
	}
	// Absence alone is optional; an oversized or linked file is not.
	config: gs.Repo_Config
	r := Run{a = context.temp_allocator}
	testing.expect_value(t, admit_config(&r, path_in(dir, "none"), false, true, &config), Problem{})
	_, found := read_bounded(path, len(TEXT), context.temp_allocator)
	testing.expect_value(t, found, Look.Found)
	_, found = read_bounded(path, len(TEXT) - 1, context.temp_allocator)
	testing.expect_value(t, found, Look.Refused)
}

@(private = "file")
Watch :: struct {
	lock:          cstring, // lifetime: temporary memory of the test
	fail:          File_Point,
	failing:       bool,
	seen:          int,
	wider:         bool, // a group or other bit was seen on the lock
}

@(private = "file")
watch :: proc(ctx: rawptr, point: File_Point, _: posix.FD) -> bool {
	w := (^Watch)(ctx)
	st: posix.stat_t
	if posix.lstat(w.lock, &st) == .OK {
		w.seen += 1
		if transmute(posix._mode_t)st.st_mode & 0o077 != 0 {w.wider = true}
	}
	return !w.failing || point != w.fail
}

// The umask is process wide; verify:git-steps runs these tests on one thread.
@(test)
the_index_lock_is_private_until_it_is_the_index :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	old := posix.umask({.IWGRP, .IWOTH})
	defer posix.umask(old)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	index, lock, next := path_in(dir, "index"), path_in(dir, "index.lock"), path_in(dir, "next")
	defer {
		for name in ([?]string{"index", "index.lock", "next"}) {remove_file(path_in(dir, name))}
		posix.rmdir(cpath(dir))
	}
	mode_of :: proc(path: string) -> posix._mode_t {
		st: posix.stat_t
		if posix.lstat(cpath(path), &st) != .OK {return 0o7777}
		return transmute(posix._mode_t)st.st_mode & 0o777
	}
	// What git writes under this umask.
	successor :: proc(t: ^testing.T, next: string) {
		testing.expect(t, write_private(next, transmute([]u8)string("new")))
		testing.expect_value(t, posix.chmod(cpath(next), {.IRUSR, .IWUSR, .IRGRP, .IROTH}), posix.result.OK)
	}
	// The shared bits of an existing index stay, and a new index gets git's.
	for prior in ([3]posix._mode_t{0o600, 0o664, 0}) {
		remove_file(index)
		if prior != 0 {
			testing.expect(t, write_private(index, transmute([]u8)string("old")))
			testing.expect_value(t, posix.chmod(cpath(index), transmute(posix.mode_t)prior), posix.result.OK)
		}
		successor(t, next)
		held, ok := index_lock_take(index, lock)
		if !testing.expect(t, ok) {return}
		testing.expect_value(t, mode_of(lock), posix._mode_t(0o600))
		w := Watch{lock = cpath(lock)}
		control := unlimited()
		control.probe, control.probe_ctx = watch, &w
		testing.expect(t, index_lock_install(&held, next, &control))
		index_lock_release(&held)
		testing.expect(t, w.seen >= 2 && !w.wider)
		testing.expect_value(t, mode_of(index), prior if prior != 0 else posix._mode_t(0o644))
	}
	// Failed metadata or chmod leaves the index as it is and no lock behind.
	for point in ([2]File_Point{.Metadata, .Chmod}) {
		testing.expect(t, write_private(index, transmute([]u8)string("old")))
		successor(t, next)
		held, ok := index_lock_take(index, lock)
		if !testing.expect(t, ok) {return}
		w := Watch{lock = cpath(lock), fail = point, failing = true}
		control := unlimited()
		control.probe, control.probe_ctx = watch, &w
		testing.expect(t, !index_lock_install(&held, next, &control))
		index_lock_release(&held)
		data, found := read_bounded(index, 100, context.temp_allocator)
		testing.expect(t, found == .Found && string(data) == "old")
		testing.expect_value(t, mode_of(index), posix._mode_t(0o600))
		testing.expect(t, !exists(lock))
	}
}

@(private = "file")
Script_Kind :: enum u8 {Stop_After_Interrupt, Expire_After_Prefix, Retry}

// The writes of one copy, scripted inside the real write loop.
@(private = "file")
Script :: struct {
	kind:    Script_Kind,
	control: ^Copy_Control, // lifetime: the test's local
	stopped: bool,
	calls:   int,
}

@(private = "file")
PREFIX :: 3

@(private = "file")
scripted :: proc(ctx: rawptr, fd: posix.FD, data: []u8) -> (int, posix.Errno) {
	s := (^Script)(ctx)
	s.calls += 1
	count := len(data)
	switch s.kind {
	case .Stop_After_Interrupt:
		// A second attempt is the defect.
		if s.calls > 1 {return -1, .EIO}
		s.stopped = true
		return -1, .EINTR
	case .Expire_After_Prefix:
		if s.calls > 1 {return -1, .EIO}
		s.control.limit = 0
		count = PREFIX
	case .Retry:
		if s.calls == 1 {return -1, .EINTR}
		if s.calls == 2 {count = PREFIX}
	}
	n := posix.write(fd, raw_data(data), uint(count))
	return int(n), posix.errno() if n < 0 else .NONE
}

@(private = "file")
script_stopped :: proc(ctx: rawptr) -> bool {
	return (^Script)(ctx).stopped
}

@(private = "file")
scripted_control :: proc(s: ^Script, control: ^Copy_Control) {
	control^ = unlimited()
	control.write, control.write_ctx = scripted, s
	control.cancelled, control.ctx = script_stopped, s
	s.control = control
}

// The limits hold before every write, also after EINTR and a short write.
@(test)
a_write_is_not_retried_past_its_limits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [1024]u8
	dir, made := scratch(&buf)
	if !testing.expect(t, made) {return}
	from, to := path_in(dir, "next"), path_in(dir, "copy")
	index, lock := path_in(dir, "index"), path_in(dir, "index.lock")
	defer {
		for name in ([?]string{"next", "copy", "index", "index.lock"}) {remove_file(path_in(dir, name))}
		posix.rmdir(cpath(dir))
	}
	TEXT :: "the successor index"
	testing.expect(t, write_private(from, transmute([]u8)string(TEXT)))
	read :: proc(path: string) -> string {
		data, found := read_bounded(path, 100, context.temp_allocator)
		return string(data) if found == .Found else "-"
	}
	Row :: struct {kind: Script_Kind, result: Copy_Result, calls: int, written: string}
	rows := [3]Row{
		{.Stop_After_Interrupt, .Stopped, 1, ""},
		{.Expire_After_Prefix, .Expired, 1, TEXT[:PREFIX]},
		{.Retry, .Done, 3, TEXT},
	}
	for row in rows {
		// The loop itself: exactly the bytes of the attempts that were allowed.
		remove_file(to)
		fd := posix.open(cpath(to), {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
		if !testing.expect(t, fd >= 0) {return}
		s := Script{kind = row.kind}
		control: Copy_Control
		scripted_control(&s, &control)
		testing.expect_value(t, write_fully(fd, transmute([]u8)string(TEXT), &control), row.result)
		posix.close(fd)
		testing.expect_value(t, s.calls, row.calls)
		testing.expect_value(t, read(to), row.written)

		// Preparation: no partial copy is left.
		s = {kind = row.kind}
		scripted_control(&s, &control)
		testing.expect_value(t, copy_index(from, to, &control), row.result)
		testing.expect_value(t, s.calls, row.calls)
		testing.expect_value(t, read(to), TEXT if row.result == .Done else "-")

		// Settlement: the old index stays and our lock can be released.
		remove_file(index)
		testing.expect(t, write_private(index, transmute([]u8)string("old")))
		held, ok := index_lock_take(index, lock)
		if !testing.expect(t, ok) {return}
		s = {kind = row.kind}
		scripted_control(&s, &control)
		testing.expect_value(t, index_lock_install(&held, from, &control), row.result == .Done)
		index_lock_release(&held)
		testing.expect_value(t, s.calls, row.calls)
		testing.expect_value(t, read(index), TEXT if row.result == .Done else "old")
		testing.expect(t, !exists(lock))
	}
}
