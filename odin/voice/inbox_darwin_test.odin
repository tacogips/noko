#+test
package voice

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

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

// The number of names in dir, or -1 unless the listing is complete.
@(private = "file")
count_entries :: proc(dir: string) -> int {
	stream := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if stream == nil {return -1}
	n := 0
	for {
		posix.errno(posix.Errno.NONE)
		item := posix.readdir(stream)
		if item == nil {break}
		name := string(cstring(&item.d_name[0]))
		if name != "." && name != ".." {n += 1}
	}
	failed := posix.errno() != .NONE
	if posix.closedir(stream) != .OK || failed {return -1}
	return n
}

// Counts the steps of commits and fails the chosen one.
@(private = "file")
Watch :: struct {
	counts:            [Inbox_Step]int,
	fail:              Maybe(Inbox_Step),
	// Removes each entry just before its metadata lookup.
	vanish:            string, // the name to remove, empty for none
	// At the writer close, moves the stage away and puts another file there.
	substitute:        string, // the inbox path, empty for none
	substituted_stage: string, // lifetime: the temporary allocator of the test
}

@(private = "file")
watch :: proc(data: rawptr, step: Inbox_Step, dir: i32, name: cstring) -> posix.Errno {
	w := (^Watch)(data)
	w.counts[step] += 1
	if step == .Entry_Stat && w.vanish != "" && string(name) == w.vanish {
		_ = c_unlinkat(dir, name, 0)
	}
	if step == .Writer_Close && w.substitute != "" {
		w.substituted_stage = fmt.aprintf("%s/%s", w.substitute, string(name), allocator = context.temp_allocator)
		if os.rename(w.substituted_stage, fmt.tprintf("%s/moved", w.substitute)) != nil ||
		   os.write_entire_file(w.substituted_stage, "other") != nil {
			return .EIO
		}
	}
	// The late failure: a listing fails where it would have ended cleanly.
	if fail, ok := w.fail.?; ok && fail == step && (step != .Entry_Read || name == nil) {return .EIO}
	return .NONE
}

@(private = "file")
contents :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(data) : "<unreadable>"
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
	kept.fault = .None

	// A writer whose close fails publishes nothing, prunes nothing and rolls
	// back what the call created.
	before := contents(join(kept.path, "voice-a.wav"))
	failing := Watch{fail = .Writer_Close}
	unmade := Inbox{path = join(root, "new/inbox"), retention = retention_of(600), probe = watch, data = &failing}
	testing.expect_value(t, inbox_commit(&unmade, "voice-f.wav", {1}, &final), Inbox_Error.Write_Failed)
	testing.expect_value(t, failing.counts[.Writer_Close], 1)
	testing.expect_value(t, failing.counts[.Listing_Open], 0)
	testing.expect(t, !exists(join(root, "new")))
	kept.probe, kept.data = watch, &failing
	testing.expect_value(t, inbox_commit(&kept, "voice-b.wav", {2}, &final), Inbox_Error.Write_Failed)
	testing.expect_value(t, failing.counts[.Writer_Close], 2)
	testing.expect_value(t, failing.counts[.Listing_Open], 0)
	testing.expect_value(t, count_entries(kept.path), 1)
	testing.expect_value(t, contents(join(kept.path, "voice-a.wav")), before)
	kept.probe, kept.data = nil, nil
	testing.expect_value(t, inbox_commit(&kept, "voice-b.wav", {2}, &final), Inbox_Error.None)
	testing.expect_value(t, count_entries(kept.path), 2)

	// Another file at the stage name is neither published nor removed, whether
	// or not the close also failed.
	for fail, i in ([]Maybe(Inbox_Step){nil, .Writer_Close}) {
		path := join(root, fmt.tprintf("swapped-%d", i))
		swap := Watch{substitute = path, fail = fail}
		swapped := Inbox{path = path, retention = retention_of(600), probe = watch, data = &swap}
		testing.expect_value(t, inbox_commit(&swapped, "voice-s.wav", {4}, &final), Inbox_Error.Write_Failed)
		testing.expect_value(t, contents(swap.substituted_stage), "other")
		testing.expect(t, exists(join(path, "moved")))
		testing.expect(t, !exists(join(path, "voice-s.wav")))
		testing.expect_value(t, count_entries(path), 2)
	}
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

