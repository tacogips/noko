#+build darwin
// Local execution of `noko storage compact`. The whole plan is measured before
// the first writable open. Admission and progress are decided by the public
// procedures of odin/storagecompact. See
// docs/migration/noko-storage-compaction.md.
package storagecompact_local

import sc ".."
import ds "../../doctorstorage"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

// Test builds only. After the plan of an apply is sealed the process writes one
// line to stderr and waits for one byte on stdin.
PAUSE_BEFORE_APPLY :: #config(STORAGECOMPACT_PAUSE, false)

@(private)
HEADER_BYTES :: 100
@(private)
HEADER_MAGIC :: "SQLite format 3\x00"
@(private)
HEADER_WRITE_VERSION :: 18
@(private)
HEADER_READ_VERSION :: 19
@(private)
VERSION_ROLLBACK :: u8(1)
@(private)
VERSION_WRITE_AHEAD :: u8(2)

// Borrowed by `run`. Empty roots select the defaults below the application root.
Request :: struct {
	home, cwd, xdg_config_home:       string,
	memory_root, kv_root, cache_root: string,
	apply, allow_live:                bool,
	line_safe:                        bool, // refuse paths that would break text rows
}

Stage :: enum u8 {
	Resolve,
	Discover,
	Measure,
	Vacuum,
}

stage_name :: proc(s: Stage) -> string {
	switch s {
	case .Resolve: return "resolve"
	case .Discover: return "discover"
	case .Measure: return "measure"
	case .Vacuum: return "vacuum"
	}
	return "unknown"
}

// What a row is bound to between observation and use.
@(private)
Binding :: struct {
	id:                             sc.Identity,
	managed:                        int,
	parent_dev, parent_ino:         u64,
}

Row :: struct {
	path:        string, // borrows Outcome.paths
	estimate:    sc.Estimate,
	bytes_after: u64,
	binding:     Binding,
}

Outcome :: struct {
	rows:      [dynamic]Row,
	run:       sc.Run, // refusal, issue count and completed rows
	stage:     Stage,
	row:       int, // one-based row of the failure, zero when none
	paths:     [dynamic]string,
	allocator: mem.Allocator,
}

outcome_destroy :: proc(o: ^Outcome) {
	for p in o.paths {delete(p, o.allocator)}
	delete(o.paths)
	delete(o.rows)
	o^ = {}
}

@(private)
Scan :: struct {
	outcome:    ^Outcome,
	candidates: [dynamic]sc.Candidate,
	bindings:   [dynamic]Binding,
	examined:   int,
	visits:     int,
	owned:      int,
	line_safe:  bool,
}

// Collapse separators and inner ".". Parent traversal is refused, never resolved.
@(private)
normalize :: proc(base, path: string, allocator: mem.Allocator) -> (string, sc.Refusal) {
	if len(path) == 0 {return "", .Base_Path}
	full := path
	joined: string
	defer delete(joined, allocator)
	if path[0] != '/' {
		if len(base) == 0 || base[0] != '/' {return "", .Base_Path}
		err: mem.Allocator_Error
		joined, err = strings.concatenate({base, "/", path}, allocator)
		if err != nil {return "", .Allocation}
		full = joined
	}
	if !valid_absolute(full) || !utf8.valid_string(full) {return "", .Base_Path}
	out, err := make([]u8, len(full) + 1, allocator)
	if err != nil {return "", .Allocation}
	n := 0
	rest := full
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." {continue}
		out[n] = '/'
		n += 1
		n += copy(out[n:], part)
	}
	if n == 0 {
		out[0] = '/'
		n = 1
	}
	result, clone_err := strings.clone(string(out[:n]), allocator)
	delete(out, allocator)
	if clone_err != nil {return "", .Allocation}
	return result, .None
}

@(private)
config_bound :: proc(req: Request, allocator: mem.Allocator) -> sc.Refusal {
	if !valid_absolute(req.home) {return .Base_Path}
	base: string
	suffix := "/noko/config.toml"
	if len(req.xdg_config_home) > 0 && req.xdg_config_home[0] == '/' {
		base = req.xdg_config_home
	} else {
		base = req.home
		suffix = "/.config/noko/config.toml"
	}
	path, err := strings.concatenate({base, suffix}, allocator)
	if err != nil {return .Allocation}
	defer delete(path, allocator)
	// No trusted resolver of the configured database exists yet.
	return .None if proven_absent(path) else .Config_Binding
}

