#+test
#+build darwin
package searchindex

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import engine "engine"
import policy "policy"

// The ordinary user umask. It leaves new files readable by group and others
// unless the engine narrows them.
@(private = "file")
ORDINARY_UMASK :: 0o022
@(private = "file")
OWNER_DIR :: 0o700
@(private = "file")
OWNER_FILE :: 0o600
@(private = "file")
PERMISSION_BITS :: 0o777

@(private = "file")
expect_owner_only :: proc(t: ^testing.T, root: string, generation: u64) {
	paths := [?]string {
		fmt.tprintf("%s/%s", root, engine.HEAD_NAME),
		fmt.tprintf("%s/gen-%d/%s", root, generation, engine.MANIFEST_NAME),
		fmt.tprintf("%s/gen-%d/literal.db", root, generation),
		fmt.tprintf("%s/gen-%d/word.db", root, generation),
	}
	for path in paths {
		st: posix.stat_t
		found := posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
		if !testing.expectf(t, found, "missing %s", path) {continue}
		mode := u32(transmute(posix._mode_t)st.st_mode) & PERMISSION_BITS
		testing.expectf(t, mode == OWNER_FILE, "%s has mode %o", path, mode)
	}
}

@(private = "file")
expect_readable :: proc(t: ^testing.T, dir: engine.Dir, generation: u64, docs: int) {
	r, f := engine.open_reader(dir)
	if !testing.expect_value(t, f, engine.Failure.None) {return}
	defer engine.reader_close(r)
	info := engine.reader_info(r)
	testing.expect_value(t, info.generation, generation)
	testing.expect_value(t, info.docs, docs)
}

// Rebuild from an empty private directory, read it, then sync a newer version.
@(private = "file")
publish_under_ordinary_umask :: proc(t: ^testing.T, docs, synced: []engine.Doc) {
	root, err := os.make_directory_temp("", "searchindex-mode-", context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	croot := strings.clone_to_cstring(root, context.temp_allocator)
	if !testing.expect(t, posix.chmod(croot, transmute(posix.mode_t)u16(OWNER_DIR)) == .OK) {return}
	fd := i32(posix.open(croot, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(posix.FD(fd))
	dir := engine.Dir{fd = fd, path = root}

	// The umask is process wide. The gates run these tests on one thread.
	previous := posix.umask(transmute(posix.mode_t)u16(ORDINARY_UMASK))
	defer posix.umask(previous)

	target := engine.Target {
		vector        = policy.Vector{present = {true, false}, version = {1, 0}, principal = 1, epoch = 1},
		identity      = "mode-test",
		field_scalars = 64,
		docs          = docs,
		encode        = engine.encode_literal_limit,
	}
	built, bf := engine.rebuild(dir, &target)
	if !testing.expect_value(t, bf, engine.Failure.None) {return}
	expect_owner_only(t, root, built.generation)
	expect_readable(t, dir, built.generation, len(docs))

	target.vector.version[0] += 1
	target.docs = synced
	next, sf := engine.sync(dir, &target)
	if !testing.expect_value(t, sf, engine.Failure.None) {return}
	expect_owner_only(t, root, next.generation)
	expect_readable(t, dir, next.generation, len(synced))
}

@(test)
empty_rebuild_publishes_owner_only_files :: proc(t: ^testing.T) {
	synced := [?]engine.Doc{{key = "note:001", title = "Alpha", body = "body"}}
	publish_under_ordinary_umask(t, nil, synced[:])
}

@(test)
filled_rebuild_publishes_owner_only_files :: proc(t: ^testing.T) {
	docs := [?]engine.Doc{{key = "note:001", title = "Alpha", body = "body"}}
	synced := [?]engine.Doc{{key = "note:001", title = "Alpha", body = "changed"}, {key = "note:002", title = "Beta", body = ""}}
	publish_under_ordinary_umask(t, docs[:], synced[:])
}
