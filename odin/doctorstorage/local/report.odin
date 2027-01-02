#+build darwin
// Read-only observation behind `noko doctor storage`. Every directory is opened
// component by component from "/" without following links. Nothing is created,
// written, locked or executed, and no database is opened.
package doctorstorage_local

import ds ".."
import "core:encoding/json"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// Declared in the order of their report keys.
Component :: enum u8 {
	Bubblewrap,
	Config,
	Containers,
	Legacy,
	Package_Sync,
	Sandbox,
	Storage,
}

Config_State :: enum u8 {
	Absent_Defaults,
	Invalid,
	Unavailable,
}

TOOL_NAMES := [6]string{"bwrap", "container", "docker", "git", "podman", "sandbox-exec"}

Request :: struct {
	scope:            ds.Scope,
	home:             string,
	working_dir:      string, // as supplied, or the invocation directory
	cwd:              string,
	xdg_config_home:  string,
	has_xdg:          bool,
	path_env:         string,
}

Package_Store :: struct {
	scope:      ds.Root,
	store_root: string,
	error:      string,
}

Report :: struct {
	app_root:       string,
	rows:           [dynamic]ds.Row,
	total:          u64,
	legacy_present: bool,
	legacy_symlink: bool,
	config_path:    string,
	config_state:   Config_State,
	config_error:   string,
	packages:       [dynamic]Package_Store,
	tools:          [6]bool,
	diagnostics:    [Component][ds.Reason]u32,
	owned:          [dynamic]string,
	owned_bytes:    int,
}

@(private)
Observer :: struct {
	report:      ^Report,
	alloc:       mem.Allocator,
	refusal:     ds.Refusal,
	examined:    int,
	legacy_dev:  u64,
	legacy_ino:  u64,
	legacy_dir:  bool,
}

report_destroy :: proc(r: ^Report, allocator: mem.Allocator) {
	for s in r.owned {delete(s, allocator)}
	delete(r.owned)
	delete(r.rows)
	delete(r.packages)
	r^ = {}
}

@(private)
refuse :: proc(o: ^Observer, why: ds.Refusal) {
	if o.refusal == .None {o.refusal = why}
}

@(private)
note :: proc(o: ^Observer, c: Component, why: ds.Reason) {
	if why != .None {o.report.diagnostics[c][why] += 1}
}

// Count bytes against the report ceiling before they are allocated.
@(private)
reserve_bytes :: proc(o: ^Observer, n: int) -> bool {
	if !ds.admits(o.report.owned_bytes, n, ds.MAX_OWNED_BYTES) {
		refuse(o, .Capacity)
		return false
	}
	o.report.owned_bytes += n
	return true
}

// Join like Path::join and keep the result until the report is released.
@(private)
keep_join :: proc(o: ^Observer, base, name: string) -> (string, bool) {
	sep := "" if len(base) == 0 || base[len(base) - 1] == '/' || len(name) == 0 else "/"
	if !reserve_bytes(o, len(base) + len(sep) + len(name) + size_of(string)) {return "", false}
	s, err := strings.concatenate({base, sep, name}, o.alloc)
	if err != nil {
		refuse(o, .Allocation)
		return "", false
	}
	if _, aerr := append(&o.report.owned, s); aerr != nil {
		delete(s, o.alloc)
		refuse(o, .Allocation)
		return "", false
	}
	return s, true
}

@(private)
valid_base :: proc(path: string) -> bool {
	if len(path) == 0 || len(path) > 4096 || !utf8.valid_string(path) {return false}
	return strings.index_byte(path, 0) < 0
}

// Lexical form of an absolute path. Links are refused during the walk, so
// ".." names the same directory lexically and physically.
@(private)
normalize :: proc(o: ^Observer, path: string) -> (string, bool) {
	parts: [dynamic]string
	parts.allocator = o.alloc
	defer delete(parts)
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		switch part {
		case "", ".":
		case "..":
			if len(parts) > 0 {pop(&parts)}
		case:
			if _, err := append(&parts, part); err != nil {
				refuse(o, .Allocation)
				return "", false
			}
		}
	}
	out, ok := keep_join(o, "/", "")
	for part in parts {
		if !ok {break}
		out, ok = keep_join(o, out, part)
	}
	return out, ok
}

