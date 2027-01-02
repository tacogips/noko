package imagenative

import "core:strings"
import "core:sys/posix"
import image ".."
import dd "../../desktopdelivery"

@(private)
Held_Metadata_Custody :: struct {
	user: rawptr,
	// The owner holds exclusive writer custody continuously and checks the
	// current lease and authorization for this exact scope synchronously.
	// The callback must leave the tree and the borrowed descriptors intact.
	current: proc(rawptr, Held_Metadata_Scope) -> dd.Error,
}

@(private)
Held_Metadata_Create_Failure :: struct {
	primary, cleanup: dd.Error,
	// The owner must contain the slot when true. No identity is published
	// on failure, and automatic removal of the named entry is unsafe.
	entry_may_exist: bool,
}

@(private)
HELD_METADATA_OPEN_DIR :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}

@(private)
read_create_progress :: #force_inline proc($checked: bool, c: ^Read_Checks, units: u64) -> bool {
	when checked {
		return read_file_progress(c, units)
	} else {
		return true
	}
}

@(private = "file")
held_metadata_private_directory :: proc(st: posix.stat_t) -> bool {
	return held_metadata_type_valid(st, .Directory) && st.st_uid == posix.geteuid() &&
	       transmute(u16)st.st_mode == 0o040700
}

@(private = "file")
held_metadata_fresh_stat :: proc(st: posix.stat_t, scope: Held_Metadata_Scope) -> bool {
	id := held_metadata_identity(st).id
	if !held_metadata_id_valid(id) || id.device != scope.parent.device do return false
	if scope.kind == .Directory do return held_metadata_private_directory(st) && st.st_nlink == 2
	return held_metadata_type_valid(st, .File) && st.st_uid == posix.geteuid() &&
	       transmute(u16)st.st_mode == 0o100600 && st.st_size == 0
}

// lifetime: root, parent, scope and custody borrow for this synchronous call.
// The caller holds the independent lease throughout, including subsequent
// use. On success the caller owns fd and the fixed creation pin.
@(private)
held_metadata_capture_create :: proc(root_fd, parent_fd: posix.FD, scope: Held_Metadata_Scope,
                                     custody: Held_Metadata_Custody) -> (posix.FD, Held_Metadata_Pin, Held_Metadata_Create_Failure) {
	return held_metadata_capture_create_impl(root_fd, parent_fd, scope, custody, false, nil, posix.close, posix.fstatat)
}

// lifetime: c borrows the same latch as surrounding work, including the
// metadata reads and all custody sites. On veto Invalid is a placeholder.
// Preserve the saved outcome, cleanup and entry_may_exist independently.
@(private)
held_metadata_capture_create_checked :: proc(
	c: ^Read_Checks, root_fd, parent_fd: posix.FD, scope: Held_Metadata_Scope, custody: Held_Metadata_Custody,
) -> (posix.FD, Held_Metadata_Pin, Held_Metadata_Create_Failure) {
	return held_metadata_capture_create_impl(root_fd, parent_fd, scope, custody, true, c, posix.close, posix.fstatat)
}

@(private = "file")
held_metadata_capture_create_impl :: proc(
	root_fd, parent_fd: posix.FD, scope: Held_Metadata_Scope, custody: Held_Metadata_Custody,
	$checked: bool, c: ^Read_Checks, $close: type_of(posix.close), $first_named: type_of(posix.fstatat),
) -> (posix.FD, Held_Metadata_Pin, Held_Metadata_Create_Failure) {
	binding, bound := held_metadata_binding(scope)
	if bound != .None || scope.slot == "" do return -1, {}, {primary = .Pin}
	if custody.current == nil do return -1, {}, {primary = .Authority}

	siblings := Held_Metadata_Siblings{allocator = context.allocator}
	fd, held, stamp, failure := held_metadata_create_work(root_fd, parent_fd, scope, custody, &siblings, checked, c, first_named)
	if failure != {} && fd >= 0 {
		if close(fd) != .OK && failure.cleanup == .None do failure.cleanup = .IO
		fd = -1
	}
	released := held_metadata_free_siblings(&siblings, checked)
	if failure.cleanup == .None do failure.cleanup = released
	if failure == {} && !read_create_progress(checked, c, 0) do failure.primary = .Invalid
	if failure != {} {
		if fd >= 0 {
			failure.entry_may_exist = true
			if close(fd) != .OK && failure.cleanup == .None do failure.cleanup = .IO
		}
		return -1, {}, failure
	}
	return fd, {binding, held_metadata_identity(held), stamp}, {}
}

