#+build darwin
package webhost

// The console reads of the loopback host
// (docs/migration/noko-web-console-reads.md). Launch validates the explicit
// grants before bind. A request reads at most one instance row through the
// read-only instances operation. Nothing here writes, locks or launches.

import "core:mem"
import "core:sys/posix"
import "../envlive"
import fp "../flowplan"
import ins "../instances"
import wr "../webreads"

foreign import console_libc "system:c"

@(default_calling_convention = "c")
foreign console_libc {
	@(private, link_name = "acl_get_fd_np")
	wh_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	wh_acl_free :: proc(acl: rawptr) -> i32 ---
}

// One operator assignment of a journal number to an instance.
Console_Run :: struct {
	number:   u64,
	identity: string,
}

// One confirmed read of an ordinary journal under an opened run root. The
// launcher composes it, so this package holds no journal authority.
Receipt_Proc :: #type proc(root: i32, number: u64) -> (receipt: wr.Receipt, ok: bool)

// The explicit launch grants. Strings are borrowed for the serving lifetime.
Console_Config :: struct {
	read_receipt: Receipt_Proc, // required when runs are granted
	sources:      [wr.SOURCE_MAX]string,
	source_count: int,
	runs_root:    string,
	runs:         [wr.RUN_MAX]Console_Run,
	run_count:    int,
}

@(private)
SOURCE_BYTES :: 1024 * 1024

