#+build darwin
package main

import "core:os"
import "core:strings"
import px "core:sys/posix"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import jobs "../../desktopjobs"
import wh "../../workerhost"

Generation_Path :: [1024]u8
GENERATION_LEAVES :: [5]cstring{"Noko.app", "Contents", "MacOS", "noko-app", "noko"}
GENERATION_MODES :: [5]u16{0o40755, 0o40755, 0o40755, 0o100755, 0o100755}
GENERATION_APP_SUFFIX :: "/install/Noko.app/Contents/MacOS/noko-app"

foreign import generation_libc "system:System"
@(default_calling_convention = "c")
foreign generation_libc {
	@(link_name = "_NSGetExecutablePath")
	generation_exec_path :: proc(path: [^]u8, size: ^u32) -> i32 ---
	@(link_name = "realpath")
	generation_realpath :: proc(path: cstring, output: [^]u8) -> cstring ---
	@(link_name = "_NSGetEnviron")
	generation_environ :: proc() -> ^[^]cstring ---
	@(link_name = "proc_pidpath")
	generation_pidpath :: proc(pid: i32, buffer: rawptr, size: u32) -> i32 ---
	@(link_name = "proc_pidinfo")
	generation_pidinfo :: proc(pid, flavor: i32, arg: u64, buffer: rawptr, size: i32) -> i32 ---
	@(link_name = "clock_gettime_nsec_np")
	generation_clock :: proc(clock: i32) -> u64 ---
	@(link_name = "arc4random_buf")
	generation_random :: proc(buffer: rawptr, size: uint) ---
	@(link_name = "flock")
	generation_flock :: proc(fd, flags: i32) -> i32 ---
	@(link_name = "getpeereid")
	generation_peer_eid :: proc(fd: i32, uid: ^px.uid_t, gid: ^px.gid_t) -> i32 ---
	@(link_name = "getpeername")
	generation_peer_name :: proc(fd: i32, address: rawptr, size: ^px.socklen_t) -> i32 ---
	@(link_name = "recv")
	generation_recv :: proc(fd: i32, buffer: rawptr, size: uint, flags: i32) -> int ---
	@(link_name = "acl_get_fd_np")
	generation_acl_get :: proc(fd, kind: i32) -> rawptr ---
	@(link_name = "acl_get_entry")
	generation_acl_entry :: proc(acl: rawptr, selector: i32, entry: ^rawptr) -> i32 ---
	@(link_name = "acl_free")
	generation_acl_free :: proc(acl: rawptr) -> i32 ---
}

// Darwin proc_bsdinfo (PROC_PIDTBSDINFO). All integer fields from the
// beginning through svgid are u32. Only the selected offsets are exposed.
Generation_Bsdinfo :: struct {
	before_pid: [3]u32,
	pid, ppid, uid: u32,
	before_pgid: [19]u32,
	pgid: u32,
	before_birth: [4]u32,
	seconds, micros: u64,
}
#assert(size_of(Generation_Bsdinfo) == 136)
#assert(offset_of(Generation_Bsdinfo, pgid) == 100)
#assert(offset_of(Generation_Bsdinfo, seconds) == 120)

generation_process :: proc(pid: i32, parent: i32 = 0, product := false) -> jobs.Generation_Process {
	if pid <= 1 do return {}
	info: Generation_Bsdinfo
	if generation_pidinfo(pid, 3, 0, &info, size_of(info)) != size_of(info) ||
	   info.pid != u32(pid) || info.uid != u32(px.geteuid()) ||
	   (product && (parent <= 1 || info.ppid != u32(parent) || info.pgid != u32(pid))) ||
	   info.seconds == 0 || info.micros >= 1_000_000 ||
	   info.seconds > (max(u64) - info.micros) / 1_000_000 do return {}
	return {pid, info.seconds * 1_000_000 + info.micros}
}

generation_peer :: proc(fd := GENERATION_CHANNEL) -> jobs.Generation_Process {
	pid: px.pid_t
	size := px.socklen_t(size_of(pid))
	uid: px.uid_t
	gid: px.gid_t
	if px.getsockopt(fd, 0, px.Sock_Option(2), &pid, &size) != .OK ||
	   size != size_of(pid) || pid <= 1 || pid != px.getppid() ||
	   generation_peer_eid(i32(fd), &uid, &gid) != 0 || uid != px.geteuid() do return {}
	return generation_process(i32(pid))
}

