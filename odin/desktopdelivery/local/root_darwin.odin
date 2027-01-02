#+build darwin
package deliverylocal

import "core:strings"
import "core:sys/posix"
import dd ".."

@(private)
PATH_CAP :: 1024
@(private)
TYPE_MASK :: 0o170000
@(private)
DIR_MODE :: 0o040000
@(private)
FILE_MODE :: 0o100000

foreign import delivery_libc "system:c"
@(default_calling_convention = "c")
foreign delivery_libc {
	@(private, link_name = "acl_get_fd_np")
	delivery_acl_get :: proc(fd, kind: i32) -> rawptr ---
	@(private, link_name = "acl_get_entry")
	delivery_acl_entry :: proc(acl: rawptr, selector: i32, entry: ^rawptr) -> i32 ---
	@(private, link_name = "acl_free")
	delivery_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	delivery_flock :: proc(fd, operation: i32) -> i32 ---
	@(private, link_name = "arc4random_buf")
	delivery_random :: proc(buffer: rawptr, size: uint) ---
}

// The constructors duplicate a trusted launcher's descriptor with CLOEXEC.
// Move these owners by clearing the source. Use and close them by pointer.
Workspace :: struct {
	directory: Directory,
	authority: Workspace_Authority,
	inputs: Build_Inputs,
	metadata_store: ^Directory,
}

// The trusted launcher supplies these callbacks for one synchronous operation.
// consume runs under the stable workspace lock and must verify the caller/run,
// request and root, check freshness, and consume a one-use nonce. nil refuses.
Workspace_Authority :: struct {
	data: rawptr,
	consume: proc(data: rawptr, workspace: dd.Root_ID, request: dd.Request) -> dd.Error,
	cancelled: proc(data: rawptr) -> bool,
}

workspace_authorize :: proc(workspace: ^Workspace, authority: Workspace_Authority) -> dd.Error {
	if workspace == nil || !directory_current(&workspace.directory) || authority.consume == nil do return .Authority
	workspace.authority = authority
	return .None
}

workspace_clear_authority :: proc(workspace: ^Workspace) {
	if workspace != nil do workspace.authority = {}
}
Root :: struct {
	directory: Directory,
	installer: Install_Adapter,
}

@(private)
Directory :: struct {
	held: bool,
	fd: posix.FD,
	id: dd.Root_ID,
	path: [PATH_CAP]u8,
	length: int,
}

@(private)
mode_of :: proc(s: posix.stat_t) -> u16 {return transmute(u16)s.st_mode}

@(private)
file_mode :: proc(mode: u16) -> posix.mode_t {return transmute(posix.mode_t)mode}

@(private)
identity :: proc(s: posix.stat_t) -> dd.Root_ID {
	return {u64(u32(s.st_dev)), u64(s.st_ino)}
}

// Access time can change during the reads this comparison brackets.
@(private)
stable :: proc(a, b: posix.stat_t) -> bool {
	return identity(a) == identity(b) && a.st_mode == b.st_mode &&
		a.st_uid == b.st_uid && a.st_gid == b.st_gid && a.st_size == b.st_size &&
		a.st_nlink == b.st_nlink && a.st_mtim == b.st_mtim &&
		a.st_ctim == b.st_ctim && a.st_birthtimespec == b.st_birthtimespec && a.st_flags == b.st_flags && a.st_gen == b.st_gen
}

@(private)
no_acl :: proc(fd: posix.FD) -> bool {
	acl := delivery_acl_get(i32(fd), 0x100)
	if acl == nil do return posix.errno() == .ENOENT
	entry: rawptr
	status := delivery_acl_entry(acl, 0, &entry)
	why := posix.errno()
	released := delivery_acl_free(acl)
	return status == -1 && why == .EINVAL && entry == nil && released == 0
}

// Fixed product leaves use this same validator. Spaces are allowed in absolute
// launcher paths. Neither form accepts empty components, dot aliases or NUL.
valid_leaf :: proc(s: string) -> bool {
	return len(s) > 0 && len(s) <= 255 && s != "." && s != ".." &&
		strings.index_byte(s, '/') < 0 && strings.index_byte(s, 0) < 0
}

@(private)
leaf_c :: proc(s: string, buffer: ^[256]u8) -> cstring {
	if !valid_leaf(s) do return nil
	copy(buffer[:], s)
	buffer[len(s)] = 0
	return cstring(raw_data(buffer[:]))
}

@(private)
disjoint :: proc(a, b: string) -> bool {
	return a != b &&
		!(len(a) < len(b) && strings.has_prefix(b, a) && b[len(a)] == '/') &&
		!(len(b) < len(a) && strings.has_prefix(a, b) && a[len(b)] == '/')
}

@(private)
fd_path :: proc(fd: posix.FD, path: ^[PATH_CAP]u8) -> int {
	return fd_path_impl(fd, path, nil, false)
}

