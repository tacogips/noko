#+test
#+build darwin
package gcsweep_remove

// Artifact directories and log files. The fixture and fault helpers are in
// store_darwin_test.odin.

import gs ".."
import gsl "../local"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
write_file :: proc(path: string, data: string) {
	fd := posix.open(c_path(path), {.WRONLY, .CREAT, .EXCL}, file_mode(0o600))
	assert(fd >= 0)
	defer posix.close(fd)
	if len(data) > 0 {
		assert(posix.write(fd, raw_data(data), uint(len(data))) == len(data))
	}
}

@(private = "file")
contents :: proc(path: string) -> (string, u64) {
	fd := posix.open(c_path(path), {})
	assert(fd >= 0)
	defer posix.close(fd)
	s: posix.stat_t
	assert(posix.fstat(fd, &s) == .OK)
	data := make([]u8, int(s.st_size), context.temp_allocator)
	assert(int(posix.read(fd, raw_data(data), uint(len(data)))) == len(data))
	return string(data), u64(s.st_nlink)
}

@(private = "file")
marker :: proc(id, store: string) -> string {
	return strings.concatenate({`{"version":1,"sessionId":"`, id, `","sessionStore":"`, store, `"}`}, context.temp_allocator)
}

@(private = "file")
skipped_reason :: proc(skipped: []gs.Skipped_Artifact, path: string) -> string {
	for item in skipped {
		if item.path == path {return item.reason}
	}
	return ""
}

@(test)
artifact_ownership_decides :: proc(t: ^testing.T) {
	f := fixture()
	ids := [?]string{"own", "foreign", "bad", "big", "bare"}
	for id in ids {
		add_session(f, id, id, "", "completed", OLD_TIME)
		make_directory(fmt.tprintf("%s/%s", f.artifacts, id))
		write_file(fmt.tprintf("%s/%s/result", f.artifacts, id), "data")
	}
	marker_of :: proc(f: Fixture, id: string) -> string {
		return fmt.tprintf("%s/%s/%s", f.artifacts, id, MARKER_NAME)
	}
	write_file(marker_of(f, "own"), marker("own", f.sessions))
	write_file(marker_of(f, "foreign"), marker("foreign", "/somewhere/else"))
	write_file(marker_of(f, "bad"), "{")
	large := make([]u8, MAX_MARKER_BYTES + 1, context.temp_allocator)
	for &b in large {b = ' '}
	write_file(marker_of(f, "big"), string(large))

	// Outside the default layout an unmarked directory belongs to nobody.
	r := request(f)
	r.default_layout = false
	out := apply(r)
	testing.expect_value(t, out.state, gs.Store_State.Done)
	testing.expect_value(t, out.results.removed_count, u64(5))
	testing.expect_value(t, out.results.pending, u64(4))
	testing.expect_value(t, len(out.skipped), 4)
	want := [?][2]string {
		{"bad", "artifactOwnerUnreadable"},
		{"bare", "artifactRootNotBoundToStore"},
		{"big", "artifactOwnerUnreadable"},
		{"foreign", "artifactOwnedByAnotherStore"},
	}
	for w, i in want {
		path := fmt.tprintf("%s/%s", f.artifacts, w[0])
		testing.expectf(t, skipped_reason(out.skipped, path) == w[1], "%s: %v", w[0], out.skipped)
		if i < len(out.skipped) {testing.expect_value(t, out.skipped[i].session, w[0])}
		testing.expectf(t, exists(fmt.tprintf("%s/result", path)), "%s: content removed", w[0])
	}
	testing.expect(t, !exists(fmt.tprintf("%s/own", f.artifacts)))

	// In the default layout the unmarked one is the store's own.
	again := apply(request(f))
	testing.expect_value(t, again.state, gs.Store_State.Done)
	testing.expect_value(t, again.results.pending, u64(3))
	testing.expect(t, !exists(fmt.tprintf("%s/bare", f.artifacts)))
	for id in ([3]string{"bad", "big", "foreign"}) {
		testing.expectf(t, exists(fmt.tprintf("%s/%s/result", f.artifacts, id)), "%s: content removed", id)
	}
}

@(test)
artifact_removal_never_leaves_its_tree :: proc(t: ^testing.T) {
	f := fixture()
	add_session(f, "old", "old", "", "completed", OLD_TIME)
	outside := fmt.tprintf("%s/outside", f.root)
	make_directory(outside)
	make_directory(fmt.tprintf("%s/dir", outside))
	write_file(fmt.tprintf("%s/keep", outside), "keep me")
	write_file(fmt.tprintf("%s/dir/leaf", outside), "and me")

	tree := fmt.tprintf("%s/old", f.artifacts)
	make_directory(tree)
	write_file(fmt.tprintf("%s/%s", tree, MARKER_NAME), marker("old", f.sessions))
	make_directory(fmt.tprintf("%s/a", tree))
	make_directory(fmt.tprintf("%s/a/b", tree))
	make_directory(fmt.tprintf("%s/a/b/c", tree))
	write_file(fmt.tprintf("%s/a/b/c/deep", tree), "deep")
	// A marker name below the top level is an ordinary file.
	write_file(fmt.tprintf("%s/a/%s", tree, MARKER_NAME), "{}")
	assert(posix.symlink(c_path(fmt.tprintf("%s/keep", outside)), c_path(fmt.tprintf("%s/file-link", tree))) == .OK)
	assert(posix.symlink(c_path(outside), c_path(fmt.tprintf("%s/a/directory-link", tree))) == .OK)
	sealed := fmt.tprintf("%s/sealed", tree)
	make_directory(sealed)
	write_file(fmt.tprintf("%s/inside", sealed), "x")
	assert(posix.chmod(c_path(sealed), file_mode(0o500)) == .OK)

	out := apply(request(f))
	testing.expect_value(t, out.state, gs.Store_State.Done)
	testing.expect_value(t, out.results.pending, u64(0))
	testing.expect_value(t, len(out.skipped), 0)
	testing.expect(t, !exists(tree))
	testing.expect(t, exists(f.artifacts))
	keep, keep_links := contents(fmt.tprintf("%s/keep", outside))
	leaf, leaf_links := contents(fmt.tprintf("%s/dir/leaf", outside))
	testing.expect_value(t, keep, "keep me")
	testing.expect_value(t, leaf, "and me")
	testing.expect_value(t, keep_links, u64(1))
	testing.expect_value(t, leaf_links, u64(1))
}

