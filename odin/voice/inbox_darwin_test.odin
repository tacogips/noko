#+test
package voice

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Every test works below a fresh private directory in the run's TMPDIR.
@(private = "file")
scratch :: proc(t: ^testing.T) -> string {
	base, err := os.make_directory_temp("", "voice-test-*", context.temp_allocator)
	testing.expect(t, err == nil)
	real: Path
	name := strings.clone_to_cstring(base, context.temp_allocator)
	testing.expect(t, path_resolve(name, &real))
	return strings.clone(path_string(&real), context.temp_allocator)
}

@(private = "file")
count_entries :: proc(dir: string) -> int {
	stream := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if stream == nil {return -1}
	defer posix.closedir(stream)
	n := 0
	for {
		item := posix.readdir(stream)
		if item == nil {return n}
		name := string(cstring(&item.d_name[0]))
		if name != "." && name != ".." {n += 1}
	}
}

@(private = "file")
exists :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
}

@(private = "file")
mode_of :: proc(path: string) -> u16 {
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK {return 0}
	return (transmute(u16)st.st_mode) & 0o777
}

@(private = "file")
join :: proc(a, b: string) -> string {
	return fmt.tprintf("%s/%s", a, b)
}

@(test)
inbox_publishes_private_files :: proc(t: ^testing.T) {
	root := scratch(t)
	box := Inbox{path = join(root, "a/inbox"), retention = retention_of(0)}
	final: Path
	testing.expect_value(t, inbox_commit(&box, "voice-1-1.wav", {1, -1}, &final), Inbox_Error.None)
	testing.expect_value(t, path_string(&final), join(box.path, "voice-1-1.wav"))
	testing.expect_value(t, mode_of(box.path), u16(0o700))
	testing.expect_value(t, mode_of(path_string(&final)), u16(0o600))
	data, err := os.read_entire_file(path_string(&final), context.temp_allocator)
	testing.expect(t, err == nil)
	want, ok := wav_bytes({1, -1}, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, string(data), string(want))
	// A collision keeps the published bytes.
	testing.expect_value(t, inbox_commit(&box, "voice-1-1.wav", {7}, &final), Inbox_Error.Collision)
	testing.expect_value(t, count_entries(box.path), 1)
	after, again := os.read_entire_file(join(box.path, "voice-1-1.wav"), context.temp_allocator)
	testing.expect(t, again == nil)
	testing.expect_value(t, string(after), string(want))
}

@(test)
inbox_failures_leave_state_unchanged :: proc(t: ^testing.T) {
	root := scratch(t)
	final: Path
	for fault in ([]Fault{.Short_Write, .Sync, .Publish}) {
		fresh := Inbox{path = join(root, "new/inbox"), retention = retention_of(600), fault = fault}
		testing.expect_value(t, inbox_commit(&fresh, "voice-f.wav", {1}, &final), Inbox_Error.Write_Failed)
		testing.expect(t, !exists(join(root, "new")))
	}
	kept := Inbox{path = join(root, "kept"), retention = retention_of(600)}
	testing.expect_value(t, inbox_commit(&kept, "voice-a.wav", {1}, &final), Inbox_Error.None)
	kept.fault = .Short_Write
	testing.expect_value(t, inbox_commit(&kept, "voice-b.wav", {2}, &final), Inbox_Error.Write_Failed)
	testing.expect_value(t, count_entries(kept.path), 1)
	// A directory sync failure is after publication and is reported as such.
	kept.fault = .Directory_Sync
	testing.expect_value(t, inbox_commit(&kept, "voice-c.wav", {3}, &final), Inbox_Error.Published)
	testing.expect(t, exists(join(kept.path, "voice-c.wav")))
}

@(test)
inbox_refuses_before_creating :: proc(t: ^testing.T) {
	root := scratch(t)
	final: Path
	zero := Inbox{path = join(root, "inbox"), retention = Retention{max_count = 0}}
	testing.expect_value(t, inbox_commit(&zero, "voice-a.wav", {1}, &final), Inbox_Error.Invalid)
	named := Inbox{path = join(root, "inbox"), retention = retention_of(1)}
	testing.expect_value(t, inbox_commit(&named, "voice-../a.wav", {1}, &final), Inbox_Error.Invalid)
	testing.expect(t, !exists(join(root, "inbox")))

	// A link and a shared directory are refused and left alone.
	real := join(root, "real")
	testing.expect_value(t, posix.mkdir(strings.clone_to_cstring(real, context.temp_allocator), transmute(posix.mode_t)u16(0o700)), posix.result.OK)
	linked := join(root, "link")
	testing.expect_value(t, posix.symlink(strings.clone_to_cstring(real, context.temp_allocator), strings.clone_to_cstring(linked, context.temp_allocator)), posix.result.OK)
	through := Inbox{path = linked, retention = retention_of(1)}
	testing.expect_value(t, inbox_commit(&through, "voice-a.wav", {1}, &final), Inbox_Error.Unsafe)
	testing.expect_value(t, count_entries(real), 0)
	testing.expect_value(t, posix.chmod(strings.clone_to_cstring(real, context.temp_allocator), transmute(posix.mode_t)u16(0o750)), posix.result.OK)
	shared := Inbox{path = real, retention = retention_of(1)}
	testing.expect_value(t, inbox_commit(&shared, "voice-a.wav", {1}, &final), Inbox_Error.Unsafe)
	testing.expect_value(t, count_entries(real), 0)
}

@(test)
inbox_prunes_by_count_and_keeps_strangers :: proc(t: ^testing.T) {
	root := scratch(t)
	box := Inbox{path = join(root, "inbox"), retention = Retention{max_age_ns = 3600 * 1_000_000_000, max_count = 1}}
	final: Path
	testing.expect_value(t, inbox_commit(&box, "voice-a.wav", {1}, &final), Inbox_Error.None)
	testing.expect(t, os.write_entire_file(join(box.path, "notes.txt"), "keep") == nil)
	testing.expect_value(t, inbox_commit(&box, "voice-b.wav", {1}, &final), Inbox_Error.None)
	testing.expect(t, !exists(join(box.path, "voice-a.wav")))
	testing.expect(t, exists(join(box.path, "voice-b.wav")))
	testing.expect(t, exists(join(box.path, "notes.txt")))
}

@(test)
helper_ownership_rule :: proc(t: ^testing.T) {
	testing.expect(t, helper_file_ok(true, 0o755, 501, 501))
	testing.expect(t, helper_file_ok(true, 0o644, 0, 501))
	testing.expect(t, !helper_file_ok(true, 0o755, 502, 501))
	testing.expect(t, !helper_file_ok(true, 0o775, 501, 501))
	testing.expect(t, !helper_file_ok(true, 0o757, 501, 501))
	testing.expect(t, !helper_file_ok(false, 0o755, 501, 501))
}
