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
	head_stage_names_are_never_taken_from_others(t)
	older_probes_never_exceed_the_ceiling(t)
	stage_failures_keep_their_verdicts(t)
	rival_heads_are_never_replaced(t)
	moved_generations_are_neither_published_nor_removed(t)
	failed_closes_stop_the_publication(t)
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

@(private = "file")
Head_Attack :: enum {
	None,
	Refuse_Rename, // a directory takes the head name, so the rename fails
	Replace_Stage, // another file with the same bytes replaces the staged head
	Crash,
}

@(private = "file")
Head_Intrusion :: struct {
	root, stage: string, // `stage` is the name this attempt must have staged at
	attack:      Head_Attack,
	ran:         int,
	found:       bool, // the stage was there when the hook ran
	planted:     [2]u64, // the identity of the substitute
}

@(private = "file")
rename_path :: proc(from, to: string) -> bool {
	return posix.rename(strings.clone_to_cstring(from, context.temp_allocator), strings.clone_to_cstring(to, context.temp_allocator)) == 0
}

@(private = "file")
attack_head :: proc(data: rawptr, p: engine.Phase) -> bool {
	if p != .Before_Rename {return false}
	x := (^Head_Intrusion)(data)
	x.ran += 1
	stage := fmt.tprintf("%s/%s", x.root, x.stage)
	x.found = identity(stage) != ([2]u64{})
	if !x.found {return false}
	head := fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)
	saved := fmt.tprintf("%s/head.saved", x.root)
	switch x.attack {
	case .None:
	case .Refuse_Rename:
		if rename_path(head, saved) && make_dir(head, OWNER_DIR) {x.planted = identity(head)}
	case .Replace_Stage:
		bytes := content(stage)
		if rename_path(stage, fmt.tprintf("%s/other", x.root)) && write_owned(stage, bytes) {x.planted = identity(stage)}
	case .Crash:
		return true
	}
	return false
}

// A foreign file at head.tmp survives every publication, the staged head is
// published or removed only while it is the written file, and a crashed attempt
// does not stop the next one.
@(private = "file")
head_stage_names_are_never_taken_from_others :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "searchindex-head-", context.temp_allocator)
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
		identity      = "head-test",
		field_scalars = 64,
		docs          = docs[:],
		encode        = engine.encode_literal_limit,
	}
	first, ff := engine.rebuild(dir, &target)
	if !testing.expect_value(t, ff, engine.Failure.None) || !testing.expect_value(t, first.generation, u64(1)) {return}
	occupied := fmt.tprintf("%s/head.tmp", root)
	if !testing.expect(t, write_owned(occupied, "keep me")) {return}
	occupant := identity(occupied)
	head := fmt.tprintf("%s/%s", root, engine.HEAD_NAME)

	// Every attempt below stages at head.tmp.<generation>.<n>.
	publish :: proc(t: ^testing.T, dir: engine.Dir, target: ^engine.Target, x: ^Head_Intrusion) -> (engine.Report, engine.Failure) {
		// lifetime: the hooks and `x` are used only during the call below.
		hooks := engine.Hooks{data = x, fail = attack_head}
		rep, f := engine.rebuild(dir, target, &hooks)
		testing.expectf(t, x.ran == 1 && x.found, "%v: the hook ran %d times, stage %s found %v", x.attack, x.ran, x.stage, x.found)
		return rep, f
	}
	complete :: proc(t: ^testing.T, dir: engine.Dir, generation: u64) {
		r, f := engine.open_reader(dir)
		if !testing.expect_value(t, f, engine.Failure.None) {return}
		defer engine.reader_close(r)
		testing.expect_value(t, engine.reader_info(r).generation, generation)
		testing.expect_value(t, engine.reader_verify(r), engine.Failure.None)
		for mode in engine.Mode {
			ix, xf := engine.reader_index(r, mode)
			testing.expect(t, xf == .None && ix != nil)
		}
	}
	untouched :: proc(t: ^testing.T, path: string, id: [2]u64) {
		testing.expect(t, identity(path) == id && content(path) == "keep me", "the foreign head.tmp changed")
	}

	healthy := Head_Intrusion{root = root, stage = "head.tmp.2.1"}
	second, sf := publish(t, dir, &target, &healthy)
	if !testing.expect_value(t, sf, engine.Failure.None) || !testing.expect_value(t, second.generation, u64(2)) {return}
	untouched(t, occupied, occupant)
	testing.expect(t, !exists(root, "head.tmp.2.1"), "the stage stayed")
	complete(t, dir, 2)
	before := strings.clone(content(head), context.temp_allocator)

	refused := Head_Intrusion{root = root, stage = "head.tmp.3.1", attack = .Refuse_Rename}
	_, rf := publish(t, dir, &target, &refused)
	testing.expect_value(t, rf, engine.Failure.Engine)
	testing.expect(t, refused.planted != [2]u64{} && identity(head) == refused.planted, "the head was not blocked")
	untouched(t, occupied, occupant)
	testing.expect(t, !exists(root, "head.tmp.3.1"), "the failed rename left its stage")
	testing.expect(t, posix.rmdir(strings.clone_to_cstring(head, context.temp_allocator)) == .OK)
	if !testing.expect(t, rename_path(fmt.tprintf("%s/head.saved", root), head)) {return}
	complete(t, dir, 2)

	swapped := Head_Intrusion{root = root, stage = "head.tmp.3.1", attack = .Replace_Stage}
	_, wf := publish(t, dir, &target, &swapped)
	testing.expect_value(t, wf, engine.Failure.Inaccessible)
	substitute := fmt.tprintf("%s/head.tmp.3.1", root)
	testing.expect(t, swapped.planted != [2]u64{} && identity(substitute) == swapped.planted, "the substitute was taken")
	testing.expect_value(t, content(head), before)
	untouched(t, occupied, occupant)
	complete(t, dir, 2)

	// The substitute holds the first salted name, so the crash leaves the second.
	crash := Head_Intrusion{root = root, stage = "head.tmp.3.2", attack = .Crash}
	_, cf := publish(t, dir, &target, &crash)
	testing.expect_value(t, cf, engine.Failure.Interrupted)
	testing.expect(t, exists(root, "head.tmp.3.2"), "a crash leaves its stage")
	testing.expect_value(t, content(head), before)
	complete(t, dir, 2)

	retry := Head_Intrusion{root = root, stage = "head.tmp.4.1"}
	last, lf := publish(t, dir, &target, &retry)
	if !testing.expect_value(t, lf, engine.Failure.None) || !testing.expect_value(t, last.generation, u64(4)) {return}
	untouched(t, occupied, occupant)
	testing.expect(t, identity(substitute) == swapped.planted && exists(root, "head.tmp.3.2"), "a left-over stage was taken")
	complete(t, dir, 4)
}