@(private = "file")
held_metadata_create_current :: proc(
	custody: Held_Metadata_Custody, scope: Held_Metadata_Scope, $checked: bool, c: ^Read_Checks,
) -> dd.Error {
	if !read_create_progress(checked, c, 1) do return .Invalid
	if err := custody.current(custody.user, scope); err != .None do return err
	if !read_create_progress(checked, c, 0) do return .Invalid
	return .None
}

// A successful stat still needs a sampled euid check. Classify a malformed
// type or a failed ownership comparison before the next forward sample.
@(private = "file")
held_metadata_check_create_parent :: proc(st: posix.stat_t, $checked: bool, c: ^Read_Checks) -> dd.Error {
	if !held_metadata_type_valid(st, .Directory) do return .Identity
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) do return .Invalid
	if st.st_uid != posix.geteuid() || transmute(u16)st.st_mode != 0o040700 do return .Identity
	return .None
}

@(private = "file")
held_metadata_create_work :: proc(
	root_fd, parent_fd: posix.FD, scope: Held_Metadata_Scope, custody: Held_Metadata_Custody,
	siblings: ^Held_Metadata_Siblings, $checked: bool, c: ^Read_Checks, $first_named: type_of(posix.fstatat),
) -> (posix.FD, posix.stat_t, Held_Metadata_Stamp, Held_Metadata_Create_Failure) {
	if err := held_metadata_create_current(custody, scope, checked, c); err != .None {
		return -1, {}, {}, {primary = err}
	}
	root, parent: posix.stat_t
	if !read_create_progress(checked, c, 1) do return -1, {}, {}, {primary = .Invalid}
	if posix.fstat(root_fd, &root) != .OK do return -1, {}, {}, {primary = .IO}
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) {
		return -1, {}, {}, {primary = .Invalid}
	}
	if posix.fstat(parent_fd, &parent) != .OK do return -1, {}, {}, {primary = .IO}
	if held_metadata_identity(root).id != scope.root || held_metadata_identity(parent).id != scope.parent {
		return -1, {}, {}, {primary = .Identity}
	}
	if err := held_metadata_check_create_parent(root, checked, c); err != .None {
		return -1, {}, {}, {primary = err}
	}
	if err := held_metadata_check_create_parent(parent, checked, c); err != .None {
		return -1, {}, {}, {primary = err}
	}
	if !read_create_progress(checked, c, 0) do return -1, {}, {}, {primary = .Invalid}

	for fd in ([2]posix.FD{root_fd, parent_fd}) {
		if failure := held_metadata_creation_no_acl(fd, checked, c); failure != {} {
			return -1, {}, {}, {primary = failure.primary, cleanup = failure.cleanup}
		}
	}
	if failure := held_metadata_parent_route(root_fd, scope, parent, checked, c); failure != {} {
		return -1, {}, {}, {primary = failure.primary, cleanup = failure.cleanup}
	}
	if failure := held_metadata_scan(parent_fd, "", 0, siblings, checked, c); failure != {} {
		return -1, {}, {}, {primary = failure.primary, cleanup = failure.cleanup}
	}
	rows := held_metadata_sibling_rows(siblings, checked)
	if failure := held_metadata_sort_siblings(rows, siblings.allocator, checked, c); failure != {} {
		return -1, {}, {}, {primary = failure.primary, cleanup = failure.cleanup}
	}
	if err := held_metadata_create_current(custody, scope, checked, c); err != .None {
		return -1, {}, {}, {primary = err}
	}

	root_now, parent_now: posix.stat_t
	if !read_create_progress(checked, c, 1) do return -1, {}, {}, {primary = .Invalid}
	if posix.fstat(root_fd, &root_now) != .OK do return -1, {}, {}, {primary = .IO}
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) {
		return -1, {}, {}, {primary = .Invalid}
	}
	if posix.fstat(parent_fd, &parent_now) != .OK do return -1, {}, {}, {primary = .IO}
	if !held_metadata_stable(root, root_now) || !held_metadata_stable(parent, parent_now) {
		return -1, {}, {}, {primary = .Identity}
	}
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) {
		return -1, {}, {}, {primary = .Invalid}
	}
	leaf := scope.slot[strings.last_index_byte(scope.slot, '/') + 1:]
	z: [image.MAX_INVENTORY_PATH + 1]u8
	copy(z[:], leaf)
	name := cstring(raw_data(z[:]))
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) {
		return -1, {}, {}, {primary = .Invalid}
	}

	// Exclusive creation and the initial observations are one non-vetoable
	// physical interval. Every exit other than known EEXIST retains risk.
	named_before, parent_after: posix.stat_t
	fd: posix.FD
	physical_units: u64 = 5 // Four stats and the fresh file euid comparison.
	if scope.kind == .Directory {
		if posix.mkdirat(parent_fd, name, transmute(posix.mode_t)u16(0o700)) != .OK {
			if posix.errno() == .EEXIST do return -1, {}, {}, {primary = .Identity}
			return -1, {}, {}, {primary = .IO, entry_may_exist = true}
		}
		// The first nofollow stat must immediately follow successful mkdirat.
		if first_named(parent_fd, name, &named_before, {.SYMLINK_NOFOLLOW}) != .OK {
			return -1, {}, {}, {primary = .IO, entry_may_exist = true}
		}
		if !held_metadata_fresh_stat(named_before, scope) {
			return -1, {}, {}, {primary = .Identity, entry_may_exist = true}
		}
		if posix.fstat(parent_fd, &parent_after) != .OK {
			return -1, {}, {}, {primary = .IO, entry_may_exist = true}
		}
		fd = posix.openat(parent_fd, name, HELD_METADATA_OPEN_DIR)
		physical_units = 8 // Five stats, the directory open and two euid comparisons.
	} else {
		fd = posix.openat(parent_fd, name, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK},
		                  transmute(posix.mode_t)u16(0o600))
		if fd < 0 && posix.errno() == .EEXIST do return -1, {}, {}, {primary = .Identity}
	}
	if fd < 0 do return -1, {}, {}, {primary = .IO, entry_may_exist = true}
	// Retain ownership and creation risk before entering any vetoable work.
	created := Held_Metadata_Create_Failure{entry_may_exist = true}
	if scope.kind == .File && posix.fstat(parent_fd, &parent_after) != .OK {
		created.primary = .IO
		return fd, {}, {}, created
	}
	held, stamp, failure := held_metadata_capture_created(root_fd, parent_fd, fd, name, leaf,
		scope, custody, root, parent, parent_after, named_before, rows, physical_units, checked, c)
	if failure != {} {
		created.primary, created.cleanup = failure.primary, failure.cleanup
		return fd, {}, {}, created
	}
	return fd, held, stamp, {}
}