@(private)
free_names :: proc(o: ^Observer, names: ^[dynamic]string) {
	for n in names {
		o.report.owned_bytes -= len(n) + size_of(string)
		delete(n, o.alloc)
	}
	delete(names^)
}

// Names of one directory in byte order. A failed read keeps the names already
// returned and is never restarted.
@(private)
list_names :: proc(o: ^Observer, fd: i32, label: string) -> (names: [dynamic]string) {
	names.allocator = o.alloc
	it, ok := dir_iter_open(fd)
	if !ok {
		note(o, .Storage, .Read_Failed)
		return
	}
	defer dir_iter_close(&it)
	for {
		name, more, failed := dir_iter_next(&it, label, len(names))
		if failed {
			note(o, .Storage, .Interrupted)
			break
		}
		if !more {break}
		if name == "." || name == ".." {continue}
		if !ds.admits(o.examined, 1, ds.MAX_EXAMINED) {
			refuse(o, .Capacity)
			break
		}
		o.examined += 1
		if !utf8.valid_string(name) {
			refuse(o, .Name)
			break
		}
		if !reserve_bytes(o, len(name) + size_of(string)) {break}
		copied, err := strings.clone(name, o.alloc)
		if err != nil {
			refuse(o, .Allocation)
			break
		}
		if _, aerr := append(&names, copied); aerr != nil {
			delete(copied, o.alloc)
			refuse(o, .Allocation)
			break
		}
	}
	slice.sort(names[:])
	return
}

@(private)
is_legacy :: proc(o: ^Observer, s: Stat) -> bool {
	return o.legacy_dir && s.dev == o.legacy_dev && s.ino == o.legacy_ino
}

// Open a directory entry and confirm it is the one that was examined.
@(private)
open_checked :: proc(o: ^Observer, parent: i32, name: cstring, seen: Stat) -> (fd: i32, why: ds.Reason) {
	fd = open_dir_at(parent, name)
	if fd < 0 {
		return -1, errno_reason(last_errno())
	}
	s, ok := stat_fd(fd)
	switch {
	case !ok: why = .Stat_Failed
	case s.dev != seen.dev || s.ino != seen.ino: why = .Changed
	case is_legacy(o, s): why = .Legacy_Excluded
	}
	if why != .None {
		close_fd(fd)
		return -1, why
	}
	return fd, .None
}

// Open an absolute directory path without following any link.
@(private)
open_path :: proc(o: ^Observer, path: string) -> (fd: i32, why: ds.Reason) {
	if len(path) == 0 || path[0] != '/' {return -1, .Unsafe}
	cur := open_slash()
	if cur < 0 {return -1, .Read_Failed}
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." {continue}
		c: Cname
		if !cname(&c, part) {
			close_fd(cur)
			return -1, .Read_Failed
		}
		s, code := stat_at(cur, cptr(&c), false)
		reason: ds.Reason
		switch {
		case code != 0: reason = errno_reason(code)
		case s.kind == .Link: reason = .Refused_Link
		case s.kind != .Directory: reason = .Wrong_Type
		}
		next: i32 = -1
		if reason == .None {next, reason = open_checked(o, cur, cptr(&c), s)}
		close_fd(cur)
		if reason != .None {return -1, reason}
		cur = next
	}
	return cur, .None
}

// Logical bytes below one entry within the shared budget of its top child.
@(private)
size_of_entry :: proc(o: ^Observer, parent: i32, name: string, depth: int, remaining: ^int) -> (total: u64) {
	if o.refusal != .None {return}
	left, cut := ds.charge(depth, remaining^)
	if cut != .None {
		note(o, .Storage, cut)
		return
	}
	remaining^ = left
	c: Cname
	if !cname(&c, name) {
		note(o, .Storage, .Stat_Failed)
		return
	}
	s, code := stat_at(parent, cptr(&c), false)
	if code != 0 || stat_fault(name) {
		note(o, .Storage, .Stat_Failed)
		return
	}
	if s.kind != .Directory {return ds.contribution(s.kind, s.size)}
	fd, why := open_checked(o, parent, cptr(&c), s)
	if why != .None {
		note(o, .Storage, why)
		return
	}
	defer close_fd(fd)
	names := list_names(o, fd, name)
	defer free_names(o, &names)
	for child in names {
		if o.refusal != .None {break}
		if remaining^ == 0 && depth < ds.MAX_DEPTH {
			note(o, .Storage, .Visit_Cutoff)
			break
		}
		more := size_of_entry(o, fd, child, depth + 1, remaining)
		sum, ok := ds.add_bytes(total, more)
		if !ok {
			refuse(o, .Overflow)
			break
		}
		total = sum
	}
	return
}

