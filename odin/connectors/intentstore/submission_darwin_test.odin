#+test
package intentstore

import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"

_ :: sync // Used by the audit build.

SUBMISSION_TEST_LEAF :: "social-v1-00000000000000000000000000000001-7"

@(private)
submission_fixture :: proc(t: ^testing.T) -> (string, posix.FD) {
	parent, found := os.lookup_env_alloc("TMPDIR", context.allocator)
	defer delete(parent)
	if !testing.expect(t, found && len(parent) > 0 && parent[0] == '/') {return "", -1}
	path, err := os.make_directory_temp(parent, "submission-lock-*", context.allocator)
	if !testing.expect(t, err == nil) {return "", -1}
	name, alloc_err := strings.clone_to_cstring(path, context.allocator)
	if testing.expect(t, alloc_err == nil) {
		defer delete(name)
		dir := posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if testing.expect(t, dir >= 0) {
			if testing.expect(t, posix.fchmod(dir, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return path, dir}
			testing.expect(t, posix.close(dir) == .OK)
		}
	}
	testing.expect(t, os.remove_all(path) == nil)
	delete(path)
	return "", -1
}

@(private)
submission_fixture_close :: proc(t: ^testing.T, path: string, dir: posix.FD) {
	testing.expect(t, posix.close(dir) == .OK)
	testing.expect(t, os.remove_all(path) == nil)
	delete(path)
}

@(private)
expect_submission_refused :: proc(t: ^testing.T, dir: posix.FD) {
	fd := lock_submission(dir, SUBMISSION_TEST_LEAF)
	if !testing.expect_value(t, fd, posix.FD(-1)) && fd >= 0 {
		testing.expect(t, race_close(fd) == .OK)
	}
}

@(private)
same_submission_entry :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode &&
	       a.st_uid == b.st_uid && a.st_nlink == b.st_nlink && a.st_size == b.st_size
}

@(test)
submission_creates_private_persistent_inode :: proc(t: ^testing.T) {
	path, dir := submission_fixture(t)
	if dir < 0 {return}
	defer submission_fixture_close(t, path, dir)
	opened, named: posix.stat_t
	if !testing.expect(t, posix.fstatat(dir, SUBMISSION_TEST_LEAF, &named, {.SYMLINK_NOFOLLOW}) != .OK &&
	                  posix.errno() == .ENOENT) {return}
	{
		fd := lock_submission(dir, SUBMISSION_TEST_LEAF)
		if !testing.expect(t, fd >= 0) {return}
		defer testing.expect(t, race_close(fd) == .OK)
		if !testing.expect(t, posix.fstat(fd, &opened) == .OK) {return}
		testing.expect(t, u32(transmute(posix._mode_t)opened.st_mode) == 0o100600 &&
		               opened.st_uid == posix.geteuid() && opened.st_nlink == 1 && opened.st_size == 0)
	}
	if !testing.expect(t, posix.fstatat(dir, SUBMISSION_TEST_LEAF, &named, {.SYMLINK_NOFOLLOW}) == .OK) {return}
	testing.expect(t, same_submission_entry(opened, named))
}