// A budget from a hook lowers the older sweep and never raises it.
@(private = "file")
older_probes_never_exceed_the_ceiling :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "searchindex-ceiling-", context.temp_allocator)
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
		identity      = "ceiling-test",
		field_scalars = 64,
		docs          = docs[:],
		encode        = engine.encode_literal_limit,
	}
	first, ff := engine.rebuild(dir, &target)
	if !testing.expect_value(t, ff, engine.Failure.None) || !testing.expect_value(t, first.generation, u64(1)) {return}
	for id in 2 ..= 1 + engine.MAX_GENERATION_PROBES {
		if !testing.expect(t, make_dir(fmt.tprintf("%s/gen-%d", root, id), OWNER_DIR)) {return}
	}
	far, rf := engine.rebuild(dir, &target)
	if !testing.expect_value(t, rf, engine.Failure.None) || !testing.expect_value(t, far.generation, u64(4098)) {return}

	budgets := [?]int{-1, 0, 2, 4096, 4097}
	wanted := [?]int{4096, 4096, 2, 4096, 4096}
	for budget, i in budgets {
		// A new pass over the 4097 ids [1, 4098).
		if !testing.expect(t, write_owned(fmt.tprintf("%s/sweep", root), "sweep 1\n1 4098\n")) {return}
		probes: Probes
		// lifetime: the hooks and `probes` are used only during the call below.
		hooks := engine.Hooks{data = &probes, swept = record_probe, sweep_budget = budget}
		built, f := engine.rebuild(dir, &target, &hooks)
		if !testing.expect_value(t, f, engine.Failure.None) || !testing.expect_value(t, built.generation, u64(4099 + i)) {return}
		testing.expectf(t, probes.count == wanted[i], "budget %d made %d probes", budget, probes.count)
		testing.expect_value(t, probes.ids[0], u64(1))
	}
}

// One private root holding a published first generation.
@(private = "file")
Published :: struct {
	root:   string,
	fd:     i32, // owned: published_close releases it
	dir:    engine.Dir,
	docs:   [1]engine.Doc,
	target: engine.Target, // lifetime: borrows `docs` of this struct
}

