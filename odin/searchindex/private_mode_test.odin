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

@(private = "file")
make_dir :: proc(path: string, mode: u16) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	// chmod states the mode whatever the umask.
	return posix.mkdir(cpath, transmute(posix.mode_t)mode) == .OK && posix.chmod(cpath, transmute(posix.mode_t)mode) == .OK
}

@(private = "file")
exists :: proc(root, name: string) -> bool {
	st: posix.stat_t
	path := fmt.tprintf("%s/%s", root, name)
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
}

// The head jumps a whole probe window past a pinned generation. The publication
// after its release must still retire it: nothing but the directory records it.
@(test)
released_generation_is_retired_however_far_the_head_moved :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "searchindex-sweep-", context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	croot := strings.clone_to_cstring(root, context.temp_allocator)
	if !testing.expect(t, posix.chmod(croot, transmute(posix.mode_t)u16(OWNER_DIR)) == .OK) {return}
	fd := i32(posix.open(croot, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(posix.FD(fd))
	dir := engine.Dir{fd = fd, path = root}

	docs := [?]engine.Doc{{key = "note:001", title = "Alpha", body = "body"}}
	target := engine.Target {
		vector        = policy.Vector{present = {true, false}, version = {1, 0}, principal = 1, epoch = 1},
		identity      = "sweep-test",
		field_scalars = 64,
		docs          = docs[:],
		encode        = engine.encode_literal_limit,
	}
	first, ff := engine.rebuild(dir, &target)
	if !testing.expect_value(t, ff, engine.Failure.None) || !testing.expect_value(t, first.generation, u64(1)) {return}
	old, of := engine.open_reader(dir)
	if !testing.expect_value(t, of, engine.Failure.None) {return}
	defer engine.reader_close(old) // nil once closed below

	// Interrupted stages fill every id the next one probes: 2 to 4097. One of
	// them is not private, so it is foreign, as are the two other names.
	FOREIGN :: 5
	for id in 2 ..= 1 + engine.MAX_GENERATION_PROBES {
		mode := u16(0o755) if id == FOREIGN else u16(OWNER_DIR)
		if !testing.expect(t, make_dir(fmt.tprintf("%s/gen-%d", root, id), mode)) {return}
	}
	if !testing.expect(t, make_dir(fmt.tprintf("%s/gen-007", root), OWNER_DIR)) {return}
	if !testing.expect(t, os.write_entire_file(fmt.tprintf("%s/notes.txt", root), "kept") == nil) {return}

	far, rf := engine.rebuild(dir, &target)
	if !testing.expect_value(t, rf, engine.Failure.None) || !testing.expect_value(t, far.generation, u64(4098)) {return}
	for mode in engine.Mode {
		ix, xf := engine.reader_index(old, mode)
		testing.expect(t, xf == .None && ix != nil)
	}
	testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
	testing.expect(t, exists(root, "gen-1"), "a pinned generation was retired")
	testing.expect(t, !exists(root, "gen-2") && !exists(root, "gen-4097"), "stale stages stayed")

	// The reader of 1 closes, one of 4098 stays, and a later publication sweeps.
	held, hf := engine.open_reader(dir)
	if !testing.expect_value(t, hf, engine.Failure.None) {return}
	defer engine.reader_close(held)
	engine.reader_close(old)
	old = nil
	last, lf := engine.rebuild(dir, &target)
	if !testing.expect_value(t, lf, engine.Failure.None) || !testing.expect_value(t, last.generation, u64(4099)) {return}
	testing.expect(t, !exists(root, "gen-1"), "the released generation was never revisited")
	testing.expect(t, exists(root, "gen-4098") && exists(root, "gen-4099"), "a pin or the head was retired")
	testing.expect(t, exists(root, "gen-5") && exists(root, "gen-007") && exists(root, "notes.txt"), "a foreign entry was removed")
	testing.expect_value(t, engine.reader_verify(held), engine.Failure.None)
	older_sweep_resumes_across_writers(t)
	sweep_names_are_never_taken_from_others(t)
}

@(private = "file")
identity :: proc(path: string) -> [2]u64 {
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK {return {}}
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

@(private = "file")
content :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return "" if err != nil else string(data)
}

// A single-link file only the owner can read and write, as the engine's own are.
@(private = "file")
write_owned :: proc(path, data: string) -> bool {
	if os.write_entire_file(path, data) != nil {return false}
	return posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), transmute(posix.mode_t)u16(OWNER_FILE)) == .OK
}

@(private = "file")
Tamper :: enum {
	Take_Absent_Name, // a file appears at `sweep` before the first install
	Replace_Valid, // another file with the same bytes replaces the cursor
	Replace_Stage, // another file replaces the staged one
	Damaged, // only the magic prefix holds the name
}

@(private = "file")
Intrusion :: struct {
	root:   string,
	tamper: Tamper,
	ran:    int,
	planted: [2]u64, // the identity of the file that must survive
	bytes:  string,
}