@(test)
submission_reopens_preexisting_inode_without_replacement :: proc(t: ^testing.T) {
	path, dir := submission_fixture(t)
	if dir < 0 {return}
	defer submission_fixture_close(t, path, dir)
	seed := posix.openat(dir, SUBMISSION_TEST_LEAF, {.RDWR, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, seed >= 0) {return}
	defer testing.expect(t, posix.close(seed) == .OK)
	if !testing.expect(t, posix.fchmod(seed, {.IRUSR, .IWUSR}) == .OK) {return}
	lock := lock_submission(dir, SUBMISSION_TEST_LEAF)
	if !testing.expect(t, lock >= 0) {return}
	defer testing.expect(t, race_close(lock) == .OK)
	original, opened: posix.stat_t
	if !testing.expect(t, posix.fstat(seed, &original) == .OK && posix.fstat(lock, &opened) == .OK) {return}
	testing.expect(t, same_submission_entry(original, opened))
}

@(test)
submission_refuses_held_inode_across_independent_fds :: proc(t: ^testing.T) {
	path, dir := submission_fixture(t)
	if dir < 0 {return}
	defer submission_fixture_close(t, path, dir)
	{
		holder := lock_submission(dir, SUBMISSION_TEST_LEAF)
		if !testing.expect(t, holder >= 0) {return}
		defer testing.expect(t, race_close(holder) == .OK)
		probe := posix.openat(dir, SUBMISSION_TEST_LEAF, {.RDWR, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, probe >= 0) {return}
		defer testing.expect(t, posix.close(probe) == .OK)
		if !testing.expect(t, intent_flock(probe, 2 | 4) == -1 && posix.errno() == .EWOULDBLOCK) {return}
		expect_submission_refused(t, dir)
	}
	reopened := lock_submission(dir, SUBMISSION_TEST_LEAF)
	if !testing.expect(t, reopened >= 0) {return}
	testing.expect(t, race_close(reopened) == .OK)
}

@(test)
submission_rejects_unsafe_existing_metadata :: proc(t: ^testing.T) {
	path, dir := submission_fixture(t)
	if dir < 0 {return}
	defer submission_fixture_close(t, path, dir)
	Defect :: enum {Mode, Contents, Links}
	for defect in Defect {
		fd := posix.openat(dir, SUBMISSION_TEST_LEAF, {.RDWR, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
		if !testing.expect(t, fd >= 0) {return}
		defer testing.expect(t, posix.close(fd) == .OK)
		defer testing.expect(t, posix.unlinkat(dir, SUBMISSION_TEST_LEAF, {}) == .OK)
		mode: posix.mode_t = {.IRUSR, .IWUSR, .IRGRP} if defect == .Mode else {.IRUSR, .IWUSR}
		if !testing.expect(t, posix.fchmod(fd, mode) == .OK) {return}
		switch defect {
		case .Mode:
		case .Contents:
			payload := [1]u8{0x5a}
			if !testing.expect(t, write_all(fd, payload[:])) {return}
		case .Links:
			if !testing.expect(t, posix.linkat(dir, SUBMISSION_TEST_LEAF, dir, "other-link", {}) == .OK) {return}
		}
		before, after: posix.stat_t
		if !testing.expect(t, posix.fstat(fd, &before) == .OK) {return}
		expect_submission_refused(t, dir)
		if !testing.expect(t, posix.fstatat(dir, SUBMISSION_TEST_LEAF, &after, {.SYMLINK_NOFOLLOW}) == .OK) {return}
		testing.expect(t, same_submission_entry(before, after))
	}
}

@(test)
submission_rejects_symlink_and_preserves_target :: proc(t: ^testing.T) {
	path, dir := submission_fixture(t)
	if dir < 0 {return}
	defer submission_fixture_close(t, path, dir)
	target := posix.openat(dir, "sentinel", {.RDWR, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, target >= 0) {return}
	defer testing.expect(t, posix.close(target) == .OK)
	if !testing.expect(t, posix.fchmod(target, {.IRUSR, .IWUSR}) == .OK) {return}
	if !testing.expect(t, posix.symlinkat("sentinel", dir, SUBMISSION_TEST_LEAF) == .OK) {return}
	before_link, after_link, before_target, after_target: posix.stat_t
	if !testing.expect(t, posix.fstatat(dir, SUBMISSION_TEST_LEAF, &before_link, {.SYMLINK_NOFOLLOW}) == .OK &&
	                  posix.fstat(target, &before_target) == .OK) {return}
	expect_submission_refused(t, dir)
	if !testing.expect(t, posix.fstatat(dir, SUBMISSION_TEST_LEAF, &after_link, {.SYMLINK_NOFOLLOW}) == .OK &&
	                  posix.fstatat(dir, "sentinel", &after_target, {.SYMLINK_NOFOLLOW}) == .OK) {return}
	testing.expect(t, same_submission_entry(before_link, after_link) && same_submission_entry(before_target, after_target))
}

@(test)
submission_rejects_non_private_directory_before_creation :: proc(t: ^testing.T) {
	path, dir := submission_fixture(t)
	if dir < 0 {return}
	defer submission_fixture_close(t, path, dir)
	if !testing.expect(t, posix.fchmod(dir, {.IRUSR, .IWUSR, .IXUSR, .IXGRP}) == .OK) {return}
	expect_submission_refused(t, dir)
	entry: posix.stat_t
	testing.expect(t, posix.fstatat(dir, SUBMISSION_TEST_LEAF, &entry, {.SYMLINK_NOFOLLOW}) != .OK &&
	               posix.errno() == .ENOENT)
}

when RACE_AUDIT {
	@(test)
	submission_audits_exclusive_open_and_eexist_lookup :: proc(t: ^testing.T) {
		path, dir := submission_fixture(t)
		if dir < 0 {return}
		defer submission_fixture_close(t, path, dir)
		link :: "social-v1-00000000000000000000000000000002-7"
		if !testing.expect(t, posix.symlinkat(SUBMISSION_TEST_LEAF, dir, link) == .OK) {return}
		info: posix.stat_t
		if !testing.expect(t, posix.fstat(dir, &info) == .OK) {return}
		audit, err := new(struct {area: Race_Area, ticket: u64})
		if !testing.expect(t, err == nil) {return}
		defer free(audit)
		area := &audit.area
		area.header = {
			magic = {'N', 'X', 'R', 'A', 'U', 'D', '0', '1'}, version = 1, role = 1,
			nonce = {0 = 1}, invocation = {0 = 1}, binary = {0 = 1},
			device = u64(u32(info.st_dev)), inode = u64(info.st_ino),
		}
		if !testing.expect(t, race_start(area, &audit.ticket)) {return}
		for _ in 0 ..< 2 {
			lock := lock_submission(dir, SUBMISSION_TEST_LEAF)
			if testing.expect(t, lock >= 0) {testing.expect(t, race_close(lock) == .OK)}
		}
		refused := lock_submission(dir, link)
		if !testing.expect_value(t, refused, posix.FD(-1)) && refused >= 0 {
			testing.expect(t, race_close(refused) == .OK)
		}
		if !testing.expect(t, race_stop()) {return}

		want_flags := [?]i64{0x01000b06, 0x01000b06, 0x01000106, 0x01000b06, 0x01000106}
		want_modes := [?]i64{0o600, 0o600, 0, 0o600, 0}
		want_errors := [?]i64{0, i64(posix.EEXIST), 0, i64(posix.EEXIST), i64(posix.ELOOP)}
		begins, ends := 0, 0
		for slot in area.slots[:sync.atomic_load(&area.header.count)] {
			if slot.code != .Open {continue}
			if slot.stage == 1 {
				if !testing.expect(t, begins < len(want_flags)) {return}
				testing.expect(t, slot.values[0] == i64(dir) && slot.values[1] == want_flags[begins] &&
				               slot.values[2] == want_modes[begins])
				begins += 1
			} else if slot.stage == 2 {
				if !testing.expect(t, ends < len(want_errors)) {return}
				testing.expect_value(t, slot.error, want_errors[ends])
				if want_errors[ends] == 0 {
					testing.expect(t, slot.result >= 0 && slot.descriptor != 0)
				} else {
					testing.expect(t, slot.result == -1 && slot.descriptor == 0)
				}
				ends += 1
			}
		}
		testing.expect(t, begins == len(want_flags) && ends == len(want_errors))
	}
}