// A listing that fails late, or whose close fails, removes nothing. The new
// segment stays committed.
@(test)
incomplete_listings_prune_nothing :: proc(t: ^testing.T) {
	root := scratch(t)
	final: Path
	for step, i in ([]Inbox_Step{.Entry_Read, .Listing_Close}) {
		box := Inbox{path = join(root, fmt.tprintf("inbox-%d", i)), retention = Retention{max_age_ns = 3600 * 1_000_000_000, max_count = 1}}
		testing.expect_value(t, inbox_commit(&box, "voice-a.wav", {1}, &final), Inbox_Error.None)
		before := contents(join(box.path, "voice-a.wav"))
		w := Watch{fail = step}
		box.probe, box.data = watch, &w
		testing.expect_value(t, inbox_commit(&box, "voice-b.wav", {2}, &final), Inbox_Error.Published)
		testing.expect_value(t, w.counts[.Listing_Open], 1)
		testing.expect_value(t, w.counts[.Listing_Close], 1)
		testing.expect_value(t, w.counts[.Entry_Stat], 2)
		testing.expect_value(t, count_entries(box.path), 2)
		testing.expect_value(t, contents(join(box.path, "voice-a.wav")), before)
		testing.expect(t, exists(join(box.path, "voice-b.wav")))
		// The same inbox with a clean listing prunes to the newest one.
		box.probe, box.data = nil, nil
		testing.expect_value(t, inbox_commit(&box, "voice-c.wav", {3}, &final), Inbox_Error.None)
		testing.expect_value(t, count_entries(box.path), 1)
		testing.expect(t, exists(join(box.path, "voice-c.wav")))
	}

	// An entry that vanishes before its lookup is skipped.
	box := Inbox{path = join(root, "vanishing"), retention = retention_of(3600)}
	testing.expect_value(t, inbox_commit(&box, "voice-a.wav", {1}, &final), Inbox_Error.None)
	w := Watch{vanish = "voice-a.wav"}
	box.probe, box.data = watch, &w
	testing.expect_value(t, inbox_commit(&box, "voice-b.wav", {2}, &final), Inbox_Error.None)
	testing.expect(t, !exists(join(box.path, "voice-a.wav")))
	testing.expect_value(t, count_entries(box.path), 1)

	// Failed name copies and list growth keep every old segment.
	full := Inbox{path = join(root, "full"), retention = Retention{max_age_ns = 3600 * 1_000_000_000, max_count = 1}}
	kept := Inbox{path = full.path, retention = retention_of(0)}
	for i in 0 ..< 12 {
		testing.expect_value(t, inbox_commit(&kept, fmt.tprintf("voice-%02d.wav", i), {1}, &final), Inbox_Error.None)
	}
	succeeded := false
	for granted in 0 ..< 100 {
		name := fmt.tprintf("voice-n%03d.wav", granted)
		l := Limited{backing = context.allocator, left = granted}
		got: Inbox_Error
		{
			context.allocator = mem.Allocator{limited_proc, &l}
			got = inbox_commit(&full, name, {1}, &final)
		}
		testing.expect_value(t, l.live, 0)
		testing.expect_value(t, l.mismatched, 0)
		if got == .None {
			testing.expect(t, granted > 0, "pruned without memory")
			testing.expect_value(t, count_entries(full.path), 1)
			succeeded = true
			break
		}
		// All twelve old segments and the new one remain.
		testing.expect_value(t, got, Inbox_Error.Published)
		testing.expect_value(t, count_entries(full.path), 13)
		// The next attempt starts from the same listing.
		testing.expect(t, os.remove(join(full.path, name)) == nil)
	}
	testing.expect(t, succeeded)
}

@(test)
unlimited_retention_does_no_listing :: proc(t: ^testing.T) {
	root := scratch(t)
	final: Path
	w: Watch
	box := Inbox{path = join(root, "inbox"), retention = retention_of(0), probe = watch, data = &w}
	for name in ([]string{"voice-a.wav", "voice-b.wav", "voice-c.wav"}) {
		testing.expect_value(t, inbox_commit(&box, name, {1}, &final), Inbox_Error.None)
	}
	hours_ago := time.time_add(time.now(), -2 * time.Hour)
	testing.expect(t, os.change_times(join(box.path, "voice-a.wav"), hours_ago, hours_ago) == nil)
	testing.expect_value(t, inbox_commit(&box, "voice-d.wav", {1}, &final), Inbox_Error.None)
	for step in ([]Inbox_Step{.Listing_Open, .Entry_Read, .Entry_Stat, .Listing_Close}) {
		testing.expect_value(t, w.counts[step], 0)
	}
	testing.expect_value(t, count_entries(box.path), 4)

	// A finite policy does the work: a is past the age, and of the four that
	// remain only the newest three are within the count.
	box.retention = Retention{max_age_ns = 3600 * 1_000_000_000, max_count = 3}
	older := time.time_add(time.now(), -time.Minute)
	testing.expect(t, os.change_times(join(box.path, "voice-b.wav"), older, older) == nil)
	testing.expect_value(t, inbox_commit(&box, "voice-e.wav", {1}, &final), Inbox_Error.None)
	testing.expect_value(t, w.counts[.Listing_Open], 1)
	testing.expect_value(t, w.counts[.Entry_Stat], 5)
	testing.expect(t, !exists(join(box.path, "voice-a.wav")))
	testing.expect(t, !exists(join(box.path, "voice-b.wav")))
	for name in ([]string{"voice-c.wav", "voice-d.wav", "voice-e.wav"}) {
		testing.expect(t, exists(join(box.path, name)))
	}
	testing.expect_value(t, count_entries(box.path), 3)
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
