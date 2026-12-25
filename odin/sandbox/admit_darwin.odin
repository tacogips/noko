package sandbox

// Admission: every grant is opened without following a link, reserved places
// are resolved, and everything the start needs is built before anything runs.

import libc "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"

BACKEND :: "/usr/bin/sandbox-exec"

@(private)
F_GETPATH :: 50
@(private)
O_NOFOLLOW_ANY :: i32(0x20000000) // no link in any component
@(private)
BUFFER :: 64 * 1024
@(private)
TYPE_BITS :: u32(0o170000)
@(private)
TYPE_DIR :: u32(0o040000)
@(private)
TYPE_REG :: u32(0o100000)

// One path that the profile names. All strings live in the arena of the Plan.
@(private)
Grant :: struct {
	cpath: cstring, // the name on disk, clean
	path:  string, // the same bytes
	given: string, // as the caller wrote it
	dev:   posix.dev_t,
	ino:   posix.ino_t,
	mode:  u32, // full st_mode
	uid:   posix.uid_t,
}

// A place that no grant may reach: its plain spelling and the resolved one.
@(private)
Reserved :: struct {
	plain, resolved: string,
	found:           bool,
	dev:             posix.dev_t,
	ino:             posix.ino_t,
}

@(private)
RESERVED_PLACES :: 7

// Zero is a plan that holds nothing. The arena is addressed by pointer, so a
// Plan must not be copied or moved between prepare and destroy.
Plan :: struct {
	arena:      mem.Dynamic_Arena,
	prepared:   bool, // the arena is initialized
	ready:      bool, // admitted and not yet run
	lost:       bool, // the group could not be confirmed gone
	work_fd:    posix.FD, // the working directory; valid only with has_work
	has_work:   bool,
	folder:     Folder,
	// lifetime: every slice and string below lives in arena.
	pinned:     []Grant, // working dir, reads, writes, credentials, program, backend
	argv, envp: []cstring, // nil-terminated
	out_buf:    []u8,
	err_buf:    []u8,
	profile:    string,
	timeout_ms: u64,
}

// The private folder of the plan, borrowed until destroy. "" without one.
state_path :: proc(plan: ^Plan) -> string {
	return plan.folder.path
}

// The one release of a plan. Safe on a zero and on a released plan.
@(private)
release :: proc(plan: ^Plan) -> (removed: bool) {
	if !plan.prepared {return true}
	when MUTANT == "folder_kept" {
		removed = true
	} else {
		removed = !plan.lost && folder_remove(&plan.folder)
	}
	folder_close(&plan.folder)
	if plan.has_work {posix.close(plan.work_fd)}
	mem.dynamic_arena_destroy(&plan.arena)
	plan^ = {}
	return removed
}

// Removes the private folder and frees the plan. After Not_Stopped the folder
// is kept and removed is false.
destroy :: proc(plan: ^Plan) -> (removed: bool) {
	return release(plan)
}

// Builds a plan for one run. After a refusal the plan is already released. The
// returned path borrows request. plan must not hold an earlier preparation.
prepare :: proc(plan: ^Plan, request: ^Request, host: Host, allocator := context.allocator) -> Refusal {
	plan^ = {}
	mem.dynamic_arena_init(&plan.arena, allocator, allocator)
	plan.prepared = true
	refusal := admit(plan, request, host)
	if refusal.reason != .None {
		release(plan)
		return refusal
	}
	plan.ready = true
	return {}
}

// s with its NUL in buf.
@(private)
c_text :: proc "contextless" (s: string, buf: []u8) -> (c: cstring, ok: bool) {
	if len(s) >= len(buf) {return nil, false}
	for i in 0 ..< len(s) {
		if s[i] == 0 {return nil, false}
	}
	n := copy(buf, s)
	buf[n] = 0
	return cstring(raw_data(buf)), true
}

// path if it may be printed, else "".
@(private)
shown :: proc(path: string) -> string {
	buf: [PATH_BUF]u8
	_, ok := clean_path(path, buf[:])
	return path if ok else ""
}

// Bad_Path and Out_Of_Memory are not about one printable path.
@(private)
refused :: proc "contextless" (why: Reason, path: string) -> Refusal {
	if why == .Bad_Path || why == .Out_Of_Memory {return {reason = why}}
	return {why, path}
}