@(private)
fd_path_impl :: proc(fd: posix.FD, path: ^[PATH_CAP]u8, io: ^Read_IO_Check, $checked: bool,
                     expected: ^Directory = nil) -> int {
	if !read_io_ready(io, checked) do return 0
	when checked {
		if path == nil {
			read_io_primary(io, checked, .Invalid)
			return 0
		}
	}
	if !read_io_tick(io, checked, 1) do return 0
	// Darwin F_GETPATH writes at most MAXPATHLEN bytes including the NUL.
	if posix.fcntl(fd, posix.FCNTL_Cmd(50), raw_data(path[:])) < 0 {
		read_io_primary(io, checked, .Identity)
		return 0
	}
	length := strings.index_byte(string(path[:]), 0)
	if length < 2 || path[0] != '/' {
		read_io_primary(io, checked, .Identity)
		return 0
	}
	when checked {
		if expected != nil && (length != expected.length ||
		   string(path[:length]) != string(expected.path[:length])) {
			read_io_primary(io, checked, .Identity)
			return 0
		}
	}
	if !read_io_tick(io, checked, 0) do return 0
	return length
}

@(private)
pin_named_path :: proc(path: string, id: dd.Root_ID) -> bool {
	return pin_named_path_impl(path, id, nil, false)
}

@(private)
pin_named_component :: proc(parent: posix.FD, name: cstring, next: posix.FD,
                             io: ^Read_IO_Check, $checked: bool) -> bool {
	a, b: posix.stat_t
	if !read_io_tick(io, checked, 1) do return false
	if posix.fstat(next, &a) != .OK {
		read_io_primary(io, checked, .Identity)
		return false
	}
	if !read_io_tick(io, checked, 0) || !read_io_tick(io, checked, 1) do return false
	if posix.fstatat(parent, name, &b, {.SYMLINK_NOFOLLOW}) != .OK || identity(a) != identity(b) {
		read_io_primary(io, checked, .Identity)
		return false
	}
	return read_io_tick(io, checked, 0)
}