// `x` must not move afterwards. `first` publishes generation 1.
@(private = "file")
published_open :: proc(t: ^testing.T, x: ^Published, first := true) -> bool {
	x.fd = -1
	root, err := os.make_directory_temp("", "searchindex-fault-", context.temp_allocator)
	if !testing.expect(t, err == nil) {return false}
	x.root = root
	croot := strings.clone_to_cstring(root, context.temp_allocator)
	if !testing.expect(t, posix.chmod(croot, transmute(posix.mode_t)u16(OWNER_DIR)) == .OK) {return false}
	x.fd = i32(posix.open(croot, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if !testing.expect(t, x.fd >= 0) {return false}
	x.dir = engine.Dir{fd = x.fd, path = root}
	x.docs = {{key = "note:001", title = "Alpha", body = "body"}}
	x.target = engine.Target {
		vector        = policy.Vector{present = {true, false}, version = {1, 0}, principal = 1, epoch = 1},
		identity      = "fault-test",
		field_scalars = 64,
		docs          = x.docs[:],
		encode        = engine.encode_literal_limit,
	}
	if !first {return true}
	built, f := engine.rebuild(x.dir, &x.target)
	return testing.expect_value(t, f, engine.Failure.None) && testing.expect_value(t, built.generation, u64(1))
}

@(private = "file")
published_close :: proc(x: ^Published) {
	if x.fd >= 0 {posix.close(posix.FD(x.fd))}
	if x.root != "" {os.remove_all(x.root)}
}

// The head is readable and both modes of its generation open.
@(private = "file")
expect_complete :: proc(t: ^testing.T, dir: engine.Dir, generation: u64, loc := #caller_location) {
	r, f := engine.open_reader(dir)
	if !testing.expect_value(t, f, engine.Failure.None, loc = loc) {return}
	defer engine.reader_close(r)
	testing.expect_value(t, engine.reader_info(r).generation, generation, loc = loc)
	testing.expect_value(t, engine.reader_verify(r), engine.Failure.None, loc = loc)
	for mode in engine.Mode {
		ix, xf := engine.reader_index(r, mode)
		testing.expect(t, xf == .None && ix != nil, loc = loc)
	}
}

// Reports the chosen operation as failed.
@(private = "file")
Op_Fault :: struct {
	root: string,
	site: engine.Fault_Site,
	name: string,
	hits: int,
}

@(private = "file")
fail_operation :: proc(data: rawptr, site: engine.Fault_Site, name: string) -> bool {
	x := (^Op_Fault)(data)
	if site != x.site || name != x.name {return false}
	x.hits += 1
	return true
}

// Called under the publication lock, just before the head is staged.
@(private = "file")
refuse_new_names :: proc(data: rawptr) -> bool {
	x := (^Op_Fault)(data)
	x.hits += 1
	posix.chmod(strings.clone_to_cstring(x.root, context.temp_allocator), transmute(posix.mode_t)u16(0o500))
	return true
}

// A refused open and a failed flush keep their own verdicts, and a cursor that
// cannot be staged does not fail a publication.
@(private = "file")
stage_failures_keep_their_verdicts :: proc(t: ^testing.T) {
	x: Published
	defer published_close(&x)
	if !published_open(t, &x) {return}
	head := fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)
	before := strings.clone(content(head), context.temp_allocator)

	refused := Op_Fault{root = x.root}
	// lifetime: the hooks and `refused` are used only during the call below.
	hooks := engine.Hooks{data = &refused, recheck = refuse_new_names}
	_, f := engine.rebuild(x.dir, &x.target, &hooks)
	testing.expect(t, posix.chmod(strings.clone_to_cstring(x.root, context.temp_allocator), transmute(posix.mode_t)u16(OWNER_DIR)) == .OK)
	testing.expect_value(t, refused.hits, 1)
	testing.expect_value(t, f, engine.Failure.Inaccessible)
	testing.expect_value(t, content(head), before)
	expect_complete(t, x.dir, 1)

	unflushed := Op_Fault{site = .Stage_Write, name = engine.HEAD_TMP}
	// lifetime: the hooks and `unflushed` are used only during the call below.
	hooks = engine.Hooks{data = &unflushed, faults = fail_operation}
	_, f = engine.rebuild(x.dir, &x.target, &hooks)
	testing.expect_value(t, unflushed.hits, 1)
	testing.expect_value(t, f, engine.Failure.Engine)
	testing.expect(t, !exists(x.root, engine.HEAD_TMP), "the failed stage stayed")
	testing.expect_value(t, content(head), before)
	expect_complete(t, x.dir, 1)

	// The root refused the removal of generation 2, so the retry takes 3.
	sweep := fmt.tprintf("%s/sweep", x.root)
	position := strings.clone(content(sweep), context.temp_allocator)
	cursor := Op_Fault{site = .Stage_Write, name = engine.SWEEP_TMP}
	// lifetime: the hooks and `cursor` are used only during the call below.
	hooks = engine.Hooks{data = &cursor, faults = fail_operation}
	built, rf := engine.rebuild(x.dir, &x.target, &hooks)
	testing.expect_value(t, rf, engine.Failure.None)
	testing.expect_value(t, built.generation, u64(3))
	testing.expect_value(t, cursor.hits, 1)
	testing.expect_value(t, content(sweep), position)
	testing.expect(t, !exists(x.root, engine.SWEEP_TMP), "the failed cursor stage stayed")
	expect_complete(t, x.dir, 3)
}

@(private = "file")
Rival :: struct {
	root, bytes: string, // `bytes` empty means the bytes of the head itself
	at:          engine.Phase, // when the head is taken
	saved:       bool, // the head was moved aside
	ran:         int,
	planted:     [2]u64,
}

@(private = "file")
plant_head :: proc(data: rawptr, p: engine.Phase) -> bool {
	x := (^Rival)(data)
	if p != x.at {return false}
	x.ran += 1
	head := fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)
	bytes := x.bytes
	if identity(head) != ([2]u64{}) {
		if bytes == "" {bytes = content(head)}
		x.saved = rename_path(head, fmt.tprintf("%s/head.saved", x.root))
		if !x.saved {return false}
	}
	if write_owned(head, bytes) {x.planted = identity(head)}
	return false
}