@(private)
full_mode :: proc "contextless" (st: ^posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

@(private)
grant_from :: proc(path, given: string, st: ^posix.stat_t, a: mem.Allocator) -> (g: Grant, reason: Reason) {
	cpath, err := strings.clone_to_cstring(path, a)
	if err != nil {return {}, .Out_Of_Memory}
	text, text_err := strings.clone(given, a)
	if text_err != nil {return {}, .Out_Of_Memory}
	return {
		cpath = cpath,
		path = string(cpath),
		given = text,
		dev = st.st_dev,
		ino = st.st_ino,
		mode = full_mode(st),
		uid = st.st_uid,
	}, .None
}

// Opens one existing directory or regular file without any link in its path.
// With keep the caller owns fd, which is valid only with reason None;
// otherwise fd is -1.
@(private)
open_grant :: proc(path: string, a: mem.Allocator, keep := false) -> (g: Grant, fd: posix.FD, reason: Reason) {
	clean_buf: [PATH_BUF]u8
	clean, ok := clean_path(path, clean_buf[:])
	if !ok {return {}, -1, .Bad_Path}
	name_buf: [PATH_BUF + 1]u8
	name, named := c_text(clean, name_buf[:])
	if !named {return {}, -1, .Bad_Path}

	// The type is read first, so that no device or FIFO is opened.
	before: posix.stat_t
	if posix.lstat(name, &before) != .OK {return {}, -1, .Unavailable}
	if !posix.S_ISDIR(before.st_mode) && !posix.S_ISREG(before.st_mode) {return {}, -1, .Wrong_Type}

	base := posix.O_Flags{.NONBLOCK, .CLOEXEC}
	flags := transmute(posix.O_Flags)(transmute(i32)base | O_NOFOLLOW_ANY)
	opened := posix.open(name, flags)
	if opened < 0 {return {}, -1, .Unavailable}
	kept := false
	defer if !kept {posix.close(opened)}

	after: posix.stat_t
	if posix.fstat(opened, &after) != .OK {return {}, -1, .Unavailable}
	if after.st_dev != before.st_dev || after.st_ino != before.st_ino ||
	   full_mode(&after) & TYPE_BITS != full_mode(&before) & TYPE_BITS {
		return {}, -1, .Changed
	}
	// The physical path with the case that is on disk.
	physical: [PATH_BUF]u8
	if posix.fcntl(opened, posix.FCNTL_Cmd(F_GETPATH), raw_data(physical[:])) == -1 {return {}, -1, .Unavailable}
	disk_buf: [PATH_BUF]u8
	disk, disk_ok := clean_path(string(cstring(&physical[0])), disk_buf[:])
	if !disk_ok {return {}, -1, .Bad_Path}
	grant, why := grant_from(disk, path, &after, a)
	if why != .None {return {}, -1, why}
	if !keep {return grant, -1, .None}
	kept = true
	return grant, opened, .None
}

// Walks suffix below base. A missing component ends the walk without an
// identity; a link must resolve.
@(private)
reserve_place :: proc(base, suffix: string, a: mem.Allocator) -> (r: Reserved, reason: Reason) {
	plain, plain_err := strings.concatenate({base, "/", suffix}, a)
	if plain_err != nil {return {}, .Out_Of_Memory}

	current: [4096]u8
	n := copy(current[:], base)
	rest := suffix
	missing := false
	for rest != "" {
		part := rest
		if cut := strings.index_byte(rest, '/'); cut >= 0 {
			part, rest = rest[:cut], rest[cut + 1:]
		} else {
			rest = ""
		}
		if n + 1 + len(part) >= len(current) {return {}, .Reserved_Unresolved}
		current[n] = '/'
		n += 1
		n += copy(current[n:], part)
		if missing {continue}
		current[n] = 0
		st: posix.stat_t
		if posix.lstat(cstring(&current[0]), &st) != .OK {
			err := posix.errno()
			if err != .ENOENT && err != .ENOTDIR {return {}, .Reserved_Unresolved}
			missing = true
			continue
		}
		if !posix.S_ISLNK(st.st_mode) {continue}
		// Do not guess the owner path when a trusted alias is dangling.
		resolved: [4096]u8
		real := posix.realpath(cstring(&current[0]), raw_data(resolved[:]))
		if real == nil {return {}, .Reserved_Unresolved}
		clean_buf: [PATH_BUF]u8
		clean, ok := clean_path(string(real), clean_buf[:])
		if !ok {return {}, .Reserved_Unresolved}
		n = copy(current[:], clean)
	}
	current[n] = 0

	r.plain = plain
	physical: [PATH_BUF]u8
	final := string(current[:n])
	if !missing {
		st: posix.stat_t
		if posix.stat(cstring(&current[0]), &st) != .OK {return {}, .Reserved_Unresolved}
		r.found, r.dev, r.ino = true, st.st_dev, st.st_ino
		// A directory may be spelled in another case on disk, and the profile
		// matches the name on disk. A socket is never opened.
		if posix.S_ISDIR(st.st_mode) {
			fd := posix.open(cstring(&current[0]), {.DIRECTORY, .CLOEXEC})
			if fd >= 0 {
				if posix.fcntl(fd, posix.FCNTL_Cmd(F_GETPATH), raw_data(physical[:])) != -1 {
					final = string(cstring(&physical[0]))
				}
				posix.close(fd)
			}
		}
	}
	r.resolved = plain
	if final != plain {
		resolved, err := strings.clone(final, a)
		if err != nil {return {}, .Out_Of_Memory}
		r.resolved = resolved
	}
	return r, .None
}

@(private)
overlaps :: proc(g: Grant, r: Reserved) -> bool {
	when MUTANT == "reserved_open" {
		return false
	}
	if r.found && g.dev == r.dev && g.ino == r.ino {return true}
	return inside(g.path, r.plain) || inside(r.plain, g.path) ||
		inside(g.path, r.resolved) || inside(r.resolved, g.path)
}

@(private)
has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {return true}
	}
	return false
}

