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