generation_socket_prepare :: proc(fd := GENERATION_CHANNEL) -> bool {
	// Darwin sockaddr starts with sa_len and sa_family. AF_UNIX is 1.
	address: [128]u8
	length := px.socklen_t(len(address))
	kind: i32
	size := px.socklen_t(size_of(kind))
	if generation_peer_name(i32(fd), &address, &length) != 0 || length > len(address) ||
	   length < 2 || address[1] != 1 ||
	   px.getsockopt(fd, px.SOL_SOCKET, px.Sock_Option(0x1008), &kind, &size) != .OK ||
	   size != size_of(kind) || kind != 1 do return false // SO_TYPE, SOCK_STREAM
	on := i32(1)
	flags := px.fcntl(fd, .GETFL)
	return flags >= 0 && px.fcntl(fd, .SETFL, flags | transmute(i32)px.O_Flags{.NONBLOCK}) >= 0 &&
		px.setsockopt(fd, px.SOL_SOCKET, px.Sock_Option(0x1022), &on, size_of(on)) == .OK
}

generation_path_text :: proc(path: ^Generation_Path) -> string {
	n := strings.index_byte(string(path[:]), 0)
	return string(path[:n]) if n > 1 && path[0] == '/' else ""
}

generation_process_path :: proc(pid: i32) -> (Generation_Path, bool) {
	// libproc requires PROC_PIDPATHINFO_MAXSIZE capacity. The protocol
	// independently limits the resolved path to Darwin MAXPATHLEN.
	bytes: [4096]u8
	n := generation_pidpath(pid, &bytes, len(bytes))
	path: Generation_Path
	if n <= 1 || n >= len(path) || bytes[n] != 0 ||
	   strings.index_byte(string(bytes[:n]), 0) >= 0 || bytes[0] != '/' do return {}, false
	copy(path[:], bytes[:n])
	return path, true
}

generation_executable :: proc() -> (Generation_Path, Generation_Path, bool) {
	raw: Generation_Path
	n := u32(len(raw))
	if generation_exec_path(raw_data(raw[:]), &n) != 0 || generation_path_text(&raw) == "" do return {}, {}, false
	actual, ok := generation_process_path(i32(px.getpid()))
	return raw, actual, ok
}

// A dot component in an ordinary relative invocation does not name a
// different object. Every other spelling difference is refused.
generation_loose_spelling :: proc(raw, actual: ^Generation_Path) -> bool {
	canonical: Generation_Path
	if generation_realpath(cstring(raw_data(actual[:])), raw_data(canonical[:])) == nil ||
	   generation_path_text(&canonical) != generation_path_text(actual) do return false
	original := generation_path_text(raw)
	if original == "" do return false
	rest := original[1:]
	path := generation_path_text(actual)
	for part in strings.split_iterator(&rest, "/") {
		if part == "." do continue
		if part == "" || part == ".." || len(path) <= len(part) || path[0] != '/' ||
		   path[1:1+len(part)] != part do return false
		path = path[1+len(part):]
	}
	return path == ""
}

generation_managed_path :: proc(path: string) -> bool {
	if path == "" do return true
	rest := path[1:]
	run := false
	for leaf in strings.split_iterator(&rest, "/") {
		if strings.equal_fold(leaf, "Contents") || strings.equal_fold(leaf, "MacOS") ||
		   (len(leaf) >= 4 && strings.equal_fold(leaf[len(leaf)-4:], ".app")) ||
		   strings.has_prefix(leaf, ".delivery-") ||
		   (run && (strings.equal_fold(leaf, "install") || strings.equal_fold(leaf, "workspace"))) do return true
		run = strings.has_prefix(leaf, "run.")
	}
	return false
}