@(private)
check_words :: proc(request: ^Request) -> Reason {
	if request.timeout_ms == 0 {return .Bad_Timeout}
	if has_nul(request.program) {return .Bad_Argument}
	for arg in request.args {
		if has_nul(arg) {return .Bad_Argument}
	}
	for e in request.env {
		if !user_env_name(e.name) || has_nul(e.name) || has_nul(e.value) {return .Bad_Environment}
	}
	for e in request.host_env {
		if !host_env_name(e.name) || has_nul(e.value) {return .Bad_Environment}
	}
	return .None
}

// The backend must be a system file that no other user can change.
@(private)
admit_backend :: proc(a: mem.Allocator) -> (Grant, Reason) {
	st: posix.stat_t
	if posix.lstat(BACKEND, &st) != .OK {return {}, .Backend_Missing}
	mode := full_mode(&st)
	if mode & TYPE_BITS != TYPE_REG || st.st_uid != 0 || mode & 0o111 == 0 || mode & 0o022 != 0 {
		return {}, .Backend_Untrusted
	}
	return grant_from(BACKEND, BACKEND, &st, a)
}

// reads and writes are the admitted grants of those lists.
@(private)
admit_program :: proc(path: string, work: Grant, reads, writes: []Grant, places: []Reserved, a: mem.Allocator) -> (Grant, Reason) {
	in_buf: [4096]u8
	name, named := c_text(path, in_buf[:])
	if !named || len(path) == 0 || path[0] != '/' {return {}, .Program_Unavailable}
	out_buf: [4096]u8
	real := posix.realpath(name, raw_data(out_buf[:]))
	if real == nil {return {}, .Program_Unavailable}
	clean_buf: [PATH_BUF]u8
	clean, ok := clean_path(string(real), clean_buf[:])
	if !ok {return {}, .Bad_Path}
	clean_name: [PATH_BUF + 1]u8
	cname, cnamed := c_text(clean, clean_name[:])
	if !cnamed {return {}, .Bad_Path}
	st: posix.stat_t
	if posix.lstat(cname, &st) != .OK || !posix.S_ISREG(st.st_mode) || posix.access(cname, {.X_OK}) != .OK {
		return {}, .Program_Unavailable
	}
	// The profile denies exec beneath every writable path, even one that a
	// read grant also covers. Fail before the start instead.
	for w in writes {
		if inside(clean, w.path) || (w.dev == st.st_dev && w.ino == st.st_ino) {return {}, .Program_Writable}
	}
	readable := inside(clean, work.path)
	for root in SYSTEM_READS {
		readable = readable || inside(clean, root)
	}
	for r in reads {
		readable = readable || inside(clean, r.path)
	}
	if !readable {return {}, .Program_Outside}
	// Changed reports the caller's spelling, and only clean was checked.
	grant, why := grant_from(clean, shown(path), &st, a)
	if why != .None {return {}, why}
	for place in places {
		if overlaps(grant, place) {return {}, .Program_Outside}
	}
	return grant, .None
}

