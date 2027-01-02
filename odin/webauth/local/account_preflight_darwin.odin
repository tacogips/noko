#+build darwin
package weblocal

import au "../../authusers"
import authlocal "../../authusers/local"
import "core:mem"
import "core:strings"
import "core:sys/posix"

foreign import account_preflight_libc "system:c"

@(default_calling_convention = "c")
foreign account_preflight_libc {
	@(private, link_name = "__error")
	account_preflight_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	account_preflight_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	account_preflight_acl_free :: proc(acl: rawptr) -> i32 ---
}

Account_Preflight_Error :: enum u8 {
	Inactive,
	None,
	Invalid_Origin,
	Unsafe_Root,
	Unsafe_File,
	File_Replaced,
	Origin_Mismatch,
	Invalid_Store,
	Changing_Store,
	Io,
}

@(private)
ACCOUNT_ROOT_CAP :: 1000 // authlocal's path bound
@(private)
ACCOUNT_DEPTH_CAP :: 64 // including /
@(private)
ACCOUNT_ACL_EXTENDED :: 0x100

// Webhost compares its pinned home walk with the account root walk.
Account_Pin :: struct {
	device, inode: u64,
}

Account_Chain :: struct {
	count: int,
	ids:   [ACCOUNT_DEPTH_CAP]Account_Pin,
}

@(private)
Account_File :: struct {
	present: bool,
	info:    posix.stat_t,
}

// One serving owner holds this value by pointer from open through close.
// The directory stays open even after refusal so its inode cannot be reused.
// Path and origin storage belong to the owner. The preflight only retains
// filesystem observations and is used by the isolated, public-only launch.
Account_Preflight :: struct {
	held:       bool,
	result:     Account_Preflight_Error,
	dir:        posix.FD,
	path:       [ACCOUNT_ROOT_CAP]u8,
	path_len:   int,
	chain:      Account_Chain,
	origin:     au.Origin,
	observed:   bool,
	image:      Account_File,
	lock, db:   Account_File,
}

@(private = "file")
account_pin :: proc(s: posix.stat_t) -> Account_Pin {
	return {u64(u32(s.st_dev)), u64(s.st_ino)}
}

@(private = "file")
account_no_acl :: proc(fd: posix.FD) -> bool {
	account_preflight_errno()^ = 0
	acl := account_preflight_acl_get(i32(fd), ACCOUNT_ACL_EXTENDED)
	if acl == nil {return posix.errno() == .ENOENT}
	_ = account_preflight_acl_free(acl)
	return false
}

@(private = "file")
account_private_mode :: proc(s: posix.stat_t, mode: u16) -> bool {
	return transmute(u16)s.st_mode == mode && u32(s.st_uid) == u32(posix.geteuid())
}

@(private = "file")
account_exact_path :: proc(fd: posix.FD, want: string) -> bool {
	path: [1024]u8
	F_GETPATH :: 50
	return posix.fcntl(fd, posix.FCNTL_Cmd(F_GETPATH), &path) == 0 &&
	       string(path[:len(want)]) == want && path[len(want)] == 0
}

@(private = "file")
account_path_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > ACCOUNT_ROOT_CAP || path[0] != '/' {return false}
	start, depth := 1, 1
	for i in 1 ..= len(path) {
		if i < len(path) {
			if path[i] == 0 {return false}
			if path[i] != '/' {continue}
		}
		part := path[start:i]
		if part == "" || part == "." || part == ".." || len(part) > 255 {return false}
		depth += 1
		if depth > ACCOUNT_DEPTH_CAP {return false}
		start = i + 1
	}
	return true
}