@(private)
reserve :: proc(s: ^Scan, n: int) -> bool {
	if !ds.admits(s.owned, n, ds.MAX_OWNED_BYTES) {return false}
	s.owned += n
	return true
}

@(private)
line_breaking :: proc(path: string) -> bool {
	for c in transmute([]u8)path {
		if c < 0x20 || c == 0x7f {return true}
	}
	return false
}

@(private)
add_candidate :: proc(s: ^Scan, path: string, id: sc.Identity, parent: i32, managed: int) -> sc.Refusal {
	if id.links != 1 || !owned_private(id) {return .Unsafe}
	if s.line_safe && line_breaking(path) {return .Base_Path}
	if !ds.admits(len(s.candidates), 1, ds.MAX_ROWS) ||
	   !reserve(s, len(path) + size_of(Row) + size_of(Binding)) {
		return .Limit
	}
	dir, ok := stat_fd(parent)
	if !ok {return .Changed}
	copied, err := strings.clone(path, s.outcome.allocator)
	if err != nil {return .Allocation}
	if _, e := append(&s.outcome.paths, copied); e != nil {
		delete(copied, s.outcome.allocator)
		return .Allocation
	}
	if _, e := append(&s.bindings, Binding{id, managed, dir.dev, dir.ino}); e != nil {return .Allocation}
	if _, e := append(&s.candidates, sc.Candidate{copied, id, len(s.bindings) - 1}); e != nil {return .Allocation}
	return .None
}

@(private)
list_names :: proc(s: ^Scan, fd: i32, names: ^[dynamic]string) -> sc.Refusal {
	dup := posix.dup(posix.FD(fd))
	if dup < 0 {return .Unsafe}
	handle := posix.fdopendir(dup)
	if handle == nil {
		posix.close(dup)
		return .Unsafe
	}
	defer {_ = posix.closedir(handle)}
	for {
		sc_errno()^ = 0
		entry := posix.readdir(handle)
		if entry == nil {
			if sc_errno()^ != 0 {return .Unsafe}
			break
		}
		name := string(cstring(rawptr(&entry.d_name[0])))
		if name == "." || name == ".." {continue}
		if !ds.admits(s.examined, 1, ds.MAX_EXAMINED) {return .Limit}
		s.examined += 1
		if !utf8.valid_string(name) {return .Base_Path}
		if !reserve(s, len(name) + size_of(string)) {return .Limit}
		copied, err := strings.clone(name, s.outcome.allocator)
		if err != nil {return .Allocation}
		if _, e := append(names, copied); e != nil {
			delete(copied, s.outcome.allocator)
			return .Allocation
		}
	}
	slice.sort(names[:])
	return .None
}

@(private)
walk :: proc(s: ^Scan, fd: i32, path: string, managed: int, device: u64, depth: int) -> sc.Refusal {
	names, err := make([dynamic]string, 0, 16, s.outcome.allocator)
	if err != nil {return .Allocation}
	defer {
		for n in names {
			s.owned -= len(n) + size_of(string)
			delete(n, s.outcome.allocator)
		}
		delete(names)
	}
	list_names(s, fd, &names) or_return
	for name in names {
		left, cut := ds.charge(depth, s.visits)
		if cut != .None {return .Limit}
		s.visits = left
		seen, found, ok := stat_at(fd, name)
		if !ok || !found {return .Changed}
		kind := kind_of(seen)
		if kind == TYPE_LINK {continue}
		if kind != TYPE_DIRECTORY && !sc.database_name(name) {continue}
		child, cerr := strings.concatenate({path, "/", name}, s.outcome.allocator)
		if cerr != nil {return .Allocation}
		defer delete(child, s.outcome.allocator)
		switch kind {
		case TYPE_DIRECTORY:
			if seen.dev != device || !owned_private(seen) {return .Unsafe}
			next := open_same(fd, name, seen) or_return
			defer close_fd(next)
			walk(s, next, child, managed, device, depth + 1) or_return
		case TYPE_REGULAR:
			if seen.dev != device {return .Unsafe}
			add_candidate(s, child, seen, fd, managed) or_return
		case:
			return .Unsafe
		}
	}
	return .None
}