@(private)
admit :: proc(plan: ^Plan, request: ^Request, host: Host) -> Refusal {
	a := mem.dynamic_arena_allocator(&plan.arena)
	if why := check_words(request); why != .None {return {reason = why}}
	backend, backend_why := admit_backend(a)
	if backend_why != .None {return {reason = backend_why}}

	app, _, app_why := open_grant(host.app_root, a)
	if app_why == .Out_Of_Memory {return {reason = app_why}}
	if app_why != .None || app.mode & TYPE_BITS != TYPE_DIR || app.uid != posix.geteuid() || app.mode & 0o022 != 0 {
		return {reason = .App_Root_Unsafe}
	}
	owner, _, owner_why := open_grant(host.owner_home, a)
	if owner_why == .Out_Of_Memory {return {reason = owner_why}}
	if owner_why != .None || owner.mode & TYPE_BITS != TYPE_DIR {return {reason = .App_Root_Unsafe}}

	suffixes := [RESERVED_PLACES - 1]string {
		"control.sock",
		"operator",
		"api-auth",
		"credentials",
		"google-client.json",
		"plugin/plugin-api.sock",
	}
	places: [RESERVED_PLACES]Reserved
	for suffix, i in suffixes {
		place, why := reserve_place(app.path, suffix, a)
		if why != .None {return {reason = why}}
		places[i] = place
	}
	web, web_why := reserve_place(owner.path, ".noko/web-auth", a)
	if web_why != .None {return {reason = web_why}}
	places[RESERVED_PLACES - 1] = web

	reads_end := 1 + len(request.reads)
	writes_end := reads_end + len(request.writes)
	grants_end := writes_end + len(request.credentials)
	pinned, pinned_err := make([]Grant, grants_end + 2, a)
	if pinned_err != nil {return {reason = .Out_Of_Memory}}

	work, work_fd, work_why := open_grant(request.working_dir, a, true)
	if work_why != .None {return refused(work_why, request.working_dir)}
	plan.work_fd, plan.has_work = work_fd, true
	if work.mode & TYPE_BITS != TYPE_DIR {return {.Wrong_Type, request.working_dir}}
	// Below 3 the file actions of the start would overwrite it.
	if work_fd < 3 {
		lifted := posix.FD(posix.fcntl(work_fd, .DUPFD_CLOEXEC, libc.int(3)))
		if lifted < 0 {return {reason = .Unavailable}}
		posix.close(work_fd)
		plan.work_fd = lifted
	}
	pinned[0] = work

	lists := [3][]string{request.reads, request.writes, request.credentials}
	at := 1
	for list in lists {
		for path in list {
			grant, _, why := open_grant(path, a)
			if why != .None {return refused(why, path)}
			pinned[at] = grant
			at += 1
		}
	}
	for grant, i in pinned[:grants_end] {
		for place in places {
			if !overlaps(grant, place) {continue}
			given := request.working_dir
			switch {
			case i >= writes_end: given = request.credentials[i - writes_end]
			case i >= reads_end: given = request.writes[i - reads_end]
			case i >= 1: given = request.reads[i - 1]
			}
			return {.Reserved, given}
		}
	}
	reads := pinned[1:reads_end]
	writes := pinned[reads_end:writes_end]
	credentials := pinned[writes_end:grants_end]
	for c, i in credentials {
		for w in writes {
			if inside(c.path, w.path) || inside(w.path, c.path) || (c.dev == w.dev && c.ino == w.ino) {
				return {.Credential_Writable, request.credentials[i]}
			}
		}
	}
	program, program_why := admit_program(request.program, work, reads, writes, places[:], a)
	if program_why != .None {
		return refused(program_why, shown(request.program))
	}
	pinned[grants_end] = program
	pinned[grants_end + 1] = backend
	plan.pinned = pinned

	// Nothing above changed anything on disk.
	if why := folder_create(&plan.folder, app.cpath, app.path, a); why != .None {return {reason = why}}
	if why := build_profile(plan, request.network, reads, writes, credentials, places[:], a); why != .None {
		return {reason = why}
	}
	if why := build_command(plan, request, program.cpath, a); why != .None {return {reason = why}}

	out_buf, out_err := make([]u8, BUFFER, a)
	if out_err != nil {return {reason = .Out_Of_Memory}}
	err_buf, err_err := make([]u8, BUFFER, a)
	if err_err != nil {return {reason = .Out_Of_Memory}}
	plan.out_buf, plan.err_buf = out_buf, err_buf
	plan.timeout_ms = request.timeout_ms
	return {}
}