@(private = "file")
account_walk :: proc(path: string) -> (posix.FD, Account_Chain, Account_Preflight_Error) {
	chain: Account_Chain
	flags := posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}
	dir := posix.open("/", flags)
	if dir < 0 {return -1, {}, .Unsafe_Root}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {continue}
		s: posix.stat_t
		if posix.fstat(dir, &s) != .OK {
			_ = posix.close(dir)
			return -1, {}, .Io
		}
		chain.ids[chain.count] = account_pin(s)
		chain.count += 1
		name: [256]u8
		copy(name[:255], path[start:i])
		next := posix.openat(dir, cstring(&name[0]), flags)
		if posix.close(dir) != .OK {
			if next >= 0 {_ = posix.close(next)}
			return -1, {}, .Io
		}
		if next < 0 {return -1, {}, .Unsafe_Root}
		dir = next
		start = i + 1
	}
	s: posix.stat_t
	if !account_root_stat(dir, path, &s) {
		_ = posix.close(dir)
		return -1, {}, .Unsafe_Root
	}
	chain.ids[chain.count] = account_pin(s)
	chain.count += 1
	return dir, chain, .None
}

@(private = "file")
account_root_stat :: proc(dir: posix.FD, path: string, s: ^posix.stat_t) -> bool {
	return posix.fstat(dir, s) == .OK && account_private_mode(s^, 0o040700) &&
	       account_no_acl(dir) && account_exact_path(dir, path)
}

@(private = "file")
account_root_current :: proc(pin: ^Account_Preflight) -> Account_Preflight_Error {
	path := string(pin.path[:pin.path_len])
	s: posix.stat_t
	if !account_root_stat(pin.dir, path, &s) ||
	   account_pin(s) != pin.chain.ids[pin.chain.count - 1] {return .Unsafe_Root}
	dir, chain, err := account_walk(path)
	if err != .None {return err}
	if posix.close(dir) != .OK {return .Io}
	return .None if chain == pin.chain else .Unsafe_Root
}

@(private = "file")
account_file_id_equal :: proc(a, b: posix.stat_t) -> bool {
	return account_pin(a) == account_pin(b) && a.st_birthtimespec == b.st_birthtimespec && a.st_gen == b.st_gen
}

@(private = "file")
account_image_equal :: proc(a, b: Account_File) -> bool {
	if a.present != b.present {return false}
	if !a.present {return true}
	return account_file_id_equal(a.info, b.info) && a.info.st_size == b.info.st_size &&
	       a.info.st_mtim == b.info.st_mtim && a.info.st_ctim == b.info.st_ctim
}

@(private = "file")
account_private_file :: proc(s: posix.stat_t) -> bool {
	return account_private_mode(s, 0o100600) && s.st_nlink == 1
}

// A stat before open avoids opening non-regular objects. The descriptor and
// the fresh name then have to agree. A racing credential rename can be retried.
@(private = "file")
account_file :: proc(dir: posix.FD, name: cstring) -> (Account_File, Account_Preflight_Error) {
	named: posix.stat_t
	if posix.fstatat(dir, name, &named, {.SYMLINK_NOFOLLOW}) != .OK {
		return {}, .None if posix.errno() == .ENOENT else .Unsafe_File
	}
	if !account_private_file(named) {return {}, .Unsafe_File}
	fd := posix.openat(dir, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, .Changing_Store if posix.errno() == .ENOENT else .Unsafe_File}
	held: posix.stat_t
	read := posix.fstat(fd, &held) == .OK
	safe := read && account_private_file(held) && account_no_acl(fd)
	linked: posix.stat_t
	named_now := posix.fstatat(dir, name, &linked, {.SYMLINK_NOFOLLOW}) == .OK
	missing := !named_now && posix.errno() == .ENOENT
	if posix.close(fd) != .OK {return {}, .Io}
	if !read || (!named_now && !missing) {return {}, .Io}
	if missing || !account_file_id_equal(named, held) || !account_file_id_equal(held, linked) {
		return {}, .Changing_Store
	}
	if !safe || !account_private_file(linked) {return {}, .Unsafe_File}
	file := Account_File{true, held}
	if !account_image_equal(file, {true, linked}) {return {}, .Changing_Store}
	return file, .None
}

@(private = "file")
account_fixed_file :: proc(dir: posix.FD, name: cstring, before: Account_File) -> (Account_File, Account_Preflight_Error) {
	file, err := account_file(dir, name)
	if err != .None {return {}, .File_Replaced if err == .Changing_Store else err}
	if before.present && (!file.present || !account_file_id_equal(before.info, file.info)) {
		return {}, .File_Replaced
	}
	return file, .None
}