// Darwin reports ENOENT when a descriptor has no extended ACL.
@(private)
no_grants :: proc(fd: i32) -> bool {
	acl := wh_acl_get(fd, 0x100)
	if acl != nil {
		wh_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

// Walk an absolute path without following any link. Returns the parent
// directory and the final component.
@(private)
walk_parent :: proc(path: string, name: ^[256]u8) -> (parent: i32, ok: bool) {
	if !ins.path_ok(path) {return -1, false}
	fd := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {return -1, false}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {continue}
		name^ = {}
		copy(name[:255], path[start:i])
		if i == len(path) {return fd, true}
		next := i32(posix.openat(posix.FD(fd), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		close_fd(fd)
		if next < 0 {return -1, false}
		fd = next
		start = i + 1
	}
	close_fd(fd)
	return -1, false
}

@(private)
private_directory :: proc(fd: i32) -> (posix.stat_t, bool) {
	info: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &info) != .OK {return {}, false}
	mode := u32(transmute(posix._mode_t)info.st_mode)
	ok := mode & 0o170000 == 0o040000 && mode & 0o077 == 0 && u32(info.st_uid) == u32(posix.geteuid()) && no_grants(fd)
	return info, ok
}

@(private)
same_file :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
	       a.st_nlink == b.st_nlink && a.st_uid == b.st_uid &&
	       transmute(posix._mode_t)a.st_mode == transmute(posix._mode_t)b.st_mode
}

// One owner-private regular single-link file in a private directory, on the
// same device as that directory, unchanged across the read.
@(private)
read_source :: proc(path: string, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	name: [256]u8
	parent := walk_parent(path, &name) or_return
	defer close_fd(parent)
	directory := private_directory(parent) or_return
	fd := i32(posix.openat(posix.FD(parent), cstring(&name[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return nil, false}
	defer close_fd(fd)
	before: posix.stat_t
	if posix.fstat(posix.FD(fd), &before) != .OK {return nil, false}
	mode := u32(transmute(posix._mode_t)before.st_mode)
	if mode & 0o170000 != 0o100000 || mode & 0o7077 != 0 || u64(before.st_nlink) != 1 ||
	   u32(before.st_uid) != u32(posix.geteuid()) || before.st_dev != directory.st_dev || !no_grants(fd) {
		return nil, false
	}
	size := i64(before.st_size)
	if size <= 0 || size > SOURCE_BYTES {return nil, false}
	buffer, err := make([]u8, int(size), allocator)
	if err != nil {return nil, false}
	defer if !ok {delete(buffer, allocator)}
	total := 0
	for total < len(buffer) {
		room: int = len(buffer) - total
		got := posix.read(posix.FD(fd), raw_data(buffer[total:]), uint(room))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got <= 0 {return nil, false}
		total += int(got)
	}
	after, named: posix.stat_t
	if posix.fstat(posix.FD(fd), &after) != .OK || !same_file(before, after) {return nil, false}
	if posix.fstatat(posix.FD(parent), cstring(&name[0]), &named, {.SYMLINK_NOFOLLOW}) != .OK || !same_file(before, named) {
		return nil, false
	}
	return buffer, true
}

// Compile without a resolver and copy the public summary before release. The
// admitted subset is the one of instance definitions.
@(private)
load_console_source :: proc(path: string, allocator: mem.Allocator) -> (source: wr.Source, ok: bool) {
	text := read_source(path, allocator) or_return
	defer delete(text, allocator)
	plan, diagnostic := fp.compile(text, nil, allocator)
	defer fp.release(&plan)
	if plan == nil || diagnostic.code != .None {return {}, false}
	if fp.admit(&plan, {roles = {.Compute}}).code != .None {return {}, false}
	summary := fp.summary(&plan) or_return
	source.workflow = wr.id_make(summary.id) or_return
	source.nodes, source.steps, source.edges = summary.nodes, summary.steps, summary.edges
	source.revision, source.instance = summary.revision, summary.instance
	return source, true
}

@(private)
row_pin :: proc(item: ^ins.Instance) -> (pin: wr.Row_Pin, ok: bool) {
	pin.workflow = wr.id_make(ins.text_string(&item.binding.workflow)) or_return
	pin.revision = item.revision
	pin.plan_revision, pin.plan_instance = item.binding.revision, item.binding.instance
	return pin, true
}

// The rows of an instance result hold environment values.
@(private)
release_rows :: proc(result: ^ins.Result) {
	if len(result.items) > 0 {mem.zero_explicit(raw_data(result.items), len(result.items) * size_of(ins.Instance))}
	ins.result_release(result)
}

// Validate every assignment against one instance list, with all journals read
// before and after it. Drift refuses the launch.
@(private)
load_runs :: proc(config: ^Console_Config, store: Store, profile: string, grant: ^wr.Grant, allocator: mem.Allocator) -> bool {
	if store.root == "" || config.runs_root == "" || config.runs_root == store.root {return false}
	if config.read_receipt == nil {return false}
	name: [256]u8
	parent := walk_parent(config.runs_root, &name) or_return
	defer close_fd(parent)
	root := i32(posix.openat(posix.FD(parent), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if root < 0 {return false}
	defer close_fd(root)
	_ = private_directory(root) or_return

	before: [wr.RUN_MAX]wr.Receipt
	for i in 0 ..< config.run_count {
		before[i] = config.read_receipt(root, config.runs[i].number) or_return
	}
	listed := ins.execute({store.root, profile, store.scope}, {verb = .List, all = true}, allocator)
	defer release_rows(&listed)
	if listed.error != .None {return false}
	for i in 0 ..< config.run_count {
		after := config.read_receipt(root, config.runs[i].number) or_return
		if !wr.receipts_agree(before[i], after) {return false}
	}

	for i in 0 ..< config.run_count {
		assigned := config.runs[i]
		run := wr.Run{number = assigned.number, session_revision = before[i].revision, status = before[i].status}
		run.identity = wr.id_make(assigned.identity) or_return
		found := false
		for &item in listed.items {
			if ins.text_string(&item.identity) != assigned.identity {continue}
			run.pin = row_pin(&item) or_return
			found = true
		}
		if !found {return false}
		matched := false
		for k in 0 ..< grant.source_count {
			source := &grant.sources[k]
			if wr.id_string(&source.workflow) != wr.id_string(&run.pin.workflow) {continue}
			matched = run.pin.plan_revision == source.revision && run.pin.plan_instance == source.instance &&
			          before[i].definition == source.revision
		}
		if !matched || !wr.grant_add_run(grant, run) {return false}
	}
	return true
}

// Load and validate the grants into grant. Without a source nothing is read and
// the grant stays empty. A refusal leaves no usable grant.
@(private)
console_load :: proc(config: Console_Config, store: Store, profile: string, grant: ^wr.Grant, allocator: mem.Allocator) -> bool {
	wanted := config
	grant^ = {}
	if wanted.source_count < 0 || wanted.source_count > wr.SOURCE_MAX || wanted.run_count < 0 || wanted.run_count > wr.RUN_MAX {
		return false
	}
	if wanted.source_count == 0 {return wanted.run_count == 0 && wanted.runs_root == ""}
	for i in 0 ..< wanted.source_count {
		source := load_console_source(wanted.sources[i], allocator) or_return
		wr.grant_add_source(grant, source) or_return
	}
	grant.instances = store.root != ""
	if wanted.run_count == 0 {return wanted.runs_root == ""}
	return load_runs(&wanted, store, profile, grant, allocator)
}

// One current read of one row. Values are wiped before return.
@(private)
observe_instance :: proc(store: Store, profile, identity: string, names: bool, seen: ^wr.Observed, allocator: mem.Allocator) {
	seen^ = {state = .Failed}
	shown := ins.execute({store.root, profile, store.scope}, {verb = .Show, identity = identity}, allocator)
	defer release_rows(&shown)
	if shown.error == .Not_Found {
		seen.state = .Missing
		return
	}
	if shown.error != .None || len(shown.items) != 1 {return}
	item := &shown.items[0]
	if ins.text_string(&item.identity) != identity {return}
	pin, ok := row_pin(item)
	if !ok {return}
	if names {
		at := 0
		for {
			entry, more := ins.env_next(&item.env, &at)
			if !more {break}
			if !envlive.names_add(&seen.names, entry.name) {return}
		}
	}
	seen.row, seen.state = pin, .Found
}

// Decide and encode one completed console request into buf.
@(private)
console_answer :: proc(
	grant: ^wr.Grant,
	store: Store,
	profile: string,
	op: ^wr.Operands,
	decision: wr.Gate,
	buf: []u8,
	allocator: mem.Allocator,
) -> (body: string, status: int) {
	answered: wr.Answer
	switch decision {
	case .Pass: answered.code = .Unavailable
	case .Invalid: answered.code = .Invalid_Request
	case .Conflict: answered.code = .Conflict
	case .Proceed:
		seen: wr.Observed
		if identity, read := wr.need(grant, op); read {
			observe_instance(store, profile, wr.id_string(&identity), op.route == .Environment, &seen, allocator)
		}
		answered = wr.answer(grant, op, &seen)
	}
	return wr.encode(grant, profile, op, &answered, buf)
}