@(private)
pin_named_path_impl :: proc(path: string, id: dd.Root_ID, io: ^Read_IO_Check, $checked: bool) -> bool {
	if !read_io_ready(io, checked) do return false
	when checked {
		if len(path) < 2 || len(path) >= PATH_CAP || path[0] != '/' || path[len(path)-1] == '/' {
			read_io_primary(io, checked, .Identity)
			return false
		}
	}
	// Rewalk the kernel's canonical spelling with NOFOLLOW and check each
	// named/open pair. Ancestors can be mount points (e.g. the build volume).
	if !read_io_tick(io, checked, 1) do return false
	current := posix.open("/", {.DIRECTORY, .CLOEXEC})
	if current < 0 {
		read_io_primary(io, checked, .Identity)
		return false
	}
	rest := path[1:]
	next := posix.FD(-1)
	ok := read_io_tick(io, checked, 0)
	for ok && len(rest) != 0 {
		if !read_io_tick(io, checked, 1) {
			ok = false
			break
		}
		part, _ := strings.split_iterator(&rest, "/")
		buffer: [256]u8
		name := leaf_c(part, &buffer)
		if name == nil {
			read_io_primary(io, checked, .Identity)
			ok = false
			break
		}
		if !read_io_tick(io, checked, 0) || !read_io_tick(io, checked, 1) {
			ok = false
			break
		}
		next = posix.openat(current, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if next < 0 {
			read_io_primary(io, checked, .Identity)
			ok = false
			break
		}
		matched := read_io_tick(io, checked, 0) && pin_named_component(current, name, next, io, checked)
		when checked {
			if !matched {
				ok = false
				break
			}
		}
		closed := posix.close(current)
		current, next = next, -1
		if !matched || closed != .OK {
			read_io_cleanup(io, checked, .IO if closed != .OK else .None)
			ok = false
			break
		}
	}
	s: posix.stat_t
	if ok && read_io_tick(io, checked, 1) {
		ok = posix.fstat(current, &s) == .OK && identity(s) == id
		if ok {
			ok = read_io_tick(io, checked, 0)
		} else {
			read_io_primary(io, checked, .Identity)
		}
	} else {
		ok = false
	}
	when checked {
		if next >= 0 && posix.close(next) != .OK do read_io_cleanup(io, checked, .IO)
	}
	closed := posix.close(current)
	if closed != .OK do read_io_cleanup(io, checked, .IO)
	return closed == .OK && ok
}

@(private)
directory_current :: proc(d: ^Directory) -> bool {
	return directory_current_impl(d, nil, false)
}

@(private)
directory_current_impl :: proc(d: ^Directory, io: ^Read_IO_Check, $checked: bool) -> bool {
	if !read_io_ready(io, checked) do return false
	if d == nil || !d.held {
		read_io_primary(io, checked, .Identity)
		return false
	}
	if !read_io_tick(io, checked, 1) do return false
	s: posix.stat_t
	if posix.fstat(d.fd, &s) != .OK || identity(s) != d.id || mode_of(s) != DIR_MODE | 0o700 {
		read_io_primary(io, checked, .Identity)
		return false
	}
	if !read_io_tick(io, checked, 0) || !read_io_tick(io, checked, 1) do return false
	if s.st_uid != posix.geteuid() {
		read_io_primary(io, checked, .Identity)
		return false
	}
	if !read_io_tick(io, checked, 0) do return false
	when checked {
		if !read_io_no_acl(d.fd, io) do return false
	} else {
		if !no_acl(d.fd) do return false
	}
	path: [PATH_CAP]u8
	n := fd_path_impl(d.fd, &path, io, checked, d)
	when checked {
		if n == 0 do return false
	} else {
		if n != d.length || string(path[:n]) != string(d.path[:d.length]) do return false
	}
	return pin_named_path_impl(string(path[:n]), d.id, io, checked)
}

@(private)
directory_open :: proc(fd: posix.FD, expected: dd.Root_ID) -> (Directory, dd.Error) {
	if fd < 0 || expected.device == 0 || expected.inode == 0 do return {}, .Identity
	owned := posix.FD(posix.fcntl(fd, .DUPFD_CLOEXEC, i32(6)))
	if owned < 0 do return {}, .IO
	d := Directory{held = true, fd = owned, id = expected}
	d.length = fd_path(owned, &d.path)
	if d.length == 0 || !directory_current(&d) {
		if posix.close(owned) != .OK do return {}, .IO
		return {}, .Identity
	}
	return d, .None
}

@(private)
directory_close :: proc(d: ^Directory) -> dd.Error {
	if !d.held do return .None
	fd := d.fd
	d^ = {}
	return .None if posix.close(fd) == .OK else .IO
}

// The expected identity must come from the trusted launcher, independently of
// the descriptor supplied here. This pins the directory, not write authority.
workspace_open :: proc(fd: posix.FD, expected: dd.Root_ID) -> (Workspace, dd.Error) {
	d, err := directory_open(fd, expected)
	if err != .None do return {}, err
	return Workspace{directory = d}, .None
}

workspace_close :: proc(workspace: ^Workspace) -> dd.Error {
	if workspace == nil do return .None
	workspace.metadata_store = nil
	return directory_close(&workspace.directory)
}

// Workspace and installation root must be disjoint while both are live.
root_open :: proc(fd: posix.FD, expected: dd.Root_ID, workspace: ^Workspace) -> (Root, dd.Error) {
	if workspace == nil || !directory_current(&workspace.directory) do return {}, .Identity
	d, err := directory_open(fd, expected)
	if err != .None do return {}, err
	w := &workspace.directory
	if d.id == w.id || !disjoint(string(d.path[:d.length]), string(w.path[:w.length])) {
		if directory_close(&d) != .None do return {}, .IO
		return {}, .Identity
	}
	return Root{directory = d}, .None
}

root_close :: proc(root: ^Root) -> dd.Error {
	if root == nil do return .None
	err := directory_close(&root.directory)
	root^ = {}
	return err
}

// Descriptor and identity borrow the owner and are refreshed on every call.
// Adapters must never close the borrowed descriptor.
workspace_descriptor :: proc(workspace: ^Workspace) -> (posix.FD, dd.Root_ID, dd.Error) {
	return workspace_descriptor_impl(workspace, nil, false)
}

@(private)
workspace_descriptor_impl :: proc(workspace: ^Workspace, io: ^Read_IO_Check, $checked: bool) -> (posix.FD, dd.Root_ID, dd.Error) {
	if !read_io_ready(io, checked) do return -1, {}, read_io_primary(io, checked)
	if workspace == nil do return -1, {}, read_io_primary(io, checked, .Identity)
	return directory_descriptor_impl(&workspace.directory, io, checked)
}

root_descriptor :: proc(root: ^Root) -> (posix.FD, dd.Root_ID, dd.Error) {
	return root_descriptor_impl(root, nil, false)
}

@(private)
root_descriptor_impl :: proc(root: ^Root, io: ^Read_IO_Check, $checked: bool) -> (posix.FD, dd.Root_ID, dd.Error) {
	if !read_io_ready(io, checked) do return -1, {}, read_io_primary(io, checked)
	if root == nil do return -1, {}, read_io_primary(io, checked, .Identity)
	return directory_descriptor_impl(&root.directory, io, checked)
}

@(private)
directory_descriptor_impl :: proc(d: ^Directory, io: ^Read_IO_Check, $checked: bool) -> (posix.FD, dd.Root_ID, dd.Error) {
	if !directory_current_impl(d, io, checked) {
		when checked do return -1, {}, read_io_primary(io, checked)
		return -1, {}, .Identity
	}
	return d.fd, d.id, .None
}

// All managed slots are single leaves of the pinned installation root.
slot_leaf :: proc(slot: dd.Slot) -> cstring {
	switch slot {
	case .None: return nil
	case .Current: return "Noko.app"
	case .Previous: return ".delivery-previous"
	case .Candidate: return ".delivery-candidate"
	case .Retired_Current: return ".delivery-retired-current"
	case .Retired_Previous: return ".delivery-retired-previous"
	}
	return nil
}