@(private = "file")
account_observe :: proc(pin: ^Account_Preflight, allocator: mem.Allocator) -> Account_Preflight_Error {
	for _ in 0 ..< 4 {
		root := account_root_current(pin)
		if root != .None {return root}
		lock, lock_err := account_fixed_file(pin.dir, "store.lock", pin.lock)
		if lock_err != .None {return lock_err}
		db, db_err := account_fixed_file(pin.dir, SESSION_DATABASE, pin.db)
		if db_err != .None {return db_err}
		pin.lock, pin.db = lock, db
		image, image_err := account_file(pin.dir, "credentials.json")
		if image_err == .Changing_Store {continue}
		if image_err != .None {return image_err}

		load_err := authlocal.Error.None
		if !pin.observed || !account_image_equal(image, pin.image) {
			// authlocal owns the decode. Bracket its pathname read with root
			// and credential observations before caching this image's stamp.
			root = account_root_current(pin)
			if root != .None {return root}
			_, load_err = authlocal.open(string(pin.path[:pin.path_len]), au.origin_text(&pin.origin), allocator)
		}

		root = account_root_current(pin)
		if root != .None {return root}
		lock, lock_err = account_fixed_file(pin.dir, "store.lock", lock)
		if lock_err != .None {return lock_err}
		db, db_err = account_fixed_file(pin.dir, SESSION_DATABASE, db)
		if db_err != .None {return db_err}
		// Keep stable-file observations even if a credential rename races this attempt.
		pin.lock, pin.db = lock, db
		after, after_err := account_file(pin.dir, "credentials.json")
		if after_err == .Changing_Store {continue}
		if after_err != .None {return after_err}
		if !account_image_equal(image, after) {continue}
		root = account_root_current(pin)
		if root != .None {return root}
		if load_err == .Origin_Mismatch {return .Origin_Mismatch}
		if load_err != .None {return .Invalid_Store}
		pin.observed, pin.image = true, after
		return .None
	}
	return .Changing_Store
}

// Open an existing private root for Slice A. Use a zero-initialized owner.
// The caller checks disjointness and the actual listener port before readiness.
account_preflight_open :: proc(pin: ^Account_Preflight, path, origin: string, allocator := context.allocator) -> Account_Preflight_Error {
	if pin == nil || pin.held {return .Inactive}
	prefix :: "http://localhost:"
	if len(origin) > len(prefix) + 5 || !strings.has_prefix(origin, prefix) {return .Invalid_Origin}
	canonical, valid := au.parse_origin(origin)
	if !valid || au.origin_text(&canonical) != origin {return .Invalid_Origin}
	if !account_path_ok(path) {return .Unsafe_Root}
	dir, chain, err := account_walk(path)
	if err != .None {return err}

	building := Account_Preflight{held = true, dir = dir, chain = chain, origin = canonical, path_len = len(path)}
	copy(building.path[:], path)
	building.result = account_observe(&building, allocator)
	if building.result != .None {
		if posix.close(dir) != .OK {return .Io}
		return building.result
	}
	pin^ = building
	return .None
}

// Observe custody before readiness and at each host authority boundary. The
// first refusal is absorbing until close, even if the original path returns.
account_preflight_revalidate :: proc(pin: ^Account_Preflight, allocator := context.allocator) -> Account_Preflight_Error {
	if pin == nil || !pin.held {return .Inactive}
	if pin.result == .None {pin.result = account_observe(pin, allocator)}
	return pin.result
}

// Borrowed until close. Readiness still requires a successful revalidation.
account_preflight_origin :: proc(pin: ^Account_Preflight) -> string {
	if pin == nil || !pin.held || pin.result != .None {return ""}
	return au.origin_text(&pin.origin)
}

// Consume the root descriptor. Call only after the host has drained.
account_preflight_close :: proc(pin: ^Account_Preflight) -> Account_Preflight_Error {
	if pin == nil || !pin.held {return .Inactive}
	err := posix.close(pin.dir)
	pin^ = {}
	return .None if err == .OK else .Io
}
