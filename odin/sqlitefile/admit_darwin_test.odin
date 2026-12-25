#+test
#+build darwin
package sqlitefile

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(private = "file")
RACERS :: 8

@(private = "file")
Racer :: struct {
	dir:       posix.FD,
	leaf:      Leaf,
	admission: Admission,
}

@(private = "file")
race :: proc(r: ^Racer) {
	r.leaf, r.admission = admit(r.dir, "raced.db", true)
}

// What the interposed steps did. The hooks run on the testing thread.
@(private = "file", thread_local)
hook_runs, hook_failures: int

// Another process makes the name between the first lookup and the create.
@(private = "file")
rival_creates :: proc(dir: posix.FD, name: cstring) {
	before_create = nil
	hook_runs += 1
	if !write_private(dir, name, "rival") {hook_failures += 1}
}

// Another process moves the new file away and puts its own at the name.
@(private = "file")
rival_replaces :: proc(dir: posix.FD, name: cstring) {
	after_create = nil
	hook_runs += 1
	if posix.renameat(dir, name, dir, "aside.db") != .OK {hook_failures += 1}
	if posix.renameat(dir, "spare.db", dir, name) != .OK {hook_failures += 1}
}

@(private = "file")
write_private :: proc(dir: posix.FD, name: cstring, content: string) -> bool {
	fd := posix.openat(dir, name, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	moded := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK
	written := posix.write(fd, raw_data(content), len(content)) == len(content)
	return posix.close(fd) == .OK && moded && written
}

@(private = "file")
identity :: proc(t: ^testing.T, dir: posix.FD, name: cstring) -> (Leaf, i64) {
	st: posix.stat_t
	testing.expect(t, posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) == .OK)
	return {u64(st.st_dev), u64(st.st_ino)}, i64(st.st_size)
}

@(private = "file")
folder :: proc(t: ^testing.T) -> (root: string, dir: posix.FD) {
	made, err := os.make_directory_temp("", "sqlitefile-admit-*", context.allocator)
	testing.expect(t, err == nil)
	dir = posix.open(strings.clone_to_cstring(made, context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	testing.expect(t, dir >= 0)
	return made, dir
}

@(test)
racing_creators_admit_one_private_leaf :: proc(t: ^testing.T) {
	root, dir := folder(t)
	defer delete(root)
	defer os.remove_all(root)
	defer posix.close(dir)
	racers: [RACERS]Racer
	workers: [RACERS]^thread.Thread
	for &racer, i in racers {
		racer.dir = dir
		// lifetime: the racers array outlives the workers, which are joined below
		workers[i] = thread.create_and_start_with_poly_data(&racer, race)
		testing.expect(t, workers[i] != nil)
	}
	for worker in workers {
		if worker != nil {thread.destroy(worker)}
	}
	for racer in racers {
		testing.expect_value(t, racer.admission, Admission.Admitted)
		testing.expect_value(t, racer.leaf, racers[0].leaf)
	}
	st: posix.stat_t
	testing.expect(t, posix.fstatat(dir, "raced.db", &st, {.SYMLINK_NOFOLLOW}) == .OK && private_file(st))
	lost, creation := make_leaf(dir, "raced.db")
	testing.expect_value(t, creation, Creation.Lost)
	testing.expect_value(t, lost, Leaf{})
	// A creator that loses to another process takes the file that is there.
	hook_runs, hook_failures = 0, 0
	before_create = rival_creates
	defer before_create = nil
	leaf, admission := admit(dir, "late.db", true)
	testing.expect_value(t, hook_runs, 1)
	testing.expect_value(t, hook_failures, 0)
	testing.expect_value(t, admission, Admission.Admitted)
	winner, size := identity(t, dir, "late.db")
	testing.expect_value(t, leaf, winner)
	testing.expect_value(t, size, i64(len("rival")))
	free_all(context.temp_allocator)
}

@(test)
only_a_private_regular_leaf_is_admitted :: proc(t: ^testing.T) {
	root, dir := folder(t)
	defer delete(root)
	defer os.remove_all(root)
	defer posix.close(dir)
	_, absent := admit(dir, "a.db", false)
	testing.expect_value(t, absent, Admission.Absent)
	st: posix.stat_t
	testing.expect(t, posix.fstatat(dir, "a.db", &st, {.SYMLINK_NOFOLLOW}) != .OK, "a read created the leaf")
	_, made := admit(dir, "a.db", true)
	testing.expect_value(t, made, Admission.Admitted)

	testing.expect(t, posix.symlinkat("a.db", dir, "link.db") == .OK)
	_, linked := admit(dir, "link.db", true)
	testing.expect_value(t, linked, Admission.Unsafe)
	testing.expect(t, posix.linkat(dir, "a.db", dir, "twin.db", {}) == .OK)
	_, twin := admit(dir, "a.db", false)
	testing.expect_value(t, twin, Admission.Unsafe)
	testing.expect(t, posix.unlinkat(dir, "twin.db", {}) == .OK)
	testing.expect(t, posix.fchmodat(dir, "a.db", {.IRUSR, .IWUSR, .IRGRP}, {}) == .OK)
	_, wide := admit(dir, "a.db", false)
	testing.expect_value(t, wide, Admission.Unsafe)

	// A private file put over a new leaf is not the file that was created.
	testing.expect(t, write_private(dir, "spare.db", "replacement"))
	spare, _ := identity(t, dir, "spare.db")
	hook_runs, hook_failures = 0, 0
	after_create = rival_replaces
	defer after_create = nil
	leaf, swapped := admit(dir, "new.db", true)
	testing.expect_value(t, hook_runs, 1)
	testing.expect_value(t, hook_failures, 0)
	testing.expect_value(t, swapped, Admission.Unsafe)
	testing.expect_value(t, leaf, Leaf{})
	created, created_size := identity(t, dir, "aside.db")
	standing, standing_size := identity(t, dir, "new.db")
	testing.expect(t, created != standing)
	testing.expect_value(t, standing, spare)
	testing.expect_value(t, created_size, i64(0))
	testing.expect_value(t, standing_size, i64(len("replacement")))
	free_all(context.temp_allocator)
}