@(private)
scan_root :: proc(o: ^Observer, open_root, display: string) {
	fd, why := open_path(o, open_root)
	if why != .None {
		note(o, .Storage, why)
		return
	}
	defer close_fd(fd)
	names := list_names(o, fd, "")
	defer free_names(o, &names)
	for name in names {
		if o.refusal != .None {return}
		if !ds.admits(len(o.report.rows), 1, ds.MAX_ROWS) || !reserve_bytes(o, size_of(ds.Row)) {
			refuse(o, .Capacity)
			return
		}
		path, ok := keep_join(o, display, name)
		if !ok {return}
		remaining := ds.MAX_VISITS
		bytes := size_of_entry(o, fd, name, 0, &remaining)
		if _, err := append(&o.report.rows, ds.Row{path, bytes, len(o.report.rows)}); err != nil {
			refuse(o, .Allocation)
			return
		}
	}
}

@(private)
observe_legacy :: proc(o: ^Observer, home: string) {
	fd, why := open_path(o, home)
	if why != .None {
		note(o, .Legacy, why)
		return
	}
	defer close_fd(fd)
	s, code := stat_at(fd, ".riela", false)
	if code != 0 {
		if errno_reason(code) != .Absent {note(o, .Legacy, errno_reason(code))}
		return
	}
	o.report.legacy_present = true
	o.report.legacy_symlink = s.kind == .Link
	if s.kind == .Directory {
		o.legacy_dir, o.legacy_dev, o.legacy_ino = true, s.dev, s.ino
	}
}

@(private)
observe_config :: proc(o: ^Observer, req: Request, home: string) {
	r := o.report
	base: string
	ok: bool
	if req.has_xdg {
		if !valid_base(req.xdg_config_home) || req.xdg_config_home[0] != '/' {
			r.config_state = .Invalid
			r.config_error = "XDG_CONFIG_HOME is not an absolute path"
			note(o, .Config, .Unsafe)
			return
		}
		base, ok = keep_join(o, req.xdg_config_home, "")
	} else {
		base, ok = keep_join(o, home, ".config")
	}
	if !ok {return}
	dir: string
	dir, ok = keep_join(o, base, "noko")
	if !ok {return}
	r.config_path, ok = keep_join(o, dir, "config.toml")
	if !ok {return}
	open_dir: string
	open_dir, ok = normalize(o, dir)
	if !ok {return}
	fd, why := open_path(o, open_dir)
	s: Stat
	if why == .None {
		defer close_fd(fd)
		code: i32
		s, code = stat_at(fd, "config.toml", false)
		if code != 0 {
			why = errno_reason(code)
		} else if s.kind == .Link {
			why = .Refused_Link
		} else if s.kind != .Other || !s.regular {
			why = .Wrong_Type
		}
	}
	#partial switch why {
	case .None:
		r.config_state = .Unavailable
		r.config_error = "config validation is unavailable"
		note(o, .Config, .Unavailable)
	case .Absent:
		r.config_state = .Absent_Defaults
	case .Refused_Link:
		r.config_state = .Unavailable
		r.config_error = "config path is linked"
		note(o, .Config, why)
	case .Wrong_Type:
		r.config_state = .Invalid
		r.config_error = "config path has the wrong type"
		note(o, .Config, why)
	case:
		r.config_state = .Invalid
		r.config_error = "config path cannot be read"
		note(o, .Config, why)
	}
}

// Recognize only the outer shape of a version 1 lockfile. Entry fields are not
// admitted, so a recognized lock still proves nothing about synchronization.
@(private)
classify_lock :: proc(o: ^Observer, data: []u8) -> ds.Reason {
	if !ds.nesting_admitted(data) {return .Corrupt}
	context.allocator = o.alloc
	p := json.make_parser_from_bytes(data, .JSON, true, o.alloc)
	value, err := json.parse_value(&p)
	defer json.destroy_value(value, o.alloc)
	if err != .None || p.curr_token.kind != .EOF {return .Corrupt}
	root, is_object := value.(json.Object)
	if !is_object || len(root) != 3 {return .Unrecognized}
	version, has_version := root["lockfileVersion"].(json.Integer)
	_, has_generator := root["generatedBy"].(json.String)
	packages, has_packages := root["packages"].(json.Object)
	if !has_version || version != 1 || !has_generator || !has_packages {return .Unrecognized}
	for name, entry in packages {
		fields, entry_object := entry.(json.Object)
		if !entry_object {return .Unrecognized}
		declared, named := fields["name"].(json.String)
		if !named || string(declared) != name {return .Unrecognized}
	}
	return .None
}