// An absent root, a link and an unrelated file contribute nothing.
@(private)
add_root :: proc(s: ^Scan, path: string) -> sc.Refusal {
	fd, leaf, absent, why := open_parent(path, len(path))
	if why != .None {return why}
	if absent {return .None}
	defer close_fd(fd)
	seen, found, ok := stat_at(fd, leaf)
	if !ok {return .Unsafe}
	if !found {return .None}
	switch kind_of(seen) {
	case TYPE_LINK:
		return .None
	case TYPE_DIRECTORY:
		if !owned_private(seen) {return .Unsafe}
		next := open_same(fd, leaf, seen) or_return
		defer close_fd(next)
		return walk(s, next, path, len(path), seen.dev, 0)
	}
	if !sc.database_name(leaf) {return .None}
	parent, parent_ok := stat_fd(fd)
	if kind_of(seen) != TYPE_REGULAR || !parent_ok || !owned_private(parent) {return .Unsafe}
	return add_candidate(s, path, seen, fd, parent_length(path))
}

@(private)
discover :: proc(req: Request, o: ^Outcome) -> sc.Refusal {
	allocator := o.allocator
	s := Scan{outcome = o, visits = ds.MAX_VISITS, line_safe = req.line_safe}
	s.candidates.allocator = allocator
	s.bindings.allocator = allocator
	defer delete(s.candidates)
	defer delete(s.bindings)

	home := normalize("", req.home, allocator) or_return
	defer delete(home, allocator)
	// The runtime database is one file. Its directory is never scanned.
	defaults := [4]string{
		".noko/nokoapp/sessions/runtime-message-log.sqlite",
		".noko/nokoapp/memory",
		".noko/nokoapp/kv",
		".noko/nokoapp/cache",
	}
	overrides := [4]string{"", req.memory_root, req.kv_root, req.cache_root}
	roots: [4]string
	defer for r in roots {delete(r, allocator)}
	for override, i in overrides {
		if override == "" {
			roots[i] = normalize(home, defaults[i], allocator) or_return
		} else {
			roots[i] = normalize(req.cwd, override, allocator) or_return
		}
	}
	o.stage = .Discover
	for root in roots {
		add_root(&s, root) or_return
	}

	scratch, err := make([]int, len(s.candidates), allocator)
	if err != nil {return .Allocation}
	defer delete(scratch, allocator)
	kept := sc.select(s.candidates[:], scratch) or_return
	for c in s.candidates[:kept] {
		if _, e := append(&o.rows, Row{path = c.path, binding = s.bindings[c.tag]}); e != nil {return .Allocation}
	}
	return .None
}

// The name and the pinned descriptor still are the observed file.
@(private)
still_same :: proc(row: ^Row, dir: i32, leaf: string, fd: i32) -> bool {
	named, found, ok := stat_at(dir, leaf)
	opened, opened_ok := stat_fd(fd)
	return ok && found && opened_ok && named == row.binding.id && opened == row.binding.id
}

// Re-resolve a row from "/" and pin it. The descriptor must outlive any SQLite
// handle, because closing it drops this process's record locks on the file.
@(private)
pin :: proc(row: ^Row) -> (dir, fd: i32, leaf: string, why: sc.Refusal) {
	dir, fd = -1, -1
	absent: bool
	dir, leaf, absent, why = open_parent(row.path, row.binding.managed)
	if absent {why = .Changed}
	if why != .None {return}
	parent, parent_ok := stat_fd(dir)
	named, found, ok := stat_at(dir, leaf)
	if !parent_ok || parent.dev != row.binding.parent_dev || parent.ino != row.binding.parent_ino ||
	   !ok || !found || named != row.binding.id {
		why = .Changed
		return
	}
	why = journals_clean(dir, leaf)
	if why != .None {return}
	c: Cpath
	name, fits := cpath(&c, leaf)
	if !fits {
		why = .Limit
		return
	}
	fd = i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK, .NOCTTY}))
	if fd < 0 || !still_same(row, dir, leaf, fd) {why = .Changed}
	return
}

