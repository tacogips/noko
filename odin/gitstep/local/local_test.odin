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

	testing.expect(t, copy_index(file, path_in(dir, "copy")))
	copied, _ := read_bounded(path_in(dir, "copy"), 100, context.temp_allocator)
	testing.expect_value(t, string(copied), "hello")
	// A missing index leaves no copy behind.
	testing.expect(t, copy_index(path_in(dir, "none"), path_in(dir, "copy")))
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
	testing.expect(t, !index_lock_install(&held, next))
	index_lock_release(&held)
	testing.expect_value(t, read(lock), "theirs")
	testing.expect_value(t, read(index), "old")
	remove_file(lock)

	held, ok = index_lock_take(index, lock)
	testing.expect(t, ok && index_lock_install(&held, next))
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