generation_inherited_shape :: proc(present: bit_set[3..=6]) -> bool {
	// A missing channel cannot make an apparent launcher directory set loose.
	// Ignore unrelated ordinary descriptors that have none of these names.
	for row in [?]struct{i: int, leaf: string}{{3, "workspace"}, {4, "install"}} {
		if row.i not_in present do continue
		path := generation_fd_path(px.FD(row.i))
		text := generation_path_text(&path)
		if generation_managed_path(text) && text != "" &&
		   strings.has_suffix(text, row.leaf) do return true
	}
	if 6 in present {
		path := generation_fd_path(GENERATION_RUN)
		text := generation_path_text(&path)
		if text != "" && strings.has_prefix(text[strings.last_index_byte(text, '/')+1:], "run.") do return true
	}
	return false
}

generation_fd_path :: proc(fd: px.FD) -> Generation_Path {
	path: Generation_Path
	if px.fcntl(fd, px.FCNTL_Cmd(50), raw_data(path[:])) != 0 do return {}
	return path
}

generation_stat_id :: proc(s: px.stat_t) -> wh.Desktop_File {
	return {u64(u32(s.st_dev)), u64(s.st_ino)}
}

generation_delivery_id :: proc(id: wh.Desktop_File) -> dd.Root_ID {return {id.device, id.inode}}
generation_host_id :: proc(id: dd.Root_ID) -> wh.Desktop_File {return {id.device, id.inode}}

generation_no_acl :: proc(fd: px.FD) -> bool {
	acl := generation_acl_get(i32(fd), 0x100)
	if acl == nil do return px.errno() == .ENOENT
	entry: rawptr
	rc := generation_acl_entry(acl, 0, &entry)
	reason := px.errno()
	return generation_acl_free(acl) == 0 && rc == -1 && reason == .EINVAL && entry == nil
}

generation_private :: proc(file: jobs.Generation_File, mode: u16, device: u64) -> bool {
	m := file.metadata
	return file.id.device == device && file.id.inode != 0 && m.uid == u32(px.geteuid()) &&
		m.mode == mode && m.flags == 0 && m.size >= 0 && (mode & 0o170000 == 0o040000 || m.links == 1)
}

// Use zero-extended Darwin devices, including for the metadata observations
// shared with the guard. Access time is excluded by generation_file.
generation_stat_file :: proc(st: px.stat_t) -> jobs.Generation_File {
	f := jobs.generation_file(st)
	f.id = generation_stat_id(st)
	return f
}