@(private)
build_profile :: proc(
	plan: ^Plan,
	network: bool,
	reads, writes, credentials: []Grant,
	places: []Reserved,
	a: mem.Allocator,
) -> Reason {
	total := 1 + len(reads) + len(credentials) + len(writes) + 1 + 2 * len(places)
	paths, err := make([]string, total, a)
	if err != nil {return .Out_Of_Memory}
	at := 0
	paths[at] = plan.pinned[0].path
	at += 1
	for g in reads {
		paths[at] = g.path
		at += 1
	}
	g := Grants{egress = network, reads = paths[:at]}
	from := at
	for grant in credentials {
		paths[at] = grant.path
		at += 1
	}
	g.credentials = paths[from:at]
	from = at
	for grant in writes {
		paths[at] = grant.path
		at += 1
	}
	// The private folder covers its home and tmp.
	paths[at] = plan.folder.path
	at += 1
	g.writes = paths[from:at]
	from = at
	for place in places {
		paths[at] = place.plain
		at += 1
		paths[at] = place.resolved
		at += 1
	}
	g.reserved = paths[from:at]
	profile, why := render(g, a)
	plan.profile = profile
	return why
}

// A later entry replaces an earlier one of the same name.
@(private)
set_env :: proc(list: []Env_Entry, n: ^int, entry: Env_Entry) {
	for &have in list[:n^] {
		if have.name == entry.name {
			have.value = entry.value
			return
		}
	}
	list[n^] = entry
	n^ += 1
}

// argv and envp of sandbox-exec. Nothing is inherited.
@(private)
build_command :: proc(plan: ^Plan, request: ^Request, program: cstring, a: mem.Allocator) -> Reason {
	profile, profile_err := strings.clone_to_cstring(plan.profile, a)
	if profile_err != nil {return .Out_Of_Memory}
	argv, argv_err := make([]cstring, 4 + len(request.args) + 1, a)
	if argv_err != nil {return .Out_Of_Memory}
	argv[0], argv[1], argv[2], argv[3] = BACKEND, "-p", profile, program
	for arg, i in request.args {
		text, err := strings.clone_to_cstring(arg, a)
		if err != nil {return .Out_Of_Memory}
		argv[4 + i] = text
	}
	home, home_err := strings.concatenate({plan.folder.path, "/home"}, a)
	if home_err != nil {return .Out_Of_Memory}
	tmp, tmp_err := strings.concatenate({plan.folder.path, "/tmp"}, a)
	if tmp_err != nil {return .Out_Of_Memory}

	entries, entries_err := make([]Env_Entry, len(request.env) + len(request.host_env) + 4, a)
	if entries_err != nil {return .Out_Of_Memory}
	n := 0
	for e in request.env {set_env(entries, &n, e)}
	for e in request.host_env {set_env(entries, &n, e)}
	set_env(entries, &n, {"HOME", home})
	set_env(entries, &n, {"TMPDIR", tmp})
	set_env(entries, &n, {"TMP", tmp})
	set_env(entries, &n, {"TEMP", tmp})
	envp, envp_err := make([]cstring, n + 1, a)
	if envp_err != nil {return .Out_Of_Memory}
	for e, i in entries[:n] {
		text, err := strings.concatenate({e.name, "=", e.value, "\x00"}, a)
		if err != nil {return .Out_Of_Memory}
		envp[i] = cstring(raw_data(text))
	}
	plan.argv, plan.envp = argv, envp
	return .None
}
