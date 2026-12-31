#+test
#+build darwin
package weblocal

import authlocal "../../authusers/local"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
preflight_test_imports :: proc() {
	_ = authlocal.open
	_ = mem.nil_allocator
	_ = os.get_env_alloc
	_ = strings.clone_to_cstring
	_ = posix.close
	_ = testing.fail
}

// A has its own native invocation. The existing lifecycle gate has a fixed
// test inventory and continues to exercise the ordinary mount independently.
when #config(WEB_ACCOUNT_PREFLIGHT_TESTS, false) {
	foreign import preflight_test_libc "system:c"
	@(default_calling_convention = "c")
	foreign preflight_test_libc {
		@(private, link_name = "flock")
		preflight_test_flock :: proc(fd, operation: i32) -> i32 ---
		@(private, link_name = "acl_init")
		preflight_test_acl_init :: proc(count: i32) -> rawptr ---
		@(private, link_name = "acl_create_entry")
		preflight_test_acl_create :: proc(acl, entry: ^rawptr) -> i32 ---
		@(private, link_name = "acl_set_tag_type")
		preflight_test_acl_tag :: proc(entry: rawptr, tag: i32) -> i32 ---
		@(private, link_name = "acl_set_qualifier")
		preflight_test_acl_subject :: proc(entry, uuid: rawptr) -> i32 ---
		@(private, link_name = "acl_get_permset")
		preflight_test_acl_perms :: proc(entry: rawptr, perms: ^rawptr) -> i32 ---
		@(private, link_name = "acl_add_perm")
		preflight_test_acl_add :: proc(perms: rawptr, permission: i32) -> i32 ---
		@(private, link_name = "acl_set_fd_np")
		preflight_test_acl_set :: proc(fd: i32, acl: rawptr, kind: i32) -> i32 ---
		@(private, link_name = "mbr_uid_to_uuid")
		preflight_test_uuid :: proc(uid: u32, uuid: ^[16]u8) -> i32 ---
	}

	@(private)
	PREFLIGHT_ORIGIN :: "http://localhost:8787"
	@(private)
	PREFLIGHT_IMAGE :: `{"version":2,"origin":"http://localhost:8787","users":[],"invitations":{}}`
	@(private)
	PREFLIGHT_FILES :: [?]cstring{"credentials.json", "store.lock", SESSION_DATABASE}

	@(private)
	preflight_cpath :: proc(base, tail: string, leaf := "") -> cstring {
		path, err := strings.concatenate({base, tail, leaf}, context.temp_allocator)
		if err != nil {return nil}
		name, clone_err := strings.clone_to_cstring(path, context.temp_allocator)
		return name if clone_err == nil else nil
	}

	@(private)
	preflight_fixture :: proc(t: ^testing.T) -> cstring {
		if !testing.expect(t, TEST_ROOT != "", "WEB_AUTH_TEST_ROOT must name private canonical scratch") {return nil}
		path := preflight_cpath(TEST_ROOT, "/preflight.XXXXXX")
		if !testing.expect(t, path != nil) {return nil}
		template := ([^]u8)(rawptr(path))
		if !testing.expect(t, posix.mkdtemp(template) != nil) {return nil}
		return path
	}

	@(private)
	preflight_remove :: proc(path: cstring) {
		if path == nil {return}
		dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if dir < 0 {return}
		for name in PREFLIGHT_FILES {_ = posix.unlinkat(dir, name, {})}
		_ = posix.unlinkat(dir, "saved", {})
		_ = posix.unlinkat(dir, "alias", {})
		_ = posix.close(dir)
		_ = posix.rmdir(path)
	}

	@(private)
	preflight_write :: proc(dir: posix.FD, name: cstring, contents: string, create := true) -> bool {
		flags := posix.O_Flags{.WRONLY, .NOFOLLOW, .CLOEXEC}
		if create {flags += {.CREAT, .EXCL}} else {flags += {.TRUNC}}
		mode := transmute(posix.mode_t)u16(0o600)
		fd := posix.openat(dir, name, flags, mode)
		if fd < 0 {return false}
		ok := posix.fchmod(fd, mode) == .OK
		for done := 0; ok && done < len(contents); {
			left := contents[done:]
			n := posix.write(fd, raw_data(left), uint(len(left)))
			if n < 0 && posix.errno() == .EINTR {continue}
			if n <= 0 {ok = false; break}
			done += int(n)
		}
		closed := posix.close(fd) == .OK
		return ok && closed
	}

	@(private)
	preflight_absent :: proc(dir: posix.FD, name: cstring) -> bool {
		s: posix.stat_t
		return posix.fstatat(dir, name, &s, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
	}

	@(private)
	Preflight_Load_Swap :: struct {
		path, saved, replacement: cstring,
		allocator:               mem.Allocator,
		taken:                   bool,
	}

	@(private)
	preflight_swap_on_load :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	                              old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		swap := (^Preflight_Load_Swap)(data)
		if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && !swap.taken {
			swap.taken = posix.rename(swap.path, swap.saved) == .OK &&
			             posix.rename(swap.replacement, swap.path) == .OK
		}
		return swap.allocator.procedure(swap.allocator.data, mode, size, alignment, old, old_size, loc)
	}

	@(private)
	preflight_put_acl :: proc(fd: posix.FD) -> bool {
		acl := preflight_test_acl_init(1)
		if acl == nil {return false}
		defer account_preflight_acl_free(acl)
		entry, perms: rawptr
		uuid: [16]u8
		return preflight_test_acl_create(&acl, &entry) == 0 && entry != nil &&
		       preflight_test_acl_tag(entry, 1) == 0 &&
		       preflight_test_uuid(u32(posix.geteuid()), &uuid) == 0 &&
		       preflight_test_acl_subject(entry, &uuid) == 0 &&
		       preflight_test_acl_perms(entry, &perms) == 0 && perms != nil &&
		       preflight_test_acl_add(perms, 2) == 0 &&
		       preflight_test_acl_set(i32(fd), acl, 0x100) == 0
	}

	@(test)
	account_preflight_is_read_only_with_missing_files_and_a_held_lock :: proc(t: ^testing.T) {
		path := preflight_fixture(t)
		if path == nil {return}
		defer preflight_remove(path)
		dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, dir >= 0) {return}
		defer posix.close(dir)

		pin: Account_Preflight
		if !testing.expect_value(t, account_preflight_open(&pin, string(path), PREFLIGHT_ORIGIN), Account_Preflight_Error.None) {return}
		defer testing.expect_value(t, account_preflight_close(&pin), Account_Preflight_Error.None)
		testing.expect_value(t, account_preflight_origin(&pin), PREFLIGHT_ORIGIN)
		for name in PREFLIGHT_FILES {testing.expect(t, preflight_absent(dir, name))}
		if !testing.expect(t, preflight_write(dir, "store.lock", "lock") &&
		   preflight_write(dir, SESSION_DATABASE, "opaque fixture")) {return}
		lock := posix.openat(dir, "store.lock", {.RDWR, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, lock >= 0) {return}
		defer posix.close(lock)
		if !testing.expect(t, preflight_test_flock(i32(lock), 2 | 4) == 0) {return}
		testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.None)
		testing.expect(t, preflight_absent(dir, "credentials.json"))
		for pair in ([?][2]string{{"/store.lock", "lock"}, {"/sessions.db", "opaque fixture"}}) {
			data, err := os.read_entire_file(string(preflight_cpath(string(path), pair[0])), context.temp_allocator)
			testing.expect(t, err == nil && string(data) == pair[1])
		}
		for name in ([?]cstring{"sessions.db-wal", "sessions.db-shm", "sessions.db-journal"}) {
			testing.expect(t, preflight_absent(dir, name))
		}
	}

	@(test)
	account_preflight_refuses_path_and_origin_aliases :: proc(t: ^testing.T) {
		path := preflight_fixture(t)
		if path == nil {return}
		defer preflight_remove(path)
		root := string(path)
		pin: Account_Preflight
		for origin in ([?]string{"http://localhost", "http://localhost:80", "http://localhost:0",
		     "http://localhost:08787", "http://localhost:65536", "http://LOCALHOST:8787",
		     "http://127.0.0.1:8787", "https://localhost:8787", "http://localhost:8787/"}) {
			testing.expect_value(t, account_preflight_open(&pin, root, origin), Account_Preflight_Error.Invalid_Origin)
		}
		testing.expect_value(t, account_preflight_open(&pin, "/a\x00b", PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_Root)
		for tail in ([?]string{"/", "/.", "/..", "//leaf", "/missing"}) {
			child := preflight_cpath(root, tail)
			if !testing.expect(t, child != nil) {return}
			testing.expect_value(t, account_preflight_open(&pin, string(child), PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_Root)
		}
		link := preflight_cpath(root, "/alias")
		if !testing.expect(t, posix.symlink(path, link) == .OK) {return}
		testing.expect_value(t, account_preflight_open(&pin, string(link), PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_Root)
		through := preflight_cpath(string(link), "/alias")
		testing.expect_value(t, account_preflight_open(&pin, string(through), PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_Root)
		if !testing.expect(t, posix.chmod(path, transmute(posix.mode_t)u16(0o750)) == .OK) {return}
		testing.expect_value(t, account_preflight_open(&pin, root, PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_Root)
		if !testing.expect(t, posix.chmod(path, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
		testing.expect_value(t, account_preflight_open(&pin, root, PREFLIGHT_ORIGIN, mem.nil_allocator()), Account_Preflight_Error.Invalid_Store)
		testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.Inactive)
		if !testing.expect_value(t, account_preflight_open(&pin, root, "http://localhost:65535"), Account_Preflight_Error.None) {return}
		testing.expect_value(t, account_preflight_close(&pin), Account_Preflight_Error.None)
	}

	@(test)
	account_preflight_observed_root_replacement_cannot_recover :: proc(t: ^testing.T) {
		path := preflight_fixture(t)
		if path == nil {return}
		saved := preflight_cpath(string(path), ".saved")
		defer preflight_remove(path)
		if !testing.expect(t, saved != nil) {return}
		defer preflight_remove(saved)
		pin: Account_Preflight
		if !testing.expect_value(t, account_preflight_open(&pin, string(path), PREFLIGHT_ORIGIN), Account_Preflight_Error.None) {return}
		defer testing.expect_value(t, account_preflight_close(&pin), Account_Preflight_Error.None)
		if !testing.expect(t, posix.rename(path, saved) == .OK &&
		   posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
		testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.Unsafe_Root)
		if !testing.expect(t, posix.rmdir(path) == .OK && posix.rename(saved, path) == .OK) {return}
		testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.Unsafe_Root)
		testing.expect_value(t, account_preflight_origin(&pin), "")
		fresh: Account_Preflight
		if !testing.expect_value(t, account_preflight_open(&fresh, string(path), PREFLIGHT_ORIGIN), Account_Preflight_Error.None) {return}
		testing.expect_value(t, account_preflight_close(&fresh), Account_Preflight_Error.None)
	}

	@(test)
	account_preflight_refuses_root_swap_during_authlocal_load :: proc(t: ^testing.T) {
		path := preflight_fixture(t)
		if path == nil {return}
		defer preflight_remove(path)
		replacement := preflight_fixture(t)
		if replacement == nil {return}
		defer preflight_remove(replacement)
		saved := preflight_cpath(string(path), ".saved")
		if !testing.expect(t, saved != nil) {return}
		defer preflight_remove(saved)

		swap := Preflight_Load_Swap{path, saved, replacement, context.allocator, false}
		// lifetime: the allocator is only used synchronously by this open.
		allocator := mem.Allocator{preflight_swap_on_load, &swap}
		pin: Account_Preflight
		if account_preflight_open(&pin, string(path), PREFLIGHT_ORIGIN, allocator) != .Unsafe_Root {
			_ = account_preflight_close(&pin)
			testing.fail(t)
			return
		}
		testing.expect(t, swap.taken)
		testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.Inactive)
	}

	@(test)
	account_preflight_checks_each_named_private_file_and_root_acl :: proc(t: ^testing.T) {
		path := preflight_fixture(t)
		if path == nil {return}
		defer preflight_remove(path)
		dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, dir >= 0) {return}
		defer posix.close(dir)
		for name in PREFLIGHT_FILES {
			pin: Account_Preflight
			defer if pin.held {_ = account_preflight_close(&pin)}
			root := string(path)
			leaf := preflight_cpath(root, "/", string(name))
			if !testing.expect(t, leaf != nil) {return}
			if !testing.expect(t, posix.symlinkat("missing", dir, name) == .OK) {return}
			testing.expect_value(t, account_preflight_open(&pin, root, PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_File)
			if !testing.expect(t, posix.unlinkat(dir, name, {}) == .OK &&
			   preflight_write(dir, name, PREFLIGHT_IMAGE)) {return}
			if !testing.expect(t, posix.chmod(leaf, transmute(posix.mode_t)u16(0o400)) == .OK) {return}
			testing.expect_value(t, account_preflight_open(&pin, root, PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_File)
			if !testing.expect(t, posix.chmod(leaf, transmute(posix.mode_t)u16(0o600)) == .OK &&
			   posix.link(leaf, preflight_cpath(root, "/alias")) == .OK) {return}
			testing.expect_value(t, account_preflight_open(&pin, root, PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_File)
			if !testing.expect(t, posix.unlinkat(dir, "alias", {}) == .OK) {return}
			if !testing.expect_value(t, account_preflight_open(&pin, root, PREFLIGHT_ORIGIN), Account_Preflight_Error.None) {return}
			f := posix.openat(dir, name, {.NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, f >= 0) {return}
			defer posix.close(f)
			if !testing.expect(t, preflight_put_acl(f)) {return}
			testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.Unsafe_File)
			testing.expect_value(t, account_preflight_close(&pin), Account_Preflight_Error.None)
			testing.expect_value(t, account_preflight_open(&pin, root, PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_File)
			if !testing.expect(t, posix.unlinkat(dir, name, {}) == .OK) {return}
		}
		if !testing.expect(t, preflight_put_acl(dir)) {return}
		pin: Account_Preflight
		testing.expect_value(t, account_preflight_open(&pin, string(path), PREFLIGHT_ORIGIN), Account_Preflight_Error.Unsafe_Root)
	}

	@(test)
	account_preflight_validates_rotated_images_and_rejects_incompatible_stores :: proc(t: ^testing.T) {
		path := preflight_fixture(t)
		if path == nil {return}
		defer preflight_remove(path)
		dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, dir >= 0) {return}
		defer posix.close(dir)
		if !testing.expect(t, preflight_write(dir, "credentials.json", PREFLIGHT_IMAGE)) {return}
		root := string(path)
		pin: Account_Preflight
		testing.expect_value(t, account_preflight_open(&pin, root, "http://localhost:8788"), Account_Preflight_Error.Origin_Mismatch)
		if !testing.expect_value(t, account_preflight_open(&pin, root, PREFLIGHT_ORIGIN), Account_Preflight_Error.None) {return}
		defer testing.expect_value(t, account_preflight_close(&pin), Account_Preflight_Error.None)

		users, opened := authlocal.open(root, PREFLIGHT_ORIGIN)
		if !testing.expect_value(t, opened, authlocal.Error.None) {return}
		issued, invited := authlocal.invite(&users, "fixture", {now = 1_800_000_000_000_000_000})
		defer authlocal.release_issued(&issued)
		if !testing.expect_value(t, invited, authlocal.Error.None) {return}
		testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.None)
		testing.expect(t, preflight_absent(dir, SESSION_DATABASE))
		incompatible := `{"version":1,"origin":"http://localhost:8787","users":[],"invitations":{}}`
		if !testing.expect(t, preflight_write(dir, "saved", incompatible) &&
		   posix.renameat(dir, "saved", dir, "credentials.json") == .OK) {return}
		testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.Invalid_Store)
		if !testing.expect(t, preflight_write(dir, "credentials.json", PREFLIGHT_IMAGE, false)) {return}
		testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.Invalid_Store)

		fresh: Account_Preflight
		if !testing.expect_value(t, account_preflight_open(&fresh, root, PREFLIGHT_ORIGIN), Account_Preflight_Error.None) {return}
		defer testing.expect_value(t, account_preflight_close(&fresh), Account_Preflight_Error.None)
		if !testing.expect(t, preflight_write(dir, "credentials.json", "malformed", false)) {return}
		testing.expect_value(t, account_preflight_revalidate(&fresh), Account_Preflight_Error.Invalid_Store)
	}

	@(test)
	account_preflight_rejects_fixed_file_replacement_with_equal_bytes :: proc(t: ^testing.T) {
		for name in ([?]cstring{"store.lock", SESSION_DATABASE}) {
			path := preflight_fixture(t)
			if path == nil {return}
			defer preflight_remove(path)
			dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, dir >= 0) {return}
			defer posix.close(dir)
			if !testing.expect(t, preflight_write(dir, name, "same bytes")) {return}
			pin: Account_Preflight
			if !testing.expect_value(t, account_preflight_open(&pin, string(path), PREFLIGHT_ORIGIN),
			   Account_Preflight_Error.None) {return}
			defer testing.expect_value(t, account_preflight_close(&pin), Account_Preflight_Error.None)
			if !testing.expect(t, posix.renameat(dir, name, dir, "saved") == .OK &&
			   preflight_write(dir, name, "same bytes")) {return}
			testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.File_Replaced)
			if !testing.expect(t, posix.renameat(dir, "saved", dir, name) == .OK) {return}
			testing.expect_value(t, account_preflight_revalidate(&pin), Account_Preflight_Error.File_Replaced)
		}
	}
}