@(private = "file")
intrude :: proc(data: rawptr) {
	x := (^Intrusion)(data)
	x.ran += 1
	sweep := fmt.tprintf("%s/sweep", x.root)
	stage := fmt.tprintf("%s/sweep.tmp", x.root)
	other := fmt.tprintf("%s/other", x.root)
	rename :: proc(from, to: string) -> bool {
		return posix.rename(strings.clone_to_cstring(from, context.temp_allocator), strings.clone_to_cstring(to, context.temp_allocator)) == 0
	}
	switch x.tamper {
	case .Take_Absent_Name:
		if !write_owned(sweep, x.bytes) {return}
		x.planted = identity(sweep)
	case .Replace_Valid:
		x.bytes = content(sweep)
		if !write_owned(other, x.bytes) || !rename(other, sweep) {return}
		x.planted = identity(sweep)
	case .Replace_Stage:
		if !rename(stage, other) || !write_owned(stage, x.bytes) {return}
		x.planted = identity(stage)
	case .Damaged:
	}
}

// The cursor is advisory: whatever else holds one of its names keeps its file
// and its bytes, and the publication still succeeds.
@(private = "file")
sweep_names_are_never_taken_from_others :: proc(t: ^testing.T) {
	docs := [?]engine.Doc{{key = "note:001", title = "Alpha", body = "body"}}
	for tamper in Tamper {
		root, err := os.make_directory_temp("", "searchindex-names-", context.temp_allocator)
		if !testing.expect(t, err == nil) {return}
		defer os.remove_all(root)
		croot := strings.clone_to_cstring(root, context.temp_allocator)
		if !testing.expect(t, posix.chmod(croot, transmute(posix.mode_t)u16(OWNER_DIR)) == .OK) {return}
		fd := i32(posix.open(croot, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		if !testing.expect(t, fd >= 0) {return}
		defer posix.close(posix.FD(fd))
		dir := engine.Dir{fd = fd, path = root}
		target := engine.Target {
			vector        = policy.Vector{present = {true, false}, version = {1, 0}, principal = 1, epoch = 1},
			identity      = "names-test",
			field_scalars = 64,
			docs          = docs[:],
			encode        = engine.encode_literal_limit,
		}
		sweep := fmt.tprintf("%s/sweep", root)
		stage := fmt.tprintf("%s/sweep.tmp", root)
		x := Intrusion{root = root, tamper = tamper, bytes = "keep me"}
		head: u64 = 1
		before: [2]u64
		if tamper == .Replace_Valid || tamper == .Replace_Stage {
			first, ff := engine.rebuild(dir, &target)
			if !testing.expect_value(t, ff, engine.Failure.None) || !testing.expect_value(t, first.generation, u64(1)) {return}
			head = 2
			before = identity(sweep)
			testing.expectf(t, content(sweep) == "sweep 1\n1 1\n", "%v: no first position", tamper)
		}
		if tamper == .Damaged {
			x.bytes = "sweep 1\n"
			if !testing.expect(t, write_owned(sweep, x.bytes)) {return}
			x.planted = identity(sweep)
		}
		// lifetime: the hooks and `x` are used only during the call below.
		hooks := engine.Hooks{data = &x, installing = intrude}
		built, f := engine.rebuild(dir, &target, &hooks)
		if !testing.expect_value(t, f, engine.Failure.None) || !testing.expect_value(t, built.generation, head) {return}
		expect_readable(t, dir, head, len(docs))
		// A damaged position is never even staged.
		testing.expectf(t, x.ran == (0 if tamper == .Damaged else 1), "%v: the hook ran %d times", tamper, x.ran)
		kept := stage if tamper == .Replace_Stage else sweep
		testing.expectf(t, x.planted != [2]u64{} && identity(kept) == x.planted, "%v: the file was replaced or removed", tamper)
		testing.expectf(t, content(kept) == x.bytes, "%v: the bytes changed", tamper)
		if tamper == .Replace_Stage {
			testing.expect(t, identity(sweep) == before, "the substitute was installed")
		} else {
			testing.expectf(t, !exists(root, "sweep.tmp"), "%v: a stage was left", tamper)
		}
	}
}

@(private = "file")
Probes :: struct {
	ids:   [8]u64,
	count: int,
}

@(private = "file")
record_probe :: proc(data: rawptr, id: u64) {
	p := (^Probes)(data)
	if p.count < len(p.ids) {p.ids[p.count] = id}
	p.count += 1
}

// Publish with a budget of two older ids, through a descriptor of its own, and
// require the expected head and exactly these older probes.
@(private = "file")
publish_probing :: proc(t: ^testing.T, root: string, target: ^engine.Target, head: u64, want: []u64) -> bool {
	fd := i32(posix.open(strings.clone_to_cstring(root, context.temp_allocator), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if !testing.expect(t, fd >= 0) {return false}
	defer posix.close(posix.FD(fd))
	probes: Probes
	// lifetime: the hooks and `probes` are used only during the call below.
	hooks := engine.Hooks{data = &probes, swept = record_probe, sweep_budget = 2}
	built, f := engine.rebuild(engine.Dir{fd = fd, path = root}, target, &hooks)
	if !testing.expect_value(t, f, engine.Failure.None) || !testing.expect_value(t, built.generation, head) {return false}
	testing.expectf(t, probes.count == len(want), "head %d: %d probes", head, probes.count)
	for id, i in want {testing.expectf(t, probes.ids[i] == id, "head %d: probe %d was %d", head, i, probes.ids[i])}
	testing.expectf(t, exists(root, "gen-2"), "head %d: the lasting pin was retired", head)
	testing.expectf(t, exists(root, fmt.tprintf("gen-%d", head)), "head %d: the head is gone", head)
	testing.expectf(t, head == 4102 || !exists(root, fmt.tprintf("gen-%d", head - 1)), "head %d: recent cleanup", head)
	testing.expectf(t, exists(root, "gen-007") && exists(root, "notes.txt"), "head %d: a foreign entry was removed", head)
	return true
}

// Three old pins, a budget of two and a head far ahead: the pass over the ids
// that left the recent window must continue where the previous writer stopped.
@(private = "file")
older_sweep_resumes_across_writers :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "searchindex-cursor-", context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	croot := strings.clone_to_cstring(root, context.temp_allocator)
	if !testing.expect(t, posix.chmod(croot, transmute(posix.mode_t)u16(OWNER_DIR)) == .OK) {return}
	fd := i32(posix.open(croot, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(posix.FD(fd))
	dir := engine.Dir{fd = fd, path = root}

	docs := [?]engine.Doc{{key = "note:001", title = "Alpha", body = "body"}}
	target := engine.Target {
		vector        = policy.Vector{present = {true, false}, version = {1, 0}, principal = 1, epoch = 1},
		identity      = "cursor-test",
		field_scalars = 64,
		docs          = docs[:],
		encode        = engine.encode_literal_limit,
	}
	readers: [3]^engine.Reader
	defer for r in readers {engine.reader_close(r)} // nil once closed below
	// Someone else's private file holds the first stage name throughout.
	occupied := fmt.tprintf("%s/sweep.tmp", root)
	if !testing.expect(t, write_owned(occupied, "keep me")) {return}
	occupant := identity(occupied)
	for i in 0 ..< 5 {
		built, bf := engine.rebuild(dir, &target)
		if !testing.expect_value(t, bf, engine.Failure.None) || !testing.expect_value(t, built.generation, u64(i + 1)) {return}
		if i == 0 {
			testing.expect(t, identity(occupied) == occupant && content(occupied) == "keep me", "a foreign stage name was taken")
			testing.expect_value(t, content(fmt.tprintf("%s/sweep", root)), "sweep 1\n1 1\n")
		}
		if i < len(readers) {
			r, rf := engine.open_reader(dir)
			if !testing.expect_value(t, rf, engine.Failure.None) {return}
			readers[i] = r
		}
	}
	// Stale stages push the head to 4102, so 5 is below the recent window.
	for id in 6 ..= 4101 {
		if !testing.expect(t, make_dir(fmt.tprintf("%s/gen-%d", root, id), OWNER_DIR)) {return}
	}
	if !testing.expect(t, make_dir(fmt.tprintf("%s/gen-007", root), OWNER_DIR)) {return}
	if !testing.expect(t, os.write_entire_file(fmt.tprintf("%s/notes.txt", root), "kept") == nil) {return}

	if !publish_probing(t, root, &target, 4102, {1, 2}) {return}
	testing.expect(t, !exists(root, "gen-5"), "the previous head stayed")
	testing.expect(t, !exists(root, "gen-6") && !exists(root, "gen-4101"), "stale stages stayed")
	testing.expect(t, exists(root, "gen-1") && exists(root, "gen-3"), "a pinned generation was retired")

	engine.reader_close(readers[2])
	readers[2] = nil
	if !publish_probing(t, root, &target, 4103, {3, 4}) {return}
	testing.expect(t, !exists(root, "gen-3"), "the pass did not continue")

	// Released after its turn: the rest of this pass, then the next one.
	engine.reader_close(readers[0])
	readers[0] = nil
	if !publish_probing(t, root, &target, 4104, {5}) {return}
	testing.expect(t, exists(root, "gen-1"))
	if !publish_probing(t, root, &target, 4105, {1, 2}) {return}
	testing.expect(t, !exists(root, "gen-1"), "the next pass did not return to it")
	testing.expect(t, identity(occupied) == occupant && content(occupied) == "keep me", "a foreign stage name was taken")
	testing.expect_value(t, engine.reader_verify(readers[1]), engine.Failure.None)
}
