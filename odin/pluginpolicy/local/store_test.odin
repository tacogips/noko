#+test
#+build darwin
package pluginpolicy_local

// Native tests over private fixtures under the current directory's .raven.
// Run from a fresh fixture directory that already holds `.raven`.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import policy ".."

@(private = "file")
Fixture :: struct {
	base_buf, work_buf, file_buf: [PATH_CAP + 1]u8,
	root, base, work:             string,
}

@(private = "file")
fixture :: proc(t: ^testing.T, f: ^Fixture, name: string) -> bool {
	resolved: [posix.PATH_MAX + 1]u8
	got := posix.realpath(".raven", raw_data(resolved[:]))
	if !testing.expect(t, got != nil, "run from a directory holding .raven") {return false}
	f.root = fmt.aprintf("%s/%s-%d", string(got), name, int(posix.getpid()))
	f.base = fmt.bprintf(f.base_buf[:PATH_CAP], "%s/xdg", f.root)
	f.work = fmt.bprintf(f.work_buf[:PATH_CAP], "%s/work", f.root)
	for dir in ([]string{f.root, f.base, f.work}) {
		c := strings.clone_to_cstring(dir)
		defer delete(c)
		if !testing.expect(t, posix.mkdir(c, transmute(posix.mode_t)u16(0o700)) == .OK, dir) {return false}
	}
	return true
}

@(private = "file")
roots :: proc(f: ^Fixture) -> Roots {
	return {f.base, f.work, f.root}
}

@(private = "file")
edit :: proc(f: ^Fixture, r: policy.Request, a := context.allocator) -> (policy.Refusal, Error) {
	s, e := prepare(roots(f), r.scope, a)
	if e != .None {return .None, e}
	defer destroy_snapshot(&s)
	return commit(roots(f), r, s, a)
}

@(private = "file")
shown :: proc(t: ^testing.T, f: ^Fixture, want: string) {
	text, e := show(roots(f), context.allocator)
	defer delete(text)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, text, want)
}

@(private = "file")
config_path :: proc(f: ^Fixture) -> cstring {
	n := len(fmt.bprintf(f.file_buf[:PATH_CAP], "%s/noko/config.toml", f.base))
	f.file_buf[n] = 0
	return cstring(&f.file_buf[0])
}

@(private = "file")
release_fixture :: proc(f: ^Fixture) {
	delete(f.root)
}

@(test)
edits_persist_and_stale_snapshots_lose :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f, "stale") {return}
	defer release_fixture(&f)
	shown(t, &f, "[plugin.exec]\n\n")

	held, e := prepare(roots(&f), .User, context.allocator)
	testing.expect_value(t, e, Error.None)
	defer destroy_snapshot(&held)
	_, first := edit(&f, {op = .Deny, operand = "delete"})
	testing.expect_value(t, first, Error.None)
	_, late := commit(roots(&f), {op = .Deny, operand = "writer"}, held, context.allocator)
	testing.expect_value(t, late, Error.Stale)
	shown(t, &f, "[plugin.exec]\ndenied_commands = [\"delete\"]\n\n")

	// A rewrite with equal bytes still replaces the file identity.
	same, se := prepare(roots(&f), .User, context.allocator)
	testing.expect_value(t, se, Error.None)
	defer destroy_snapshot(&same)
	_, again := edit(&f, {op = .Deny, operand = "delete"})
	testing.expect_value(t, again, Error.None)
	_, replaced := commit(roots(&f), {op = .Deny, operand = "writer"}, same, context.allocator)
	testing.expect_value(t, replaced, Error.Stale)
}

@(test)
refusals_and_unsafe_files_change_nothing :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f, "unsafe") {return}
	defer release_fixture(&f)
	refusal, e := edit(&f, {op = .Allow, scope = .Project, operand = "writer"})
	testing.expect_value(t, refusal, policy.Refusal.Project_Relax)
	testing.expect_value(t, e, Error.None)
	absent, pe := prepare(roots(&f), .Project, context.allocator)
	defer destroy_snapshot(&absent)
	testing.expect(t, pe == .None && !absent.dir_present)

	_, made := edit(&f, {op = .Deny, operand = "delete"})
	testing.expect_value(t, made, Error.None)
	path := config_path(&f)
	testing.expect(t, posix.chmod(path, transmute(posix.mode_t)u16(0o644)) == .OK)
	_, wide := edit(&f, {op = .Deny, operand = "writer"})
	testing.expect_value(t, wide, Error.Unsafe_Path)
	testing.expect(t, posix.chmod(path, transmute(posix.mode_t)u16(0o600)) == .OK)
	shown(t, &f, "[plugin.exec]\ndenied_commands = [\"delete\"]\n\n")
}