// Only reachable after exclusive creation. The initial stats complete the
// physical interval before the first forward checkpoint can veto.
@(private = "file")
held_metadata_capture_created :: proc(
	root_fd, parent_fd, fd: posix.FD, name: cstring, leaf: string,
	scope: Held_Metadata_Scope, custody: Held_Metadata_Custody,
	root, parent, parent_after, named_before: posix.stat_t, siblings: []Held_Metadata_Sibling,
	physical_units: u64, $checked: bool, c: ^Read_Checks,
) -> (posix.stat_t, Held_Metadata_Stamp, Held_Metadata_Failure) {
	held, named, parent_now: posix.stat_t
	if posix.fstat(fd, &held) != .OK ||
	   posix.fstatat(parent_fd, name, &named, {.SYMLINK_NOFOLLOW}) != .OK ||
	   posix.fstat(parent_fd, &parent_now) != .OK {
		return {}, {}, {primary = .IO}
	}
	if !held_metadata_fresh_stat(held, scope) || !held_metadata_stable(held, named) ||
	   !held_metadata_stable(parent_after, parent_now) ||
	   (scope.kind == .Directory && !held_metadata_stable(held, named_before)) {
		return {}, {}, {primary = .Identity}
	}

	// Charge the mandatory attempts at the next forward cut. The same
	// borrowed latch and allowance continue into all nested observations.
	if !read_create_progress(checked, c, physical_units) do return {}, {}, {primary = .Invalid}
	directories, counted := held_metadata_sibling_directories(siblings, checked, c)
	if counted != .None do return {}, {}, {primary = counted}
	if !held_metadata_parent_links(u64(parent.st_nlink), u64(parent_after.st_nlink),
		u64(len(siblings)), directories, scope.kind) {
		return {}, {}, {primary = .Identity}
	}
	// Size, times and the validated count may change only at creation.
	normalized := parent_after
	normalized.st_size = parent.st_size
	normalized.st_mtim = parent.st_mtim
	normalized.st_ctim = parent.st_ctim
	normalized.st_nlink = parent.st_nlink
	if !held_metadata_stable(parent, normalized) do return {}, {}, {primary = .Identity}
	if !read_create_progress(checked, c, 0) do return {}, {}, {primary = .Invalid}
	if failure := held_metadata_scan(parent_fd, leaf, u64(held.st_ino), nil, checked, c); failure != {} {
		return {}, {}, failure
	}
	if scope.kind == .Directory {
		if failure := held_metadata_scan(fd, "", 0, nil, checked, c); failure != {} do return {}, {}, failure
	}
	stamp, observed := held_metadata_creation_stamp(fd, checked, c)
	if observed != {} do return {}, {}, observed
	if err := held_metadata_create_current(custody, scope, checked, c); err != .None {
		return {}, {}, {primary = err}
	}
	if failure := held_metadata_parent_route(root_fd, scope, parent_after, checked, c); failure != {} {
		return {}, {}, failure
	}

	siblings_after := Held_Metadata_Siblings{allocator = context.allocator}
	failure := held_metadata_scan(parent_fd, leaf, u64(held.st_ino), &siblings_after, checked, c)
	if failure == {} {
		rows := held_metadata_sibling_rows(&siblings_after, checked)
		failure = held_metadata_sort_siblings(rows, siblings_after.allocator, checked, c)
		if failure == {} do failure.primary = held_metadata_same_siblings(siblings, rows, scope.parent.device, checked, c)
	}
	if failure == {} {
		root_expected := parent_after if scope.root == scope.parent else root
		failure.primary = held_metadata_create_last(root_fd, parent_fd, fd, name, root_expected, parent_after, held, checked, c)
	}
	released := held_metadata_free_siblings(&siblings_after, checked)
	if failure.cleanup == .None do failure.cleanup = released
	if failure != {} do return {}, {}, failure
	return held, stamp, {}
}