generation_sample :: proc(parent, fd: px.FD, leaf: cstring, mode: u16, device: u64,
	stable: bool) -> (jobs.Generation_File, jobs.Generation_File, bool) {
	held, named, after: px.stat_t
	if px.fstat(fd, &held) != .OK ||
	   px.fstatat(parent, leaf, &named, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !generation_no_acl(fd) ||
	   px.fstatat(parent, leaf, &after, {.SYMLINK_NOFOLLOW}) != .OK do return {}, {}, false
	a, b, c := generation_stat_file(held), generation_stat_file(named), generation_stat_file(after)
	if !generation_private(a, mode, device) || !generation_private(b, mode, device) ||
	   !generation_private(c, mode, device) || a.id != b.id || a.id != c.id do return {}, {}, false
	if stable {
		if a != b || a != c || px.fstat(fd, &after) != .OK ||
		   a != generation_stat_file(after) do return {}, {}, false
	}
	return a, b, true
}

generation_open_node :: proc(parent: px.FD, leaf: cstring, mode: u16, device: u64,
	stable := true) -> (px.FD, jobs.Generation_File, dd.Error) {
	before: px.stat_t
	if px.fstatat(parent, leaf, &before, {.SYMLINK_NOFOLLOW}) != .OK do return -1, {}, .IO
	expected := generation_stat_file(before)
	if !generation_private(expected, mode, device) do return -1, {}, .Identity
	flags: px.O_Flags = {.NOFOLLOW, .NONBLOCK, .CLOEXEC}
	if mode & 0o170000 == 0o040000 do flags += {.DIRECTORY}
	fd := px.openat(parent, leaf, flags)
	if fd < 0 do return -1, {}, .IO
	held, _, ok := generation_sample(parent, fd, leaf, mode, device, stable)
	if ok && held.id == expected.id && (!stable || held == expected) do return fd, held, .None
	return -1, {}, .Identity if px.close(fd) == .OK else .IO
}

generation_lease :: proc(run: px.FD) -> bool {
	probe := px.openat(run, ".", {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if probe < 0 do return false
	rc := generation_flock(i32(probe), 2 | 4) // LOCK_EX | LOCK_NB
	reason := px.errno()
	return px.close(probe) == .OK && rc != 0 && (reason == .EAGAIN || reason == .EWOULDBLOCK)
}

generation_child_path :: proc(run: ^Generation_Path, suffix: string) -> (Generation_Path, bool) {
	base := generation_path_text(run)
	path: Generation_Path
	if base == "" || len(base) + len(suffix) >= len(path) do return {}, false
	copy(path[:], base)
	copy(path[len(base):], suffix)
	return path, true
}

generation_environment :: proc(h: ^Generation_Host, actual: ^Generation_Path) -> bool {
	want, fits := generation_child_path(&h.run_path, GENERATION_APP_SUFFIX)
	if !fits || actual^ != want || len(os.args) != 1 || os.args[0] != generation_path_text(&want) do return false
	env := generation_environ()
	if env == nil || env^ == nil do return false
	for i in 0..<10 {if env^[i] == nil do return false}
	if env^[10] != nil || px.getenv("PATH") == nil || string(px.getenv("PATH")) != "" ||
	   string(px.getenv("LC_ALL")) != "C" do return false
	dirs := [?]struct{key: cstring, suffix: string}{
		{"HOME", "/home"}, {"TMPDIR", "/scratch"}, {"TMP", "/scratch"}, {"TEMP", "/scratch"},
		{"XDG_CONFIG_HOME", "/config"}, {"XDG_DATA_HOME", "/data"},
		{"XDG_STATE_HOME", "/state"}, {"XDG_CACHE_HOME", "/cache"},
	}
	for dir in dirs {
		path, ok := generation_child_path(&h.run_path, dir.suffix)
		if !ok || string(px.getenv(dir.key)) != generation_path_text(&path) do return false
		fd, entry, err := generation_open_node(GENERATION_RUN, cstring(raw_data(path[len(generation_path_text(&h.run_path))+1:])),
			0o40700, h.wire.roots.run.device, false)
		if err != .None do return false
		match := generation_fd_path(fd) == path
		if dir.key == "TMPDIR" {
			s: px.stat_t
			match = match && px.lstat(".", &s) == .OK && generation_stat_id(s) == entry.id
		}
		if px.close(fd) != .OK || !match do return false
	}
	null: px.stat_t
	if px.stat("/dev/null", &null) != .OK do return false
	for i in 0..<3 {
		st: px.stat_t
		if px.fstat(px.FD(i), &st) != .OK || generation_stat_id(st) != generation_stat_id(null) ||
		   st.st_mode != null.st_mode || st.st_rdev != null.st_rdev do return false
	}
	return true
}

generation_bind_names :: proc(h: ^Generation_Host, actual: ^Generation_Path) -> bool {
	h.run_path = generation_fd_path(GENERATION_RUN)
	path := generation_path_text(&h.run_path)
	leaf := path[strings.last_index_byte(path, '/')+1:]
	if len(leaf) <= len("run.") || !strings.has_prefix(leaf, "run.") do return false
	if !generation_environment(h, actual) do return false
	home, _, err := generation_open_node(GENERATION_RUN, "home", 0o40700, h.wire.roots.run.device, false)
	if err != .None do return false
	h.home = home
	if _, ok := generation_roots(h); !ok do return false
	parent := GENERATION_INSTALL
	for leaf, i in GENERATION_LEAVES {
		fd, held, opened := generation_open_node(parent, leaf, GENERATION_MODES[i], h.wire.roots.run.device)
		if opened != .None do return false
		h.nodes[i] = fd
		if i < 3 {
			h.directories[i] = held
			parent = fd
		}
	}
	return true
}

generation_roots :: proc(h: ^Generation_Host) -> (jobs.Generation_Names, bool) {
	n: jobs.Generation_Names
	roots := h.wire.roots
	for i in 3..=6 {
		flags := px.fcntl(px.FD(i), .GETFD)
		if flags < 0 || flags & 1 == 0 do return {}, false
	}
	if generation_fd_path(GENERATION_RUN) != h.run_path do return {}, false
	st: px.stat_t
	if px.fstat(GENERATION_RUN, &st) != .OK ||
	   !generation_private(generation_stat_file(st), 0o40700, roots.run.device) do return {}, false
	n.opened.run = generation_stat_id(st)
	// Public delivery constructor independently rewalks the kernel path
	// without following ancestors or crossing into an aliased directory.
	run, err := local.workspace_open(GENERATION_RUN, generation_delivery_id(roots.run))
	if err != .None do return {}, false
	_, run_id, checked := local.workspace_descriptor(&run)
	if local.workspace_close(&run) != .None || checked != .None do return {}, false
	n.named.run = generation_host_id(run_id)

	opened: [3]wh.Desktop_File
	named: [3]wh.Desktop_File
	for leaf, i in [?]cstring{"workspace", "install", "home"} {
		fds := [3]px.FD{GENERATION_WORKSPACE, GENERATION_INSTALL, h.home}
		a, b, ok := generation_sample(GENERATION_RUN, fds[i], leaf, 0o40700, roots.run.device, false)
		if !ok do return {}, false
		paths := [3]string{"/workspace", "/install", "/home"}
		path, fits := generation_child_path(&h.run_path, paths[i])
		if !fits || generation_fd_path(fds[i]) != path ||
		   (i == 2 && generation_path_text(&path) != string(px.getenv("HOME"))) do return {}, false
		opened[i], named[i] = a.id, b.id
	}
	n.opened.workspace, n.opened.install, n.opened.home = opened[0], opened[1], opened[2]
	n.named.workspace, n.named.install, n.named.home = named[0], named[1], named[2]
	n.lease_contended = generation_lease(GENERATION_RUN)
	return n, n.opened == roots && n.named == roots && n.lease_contended
}

// Startup uses the frame deadline. Once the guard has established Ready,
// only the job's own deadlines and a possible terminal deadline apply.
generation_transport_live :: proc(h: ^Generation_Host, allow_stop: bool) -> bool {
	now := generation_now(h)
	if now == 0 || h.bad do return false
	startup := !h.acknowledged || jobs.generation_view(&h.guard).startup != .Ready
	if startup && now >= h.startup_deadline && (!allow_stop || h.stop_deadline == 0) do return false
	if h.stop_deadline != 0 && now >= h.stop_deadline do return false
	if generation_peer() != h.wire.owner.parent ||
	   generation_process(h.spawned.pid, h.wire.owner.parent.pid, true) != h.spawned do return false
	if !h.acknowledged do return generation_channel_idle()
	if !generation_receive_control(h) {generation_fence(h); return false}
	return h.control == .Live || (allow_stop && h.control == .Stop)
}

generation_names_locked :: proc(h: ^Generation_Host, allow_stop: bool) -> (jobs.Generation_Names, bool) {
	if !generation_transport_live(h, allow_stop) do return {}, false
	n, rooted := generation_roots(h)
	if !rooted do return {}, false
	parent := GENERATION_INSTALL
	for leaf, i in GENERATION_LEAVES {
		held, named, ok := generation_sample(parent, h.nodes[i], leaf, GENERATION_MODES[i], h.wire.roots.run.device, true)
		if !ok do return {}, false
		switch i {
		case 0: n.tree = held.id
		case 1: n.contents = held.id
		case 2: n.macos = held.id
		case 3: n.app_held, n.app_named = held, named
		case 4: n.cli_held, n.cli_named = held, named
		case:
		}
		if i < 3 {
			if held.id != h.wire.tree[i] || held != h.directories[i] do return {}, false
			parent = h.nodes[i]
		} else if held != h.wire.files[i-3] do return {}, false
	}
	app, aok := generation_child_path(&h.run_path, GENERATION_APP_SUFFIX)
	cli, cok := generation_child_path(&h.run_path, "/install/Noko.app/Contents/MacOS/noko")
	actual, resolved := generation_process_path(h.spawned.pid)
	if !aok || !cok || !resolved || actual != app ||
	   generation_fd_path(h.nodes[3]) != app || generation_fd_path(h.nodes[4]) != cli do return {}, false
	n.owner = h.wire.owner
	n.channel_live = generation_transport_live(h, allow_stop)
	return n, n.channel_live
}