@(test)
swapped_directories_refuse_the_held_snapshot :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f, "swap") {return}
	defer release_fixture(&f)
	_, made := edit(&f, {op = .Deny, operand = "delete"})
	testing.expect_value(t, made, Error.None)
	held, e := prepare(roots(&f), .User, context.allocator)
	testing.expect_value(t, e, Error.None)
	defer destroy_snapshot(&held)

	live := fmt.ctprintf("%s/noko", f.base)
	aside := fmt.ctprintf("%s/aside", f.base)
	// The same file moves into a new directory, so only directory identity differs.
	if !testing.expect(t, posix.rename(live, aside) == 0) {return}
	if !testing.expect(t, posix.mkdir(live, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	if !testing.expect(t, posix.rename(fmt.ctprintf("%s/aside/config.toml", f.base), fmt.ctprintf("%s/noko/config.toml", f.base)) == 0) {return}
	_, swapped := commit(roots(&f), {op = .Deny, operand = "writer"}, held, context.allocator)
	testing.expect_value(t, swapped, Error.Stale)
	shown(t, &f, "[plugin.exec]\ndenied_commands = [\"delete\"]\n\n")

	// A link in place of the private directory is never followed.
	linked, le := prepare(roots(&f), .User, context.allocator)
	testing.expect_value(t, le, Error.None)
	defer destroy_snapshot(&linked)
	real := fmt.ctprintf("%s/real", f.base)
	if !testing.expect(t, posix.rename(live, real) == 0) {return}
	if !testing.expect(t, posix.symlink(real, live) == .OK) {return}
	_, followed := commit(roots(&f), {op = .Deny, operand = "writer"}, linked, context.allocator)
	testing.expect_value(t, followed, Error.Unsafe_Path)

	// Restored: the next authorized edit persists.
	if !testing.expect(t, posix.unlink(live) == .OK) {return}
	if !testing.expect(t, posix.rename(real, live) == 0) {return}
	_, restored := edit(&f, {op = .Deny, operand = "writer"})
	testing.expect_value(t, restored, Error.None)
	shown(t, &f, "[plugin.exec]\ndenied_commands = [\"delete\", \"writer\"]\n\n")
}

@(test)
allocation_failure_keeps_the_prior_bytes :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f, "memory") {return}
	defer release_fixture(&f)
	_, made := edit(&f, {op = .Deny, operand = "delete"})
	testing.expect_value(t, made, Error.None)
	completed := false
	for budget in 0 ..< 200 {
		failing := Failing{context.allocator, budget}
		a := runtime.Allocator{failing_proc, &failing}
		_, e := edit(&f, {op = .Deny, operand = "writer"}, a)
		if e == .None {
			completed = true
			break
		}
		testing.expect_value(t, e, Error.Memory)
		shown(t, &f, "[plugin.exec]\ndenied_commands = [\"delete\"]\n\n")
	}
	testing.expect(t, completed)
	shown(t, &f, "[plugin.exec]\ndenied_commands = [\"delete\", \"writer\"]\n\n")
}

@(private = "file")
Failing :: struct {
	parent: runtime.Allocator,
	left:   int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.parent.procedure(f.parent.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
toml_subset_round_trips_and_refuses_the_rest :: proc(t: ^testing.T) {
	doc, e := parse_document("# c\nz = 1\n[b]\ny = 'q\"'\nlist = [\n  -2, # c\n  true,\n]\n[a.b]\n", context.allocator)
	testing.expect_value(t, e, Error.None)
	defer destroy_table(doc, context.allocator)
	out, re := render_document(doc, context.allocator)
	testing.expect_value(t, re, Error.None)
	defer delete(out)
	testing.expect_value(t, string(out[:]), "z = 1\n\n[a.b]\n\n[b]\nlist = [-2, true]\ny = \"q\\\"\"\n")
	for bad in ([]string {
		"a = 1\na = 2\n", "[a]\n[a]\n", "a = 1\n[a]\n", "a.b = 1\n", "a = {}\n", "[[a]]\n", "a = 1.5\n",
		"a = 01\n", "a = 2026-01-01\n", "a = \"\"\"x\"\"\"\n", "a = truex\n", "a = \"x\n", "a\n", "a = 1 b = 2\n",
		"a = [1 2]\n", "a = \"\\q\"\n", "a = 1\r", "a = 99999999999999999999\n", "\xff = 1\n",
	}) {
		rejected, be := parse_document(bad, context.allocator)
		testing.expect(t, be == .Invalid_Document && rejected == nil, bad)
	}
}

when FAULTS {
	@(test)
	failed_publication_reports_and_preserves :: proc(t: ^testing.T) {
		f: Fixture
		if !fixture(t, &f, "faults") {return}
		defer release_fixture(&f)
		_, made := edit(&f, {op = .Deny, operand = "delete"})
		testing.expect_value(t, made, Error.None)
		for fault in ([]Fault{.Write, .File_Sync, .Rename}) {
			inject_fault(fault)
			_, e := edit(&f, {op = .Deny, operand = "writer"})
			testing.expect_value(t, e, Error.IO)
			// The failed writer removed its own staging file.
			info: posix.stat_t
			stage := fmt.ctprintf("%s/noko/.plugin-config.stage.%d.0", f.base, int(posix.getpid()))
			testing.expect(t, posix.lstat(stage, &info) != .OK, "staging file remains")
			shown(t, &f, "[plugin.exec]\ndenied_commands = [\"delete\"]\n\n")
		}
		inject_fault(.Dir_Sync)
		_, uncertain := edit(&f, {op = .Deny, operand = "writer"})
		testing.expect_value(t, uncertain, Error.Uncertain)
		shown(t, &f, "[plugin.exec]\ndenied_commands = [\"delete\", \"writer\"]\n\n")
	}
}