@(private = "file")
held_metadata_create_last :: proc(
	root_fd, parent_fd, fd: posix.FD, name: cstring, root, parent, held: posix.stat_t, $checked: bool, c: ^Read_Checks,
) -> dd.Error {
	last, last_named, last_parent, last_root: posix.stat_t
	if !read_create_progress(checked, c, 1) do return .Invalid
	if posix.fstat(fd, &last) != .OK do return .IO
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) do return .Invalid
	if posix.fstatat(parent_fd, name, &last_named, {.SYMLINK_NOFOLLOW}) != .OK do return .IO
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) do return .Invalid
	if posix.fstat(parent_fd, &last_parent) != .OK do return .IO
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) do return .Invalid
	if posix.fstat(root_fd, &last_root) != .OK do return .IO
	if !held_metadata_stable(held, last) || !held_metadata_stable(last, last_named) ||
	   !held_metadata_stable(parent, last_parent) || !held_metadata_stable(root, last_root) {
		return .Identity
	}
	if !read_create_progress(checked, c, 0) do return .Invalid
	return .None
}


// Controlled fault procedures remain test-only. The normal bindings above
// are statically fixed to the Darwin calls.
when ODIN_TEST {
	@(private)
	held_metadata_test_capture_create :: proc(
		c: ^Read_Checks, root_fd, parent_fd: posix.FD, scope: Held_Metadata_Scope, custody: Held_Metadata_Custody,
		$close: type_of(posix.close), $first_named: type_of(posix.fstatat),
	) -> (posix.FD, Held_Metadata_Pin, Held_Metadata_Create_Failure) {
		return held_metadata_capture_create_impl(root_fd, parent_fd, scope, custody, true, c, close, first_named)
	}
}