// A regular file that takes the head name after the base was read is kept: on a
// first publication, and in place of a head with other or identical bytes,
// during the build and just before the rename.
@(private = "file")
rival_heads_are_never_replaced :: proc(t: ^testing.T) {
	Case :: struct {
		first: bool, // a head exists before the attempt
		bytes: string,
		at:    engine.Phase,
	}
	cases := []Case {
		{false, "rival", .Before_Rename},
		{true, "rival", .Before_Rename},
		{true, "", .Before_Rename},
		{true, "", .After_Word},
	}
	for c in cases {
		x: Published
		defer published_close(&x)
		if !published_open(t, &x, c.first) {return}
		head := fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)
		before := strings.clone(content(head), context.temp_allocator)
		original := identity(head)
		testing.expectf(t, (len(before) > 0 && original != [2]u64{}) == c.first, "%v: unexpected head before the attempt", c)
		rival := Rival{root = x.root, bytes = c.bytes, at = c.at}
		// lifetime: the hooks and `rival` are used only during the call below.
		hooks := engine.Hooks{data = &rival, fail = plant_head}
		_, f := engine.rebuild(x.dir, &x.target, &hooks)
		testing.expectf(t, rival.ran == 1 && rival.saved == c.first, "%v: the rival was not planted", c)
		testing.expectf(t, f == .Stale, "%v: %v", c, f)
		testing.expectf(t, rival.planted != [2]u64{} && identity(head) == rival.planted, "%v: the rival was replaced", c)
		testing.expectf(t, !c.first || rival.planted != original, "%v: the rival is the original file", c)
		testing.expectf(t, content(head) == (c.bytes if c.bytes != "" else before), "%v: the rival bytes changed", c)
		testing.expectf(t, !exists(x.root, engine.HEAD_TMP), "%v: the stage stayed", c)
		next: u64 = 2 if c.first else 1
		testing.expectf(t, !exists(x.root, fmt.tprintf("gen-%d", next)), "%v: the refused generation stayed", c)
		testing.expect(t, posix.unlink(strings.clone_to_cstring(head, context.temp_allocator)) == .OK)
		if c.first {
			if !testing.expect(t, rename_path(fmt.tprintf("%s/head.saved", x.root), head)) {return}
			expect_complete(t, x.dir, 1)
		}
		built, rf := engine.rebuild(x.dir, &x.target)
		testing.expect_value(t, rf, engine.Failure.None)
		testing.expect_value(t, built.generation, next)
		expect_complete(t, x.dir, next)
	}
}

// Moves a generation directory aside and leaves an empty private one there.
@(private = "file")
Move :: struct {
	root:       string,
	generation: u64,
	ran:        int,
	planted:    [2]u64,
}

@(private = "file")
move_generation :: proc(x: ^Move) {
	x.ran += 1
	name := fmt.tprintf("%s/gen-%d", x.root, x.generation)
	if rename_path(name, fmt.tprintf("%s/moved-%d", x.root, x.generation)) && make_dir(name, OWNER_DIR) {
		x.planted = identity(name)
	}
}

@(private = "file")
move_before_rename :: proc(data: rawptr, p: engine.Phase) -> bool {
	if p == .Before_Rename {move_generation((^Move)(data))}
	return false
}