// Set the modification time `days` before now.
@(private = "file")
age_file :: proc(path: string, days: int) {
	fd := posix.open(c_path(path), {.WRONLY})
	assert(fd >= 0)
	defer posix.close(fd)
	seconds := time.to_unix_seconds(time.now()) - i64(days) * 86400
	at := posix.timespec{tv_sec = posix.time_t(seconds)}
	times := [2]posix.timespec{at, at}
	assert(posix.futimens(fd, &times) == .OK)
}

// Three logs: 7 bytes 40 days old, 11 bytes 2 days old and 13 new bytes.
@(private = "file")
log_fixture :: proc() -> Fixture {
	f := fixture()
	make_directory(fmt.tprintf("%s/.noko", f.root))
	make_directory(fmt.tprintf("%s/.noko/logs", f.root))
	write_file(log_path(f, "a.log"), "0123456")
	write_file(log_path(f, "b.log"), "0123456789A")
	write_file(log_path(f, "c.log"), "0123456789ABC")
	age_file(log_path(f, "a.log"), 40)
	age_file(log_path(f, "b.log"), 2)
	return f
}

@(private = "file")
log_path :: proc(f: Fixture, name: string) -> string {
	return fmt.tprintf("%s/.noko/logs/%s", f.root, name)
}

// List the logs, then remove what 30 days select.
@(private = "file")
sweep_logs :: proc(t: ^testing.T, f: Fixture, mode: gs.Mode) -> gs.Log_Removal {
	o: gsl.Observation
	gsl.observation_init(&o, context.temp_allocator)
	parts := [2]string{".noko", "logs"}
	testing.expect_value(t, gsl.observe_logs(&o, f.root, parts[:]), gs.Logs_State.Listed)
	removal, ok := remove_logs(
		{
			base = f.root,
			parts = parts[:],
			kind = .User,
			entries = o.entries[:],
			limits = {has_age = true, age_days = 30},
			now_ns = i128(time.to_unix_nanoseconds(time.now())),
			mode = mode,
		},
		context.temp_allocator,
	)
	testing.expect(t, ok)
	return removal
}

@(test)
logs_are_removed_only_when_unchanged :: proc(t: ^testing.T) {
	f := log_fixture()
	write_file(fmt.tprintf("%s/target", f.root), "linked")
	assert(posix.symlink("../../target", c_path(log_path(f, "d.log"))) == .OK)
	preview := sweep_logs(t, f, .Preview)
	testing.expect_value(t, preview, gs.Log_Removal{})
	testing.expect(t, exists(log_path(f, "a.log")))

	removal := sweep_logs(t, f, .Apply)
	testing.expect_value(t, removal, gs.Log_Removal{count = 1, bytes = 7})
	testing.expect(t, !exists(log_path(f, "a.log")))
	for name in ([3]string{"b.log", "c.log", "d.log"}) {
		testing.expectf(t, exists(log_path(f, name)), "%s was removed", name)
	}
	target, _ := contents(fmt.tprintf("%s/target", f.root))
	testing.expect_value(t, target, "linked")

	when !FAULTS {
		testing.fail_now(t, "build the deletion tests with GCDELETE_FAULTS")
	} else {
		changes := [?]proc(f: Fixture) {
			proc(f: Fixture) {
				fd := posix.open(c_path(log_path(f, "a.log")), {.WRONLY, .APPEND})
				assert(fd >= 0)
				one := "x"
				assert(posix.write(fd, raw_data(one), 1) == 1)
				posix.close(fd)
			},
			proc(f: Fixture) {
				assert(posix.unlink(c_path(log_path(f, "a.log"))) == .OK)
				write_file(log_path(f, "a.log"), "0123456")
			},
			proc(f: Fixture) {
				assert(posix.link(c_path(log_path(f, "a.log")), c_path(fmt.tprintf("%s/second", f.root))) == .OK)
			},
		}
		fault_hook = inject
		defer fault_hook = nil
		for act, i in changes {
			g := log_fixture()
			armed = {point = .Before_Unlink, fixture = g, act = act}
			got := sweep_logs(t, g, .Apply)
			testing.expectf(t, armed.ran == 1 && armed.act == nil, "change %d did not run", i)
			testing.expectf(t, got == gs.Log_Removal{changed = 1}, "change %d gave %v", i, got)
			testing.expectf(t, exists(log_path(g, "a.log")), "change %d: removed", i)
		}

		// Another process writes it and holds its lock.
		fault_hook = nil
		g := log_fixture()
		held := i32(posix.open(c_path(log_path(g, "a.log")), {}))
		assert(held >= 0)
		defer gsl.close_fd(held)
		assert(gcrm_flock(held, LOCK_EX_NB) == 0)
		got := sweep_logs(t, g, .Apply)
		testing.expect_value(t, got, gs.Log_Removal{locked = 1})
		testing.expect(t, exists(log_path(g, "a.log")))
	}
}