@(private)
read_facts :: proc(row: ^Row, fd: i32, allocator: mem.Allocator) -> (raw: sc.Raw, why: sc.Refusal) {
	size := row.binding.id.size
	if size < HEADER_BYTES {return {}, .Corrupt}
	head: [HEADER_BYTES]u8
	if !read_exact(fd, head[:]) {return {}, .Changed}
	if string(head[:len(HEADER_MAGIC)]) != HEADER_MAGIC {return {}, .Corrupt}
	version := head[HEADER_WRITE_VERSION]
	if version != head[HEADER_READ_VERSION] {return {}, .Journal_Mode}
	switch version {
	case VERSION_ROLLBACK:
		c: Cpath
		path, fits := cpath(&c, row.path)
		if !fits {return {}, .Limit}
		return measure_file(path, size)
	case VERSION_WRITE_AHEAD:
		// Opening in place would create sidecars, so measure a private copy.
		if size > sc.MAX_IMAGE_BYTES {return {}, .Limit}
		image, err := make([]u8, int(size), allocator)
		if err != nil {return {}, .Allocation}
		defer delete(image, allocator)
		copy(image, head[:])
		if !read_exact(fd, image[HEADER_BYTES:]) {return {}, .Changed}
		image[HEADER_WRITE_VERSION] = VERSION_ROLLBACK
		image[HEADER_READ_VERSION] = VERSION_ROLLBACK
		return measure_image(image)
	}
	return {}, .Journal_Mode
}

@(private)
measure :: proc(o: ^Outcome, row: ^Row) -> sc.Refusal {
	dir, fd, leaf, why := pin(row)
	defer close_fd(dir)
	defer close_fd(fd)
	if why != .None {return why}
	raw := read_facts(row, fd, o.allocator) or_return
	if !still_same(row, dir, leaf, fd) {return .Changed}
	journals_clean(dir, leaf) or_return
	row.estimate = sc.run_measure(&o.run, raw) or_return
	return .None
}

// One guarded VACUUM. The lock taken for admission is held until close.
@(private)
vacuum :: proc(o: ^Outcome, row: ^Row) -> sc.Refusal {
	dir, fd, leaf, why := pin(row)
	defer close_fd(dir)
	defer close_fd(fd)
	if why != .None {return why}
	c: Cpath
	path, fits := cpath(&c, row.path)
	if !fits {return .Limit}

	db: rawptr
	db, why = vacuum_open(path)
	lock := sc.Lock.Unheld
	if why == .None && !o.run.allow_live {
		#partial switch locked := lock_exclusive(db); locked {
		case .None: lock = .Exclusive
		case .Busy: lock = .Busy
		case: why = locked
		}
	}
	if why == .None {
		unchanged := still_same(row, dir, leaf, fd)
		if lock != .Busy {
			raw: sc.Raw
			raw, why = read_counts(db, row.binding.id.size)
			if why == .None {
				now, bad := sc.estimate(raw)
				unchanged = unchanged && bad == .None && now == row.estimate
			}
		}
		if why == .None {why = sc.run_issue(&o.run, unchanged, lock)}
	}
	if why == .None {why = execute(db, "VACUUM")}
	why = close_database(db, why)
	if why != .None {return why}

	// The same file, measured after a successful close.
	named, found, ok := stat_at(dir, leaf)
	opened, opened_ok := stat_fd(fd)
	before := row.binding.id
	same := ok && found && opened_ok && named == opened && opened.dev == before.dev &&
		opened.ino == before.ino && opened.links == before.links && opened.uid == before.uid &&
		opened.mode == before.mode && journals_clean(dir, leaf) == .None
	sc.run_complete(&o.run, same) or_return
	row.bytes_after = opened.size
	return .None
}

@(private)
pause_before_apply :: proc() {
	when PAUSE_BEFORE_APPLY {
		line := "paused\n"
		_ = posix.write(2, raw_data(line), uint(len(line)))
		answer: [1]u8
		_ = posix.read(0, raw_data(answer[:]), 1)
	}
}

@(private)
operate :: proc(req: Request, o: ^Outcome) -> sc.Refusal {
	config_bound(req, o.allocator) or_return
	discover(req, o) or_return
	o.stage = .Measure
	for &row, i in o.rows {
		o.row = i + 1
		measure(o, &row) or_return
	}
	o.row = 0
	sc.run_seal(&o.run)
	if !req.apply {return .None}
	pause_before_apply()
	o.stage = .Vacuum
	for &row, i in o.rows {
		o.row = i + 1
		config_bound(req, o.allocator) or_return
		vacuum(o, &row) or_return
	}
	o.row = 0
	return .None
}

// Plan and, when requested, compact. The caller destroys the outcome. A failed
// outcome keeps the completed count and no rows are to be published.
run :: proc(req: Request, allocator: mem.Allocator) -> (o: Outcome) {
	o.allocator = allocator
	o.rows.allocator = allocator
	o.paths.allocator = allocator
	o.run = sc.run_new(req.apply, req.allow_live)
	why := operate(req, &o)
	if why != .None {
		sc.run_fail(&o.run, why)
	}
	return
}