@(private = "file")
move_at_recheck :: proc(data: rawptr) -> bool {
	move_generation((^Move)(data))
	return true
}

@(private = "file")
refuse_head_stage :: proc(data: rawptr, site: engine.Fault_Site, name: string) -> bool {
	return site == .Stage_Write && name == engine.HEAD_TMP
}

@(private = "file")
expect_both_kept :: proc(t: ^testing.T, x: ^Published, move: ^Move, head: string, loc := #caller_location) {
	testing.expect_value(t, move.ran, 1, loc = loc)
	substitute := fmt.tprintf("%s/gen-%d", x.root, move.generation)
	testing.expect(t, move.planted != [2]u64{} && identity(substitute) == move.planted, "the substitute was taken", loc = loc)
	for name in ([]string{engine.MANIFEST_NAME, "literal.db", "word.db"}) {
		testing.expect(t, exists(x.root, fmt.tprintf("moved-%d/%s", move.generation, name)), "the moved files were removed", loc = loc)
	}
	testing.expect_value(t, content(fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)), head, loc = loc)
	testing.expect(t, !exists(x.root, engine.HEAD_TMP), "the stage stayed", loc = loc)
	expect_complete(t, x.dir, 1, loc)
}

@(private = "file")
moved_generations_are_neither_published_nor_removed :: proc(t: ^testing.T) {
	x: Published
	defer published_close(&x)
	if !published_open(t, &x) {return}
	before := strings.clone(content(fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)), context.temp_allocator)

	published := Move{root = x.root, generation = 2}
	// lifetime: the hooks and `published` are used only during the call below.
	hooks := engine.Hooks{data = &published, fail = move_before_rename}
	_, f := engine.rebuild(x.dir, &x.target, &hooks)
	testing.expect_value(t, f, engine.Failure.Inaccessible)
	expect_both_kept(t, &x, &published, before)

	// The substitute holds gen-2, so this attempt fills gen-3. A later failure
	// must not clean up through either directory.
	cleaned := Move{root = x.root, generation = 3}
	// lifetime: the hooks and `cleaned` are used only during the call below.
	hooks = engine.Hooks{data = &cleaned, recheck = move_at_recheck, faults = refuse_head_stage}
	_, f = engine.rebuild(x.dir, &x.target, &hooks)
	testing.expect_value(t, f, engine.Failure.Engine)
	expect_both_kept(t, &x, &cleaned, before)

	built, rf := engine.rebuild(x.dir, &x.target)
	testing.expect_value(t, rf, engine.Failure.None)
	testing.expect_value(t, built.generation, u64(4))
	expect_complete(t, x.dir, 4)
}

// A failed close of the manifest or of either copied file stops the publication.
@(private = "file")
failed_closes_stop_the_publication :: proc(t: ^testing.T) {
	x: Published
	defer published_close(&x)
	if !published_open(t, &x) {return}
	head := fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)
	before := strings.clone(content(head), context.temp_allocator)
	old, of := engine.open_reader(x.dir)
	if !testing.expect_value(t, of, engine.Failure.None) {return}
	defer engine.reader_close(old)

	manifest := Op_Fault{site = .Manifest_Close, name = engine.MANIFEST_NAME}
	// lifetime: the hooks and `manifest` are used only during the call below.
	hooks := engine.Hooks{data = &manifest, faults = fail_operation}
	_, f := engine.rebuild(x.dir, &x.target, &hooks)
	testing.expect_value(t, manifest.hits, 1)
	testing.expect_value(t, f, engine.Failure.Engine)
	testing.expect_value(t, content(head), before)

	x.docs[0].body = "changed"
	x.target.vector.version[0] += 1
	for site in ([]engine.Fault_Site{.Copy_Source_Close, .Copy_Target_Close}) {
		for name in ([]string{"literal.db", "word.db"}) {
			copied := Op_Fault{site = site, name = name}
			// lifetime: the hooks and `copied` are used only during the call below.
			hooks = engine.Hooks{data = &copied, faults = fail_operation}
			_, sf := engine.sync(x.dir, &x.target, &hooks)
			testing.expectf(t, copied.hits == 1 && sf == .Engine, "%v %s: %d hits, %v", site, name, copied.hits, sf)
			testing.expect_value(t, content(head), before)
			testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
		}
	}
	built, sf := engine.sync(x.dir, &x.target)
	testing.expect_value(t, sf, engine.Failure.None)
	testing.expect_value(t, built.generation, u64(2))
	expect_complete(t, x.dir, 2)
	testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
}