@(private)
read_lock :: proc(o: ^Observer, dir: i32, name: cstring, seen: Stat) -> ds.Reason {
	if seen.size > ds.MAX_LOCK_BYTES {return .Too_Large}
	fd := open_file_at(dir, name)
	if fd < 0 {return .Inaccessible}
	defer close_fd(fd)
	s, ok := stat_fd(fd)
	if !ok || !s.regular || s.dev != seen.dev || s.ino != seen.ino || s.size != seen.size {return .Changed}
	data, err := make([]u8, int(seen.size) + 1, o.alloc)
	if err != nil {
		refuse(o, .Allocation)
		return .Unavailable
	}
	defer delete(data, o.alloc)
	n, read_ok := read_all(fd, data)
	if !read_ok {return .Inaccessible}
	if u64(n) != seen.size {return .Changed}
	return classify_lock(o, data[:n])
}

@(private)
add_store :: proc(o: ^Observer, scope: ds.Root, store_root: string, why: ds.Reason) {
	note(o, .Package_Sync, why)
	message: string
	#partial switch why {
	case .None, .Unavailable: message = "synchronization state is unavailable"
	case .Refused_Link: message = "package state is linked"
	case .Dangling: message = "package state is a dangling link"
	case .Wrong_Type: message = "package state has the wrong type"
	case .Too_Large: message = "lockfile exceeds the size limit"
	case .Corrupt: message = "lockfile is corrupt"
	case .Unrecognized: message = "lockfile is not recognized"
	case: message = "package state is inaccessible"
	}
	if !reserve_bytes(o, size_of(Package_Store)) {return}
	if _, err := append(&o.report.packages, Package_Store{scope, store_root, message}); err != nil {
		refuse(o, .Allocation)
	}
}

@(private)
link_reason :: proc(dir: i32, name: cstring) -> ds.Reason {
	_, code := stat_at(dir, name, true)
	return .Dangling if code != 0 && errno_reason(code) == .Absent else .Refused_Link
}

@(private)
observe_packages :: proc(o: ^Observer, scope: ds.Root, parent: string) {
	store, ok := keep_join(o, parent, ".noko")
	if !ok {return}
	store_root: string
	store_root, ok = normalize(o, store)
	if !ok {return}
	fd, why := open_path(o, store_root)
	if why != .None {
		if why != .Absent {add_store(o, scope, store_root, why)}
		return
	}
	defer close_fd(fd)
	packages, code := stat_at(fd, "packages", false)
	if code != 0 {
		if errno_reason(code) != .Absent {add_store(o, scope, store_root, .Inaccessible)}
		return
	}
	if packages.kind == .Link {
		add_store(o, scope, store_root, link_reason(fd, "packages"))
		return
	}
	if packages.kind != .Directory {
		note(o, .Package_Sync, .Wrong_Type)
		return
	}
	// User locks live at the store root and project locks at its parent.
	lock_fd := fd
	if scope == .Project {
		lock_root: string
		lock_root, ok = normalize(o, parent)
		if !ok {return}
		opened, lock_why := open_path(o, lock_root)
		if lock_why != .None {
			add_store(o, scope, store_root, lock_why)
			return
		}
		lock_fd = opened
	}
	defer if lock_fd != fd {close_fd(lock_fd)}
	for name in ([2]cstring{"noko-lock.json", "riela-lock.json"}) {
		s, lock_code := stat_at(lock_fd, name, false)
		if lock_code != 0 {
			if errno_reason(lock_code) == .Absent {continue}
			add_store(o, scope, store_root, .Inaccessible)
			return
		}
		state: ds.Reason
		switch {
		case s.kind == .Link: state = link_reason(lock_fd, name)
		case !s.regular: state = .Wrong_Type
		case:
			state = read_lock(o, lock_fd, name, s)
			if state == .None {state = .Unavailable}
		}
		add_store(o, scope, store_root, state)
		return
	}
	// An older name is evidence of packages that were never synchronized.
	if _, old := stat_at(lock_fd, "packages.lock.json", false); old == 0 {
		add_store(o, scope, store_root, .Unrecognized)
	}
}

// Presence by file metadata only. Nothing found here is executed.
@(private)
observe_tools :: proc(o: ^Observer, path_env: string) {
	rest := path_env
	entries := 0
	for dir in strings.split_iterator(&rest, ":") {
		if len(dir) == 0 || dir[0] != '/' {continue}
		if entries >= 256 {
			note(o, .Sandbox, .Too_Large)
			break
		}
		entries += 1
		for tool, i in TOOL_NAMES {
			if !o.report.tools[i] && regular_file(dir, tool) {o.report.tools[i] = true}
		}
	}
}

@(private)
observe_containers :: proc(o: ^Observer, app_root: string) {
	fd, why := open_path(o, app_root)
	if why != .None {
		note(o, .Containers, why)
		return
	}
	defer close_fd(fd)
	s, code := stat_at(fd, "containers.toml", false)
	if code != 0 {
		note(o, .Containers, errno_reason(code))
		return
	}
	dir, ok := stat_fd(fd)
	switch {
	case s.kind == .Link: note(o, .Containers, .Refused_Link)
	case !s.regular: note(o, .Containers, .Wrong_Type)
	case !ok || !owned_private(dir, 0o700) || !owned_private(s, 0o600) || s.links != 1:
		note(o, .Containers, .Unsafe)
	case s.size > ds.MAX_REGISTRY_BYTES: note(o, .Containers, .Too_Large)
	case: note(o, .Containers, .Unavailable) // No registry decoder exists yet.
	}
}

// Observe once. On refusal the report is already released.
observe :: proc(req: Request, allocator: mem.Allocator) -> (report: Report, refusal: ds.Refusal) {
	report.rows.allocator = allocator
	report.packages.allocator = allocator
	report.owned.allocator = allocator
	o := Observer{report = &report, alloc = allocator}
	observe_into(&o, req)
	if o.refusal == .None {
		total, ok := ds.rank(report.rows[:])
		if ok {
			report.total = total
		} else {
			o.refusal = .Overflow
		}
	}
	if o.refusal != .None {report_destroy(&report, allocator)}
	return report, o.refusal
}

@(private)
observe_into :: proc(o: ^Observer, req: Request) {
	if !valid_base(req.home) || req.home[0] != '/' || !valid_base(req.working_dir) ||
	   !valid_base(req.cwd) || req.cwd[0] != '/' {
		refuse(o, .Base_Path)
		return
	}
	absolute_working, ok := keep_join(o, req.working_dir if req.working_dir[0] == '/' else req.cwd,
		"" if req.working_dir[0] == '/' else req.working_dir)
	if !ok {return}
	home: string
	home, ok = normalize(o, req.home)
	if !ok {return}
	o.report.app_root, ok = keep_join(o, req.home, ".noko/nokoapp")
	if !ok {return}
	app_open: string
	app_open, ok = keep_join(o, home, ".noko/nokoapp")
	if !ok {return}

	// Legacy identity comes first so that no later walk enters it.
	observe_legacy(o, home)
	if ds.selected(req.scope, .User) {scan_root(o, app_open, o.report.app_root)}
	if ds.selected(req.scope, .Project) && o.refusal == .None {
		display: string
		display, ok = keep_join(o, req.working_dir, ".noko")
		if !ok {return}
		open_root: string
		open_root, ok = keep_join(o, absolute_working, ".noko")
		if !ok {return}
		open_root, ok = normalize(o, open_root)
		if !ok {return}
		scan_root(o, open_root, display)
	}
	if o.refusal != .None {return}
	observe_config(o, req, req.home)
	if ds.selected(req.scope, .User) {observe_packages(o, .User, home)}
	if ds.selected(req.scope, .Project) {observe_packages(o, .Project, absolute_working)}
	observe_containers(o, app_open)
	observe_tools(o, req.path_env)
	// No approved version probe or sandbox admission exists.
	note(o, .Bubblewrap, .Unavailable)
	note(o, .Sandbox, .Unavailable)
}
