#+build darwin
package quotalocal

import "core:mem"
import "core:sync"
import "core:sys/posix"
import q "../../agentquota"
import lc "../../localconfig"
import qq ".."

foreign import libc "system:c"
foreign libc {
	@(private, link_name = "getentropy")
	epoch_entropy :: proc "c" (output: rawptr, size: uint) -> i32 ---
}

@(private)
epoch_mutex: sync.Mutex
@(private)
last_epoch: u64

@(private)
next_epoch :: proc() -> (u64, q.Code) {
	sync.mutex_lock(&epoch_mutex)
	defer sync.mutex_unlock(&epoch_mutex)
	if last_epoch == 0 {
		seed: u64
		if epoch_entropy(&seed, size_of(seed)) != 0 {return 0, .Temporary}
		// Namespace a process's sequence independently of previous launches.
		last_epoch = seed & u64(max(i64))
	}
	if last_epoch == max(u64) {return 0, .Exhausted}
	last_epoch += 1
	return last_epoch, .Ok
}

@(private)
options_valid :: proc(options: Open_Options) -> bool {
	if !lc.valid_root(options.profile_dir) {return false}
	switch options.mode {
	case .Invalid: return false
	case .CLI: return options.audience == "local"
	case .Serve:
		_, ok := lc.profile_name(options.audience)
		return ok
	}
	return false
}

@(private)
receive :: proc(table: ^Table, options: Open_Options) -> q.Code {
	if options.fd < 3 {return .Denied}
	for reserved in options.reserved_fds {
		// The descriptor named by another role is still owned by that role.
		if reserved == options.fd {return .Denied}
	}
	fd := posix.FD(options.fd)
	flags := posix.fcntl(fd, .GETFD)
	if flags < 0 {
		if posix.errno() == .EBADF {return .Denied}
		return close_fd(fd, .Temporary)
	}
	if posix.fcntl(fd, .SETFD, flags | posix.FD_CLOEXEC) < 0 {
		return close_fd(fd, .Temporary)
	}
	if table == nil || table.epoch != 0 || !options_valid(options) {
		return close_fd(fd, .Denied)
	}
	buffer: [FRAME_LIMIT + 1]u8
	defer mem.zero_explicit(&buffer, size_of(buffer))
	n, read := read_frame(fd, options.reserved_fds, &buffer, options.attempt)
	if code := close_fd(fd, read); code != .Ok {return code}
	return parse_frame(string(buffer[:n]), table, options)
}

@(private)
discard_table :: proc(table: ^Table) -> q.Code {
	result := drop_pin(&table.root_pin)
	for i in 0 ..< table.count {
		for &pin in table.rows[i].pins {
			if code := drop_pin(&pin); code != .Ok {result = code}
		}
	}
	mem.zero_explicit(table, size_of(Table))
	return result
}

@(private)
startup_time :: proc(table: ^Table, attempt: Attempt) -> q.Code {
	if attempt.check != nil {
		if code := attempt.check(attempt.ctx); code != .Ok {return code}
	}
	now, ok := monotonic_ms()
	if !ok {return .Clock_Error}
	for i in 0 ..< table.count {
		if now >= table.rows[i].expiry_ms {return .Expired_Grant}
	}
	if attempt.deadline_ms != 0 && now >= attempt.deadline_ms {return .Timeout}
	return .Ok
}

@(private)
check_startup_catalog :: proc(raw: rawptr, current: ^lc.Catalog) {
	check := (^Startup_Check)(raw)
	table := check.table
	check.code = .Denied
	if current.revision < 0 || u64(current.revision) != table.revision {return}
	for i in 0 ..< table.count {
		row := &table.rows[i]
		if !catalog_member(current, row) {return}
	}
	check.code = .Ok
}

@(private)
Startup_Check :: struct {
	table: ^Table,
	code: q.Code,
}

@(private)
catalog_member :: proc(current: ^lc.Catalog, row: ^Row) -> bool {
	i, found := lc.catalog_find(current, qq.profile_name(&row.selector))
	return found && current.members[i].generation == row.generation
}

@(private)
catalog_code :: proc(observed: lc.Catalog_Visit) -> q.Code {
	switch observed {
	case .Invalid: return .Invalid
	case .Observed: return .Ok
	case .Replaced: return .Denied
	case .Busy: return .Busy
	case .IO: return .Temporary
	case .Out_Of_Memory: return .Out_Of_Memory
	case .Close_Failed: return .Cleanup_Failed
	}
	return .Invalid
}

@(private)
PATH_KINDS :: [3]Path_Kind{.Executable, .Private_Dir, .Private_Dir}

@(private)
open_table :: proc(table: ^Table, options: Open_Options) -> q.Code {
	if code := startup_time(table, options.attempt); code != .Ok {return code}
	root := path_text(&table.root)
	pin, walked := walk(root, .Private_Dir)
	if walked != .Ok {return walked}
	table.root_pin = pin
	check := Startup_Check{table = table}
	observed := lc.catalog_observe_locked(root, pin.fd, check_startup_catalog, &check)
	if observed != .Observed {return catalog_code(observed)}
	if check.code != .Ok {return check.code}

	for i in 0 ..< table.count {
		row := &table.rows[i]
		for kind, j in PATH_KINDS {
			if code := startup_time(table, options.attempt); code != .Ok {return code}
			held, pinned := walk(path_text(&row.paths[j]), kind)
			if pinned != .Ok {return pinned}
			row.pins[j] = held
		}
		for j in 0 ..< i {
			other := &table.rows[j]
			if (row.account == other.account) != (row.pins[2].id == other.pins[2].id) {
				return .Denied
			}
		}
	}
	observed = lc.catalog_observe_locked(root, pin.fd, check_startup_catalog, &check)
	if observed != .Observed {return catalog_code(observed)}
	if check.code != .Ok {return check.code}
	if code := startup_time(table, options.attempt); code != .Ok {return code}

	epoch, reserved := next_epoch()
	if reserved != .Ok {return reserved}
	if code := qq.init(&table.owner, epoch, system_clock()); code != .Ok {return code}
	table.epoch, table.mode = epoch, options.mode
	return .Ok
}

// open requires fresh storage. On failure the caller owns no table resources.
open :: proc(table: ^Table, options: Open_Options, allocator := context.allocator) -> q.Code {
	fresh := table != nil && table.epoch == 0
	code := receive(table, options)
	if code == .Ok {
		context.allocator = allocator
		code = open_table(table, options)
	}
	if code != .Ok && fresh {
		if cleanup := discard_table(table); cleanup != .Ok {return cleanup}
	}
	return code
}

// The adapter must stop admission and join all entered callers before close.
close :: proc(table: ^Table) -> q.Code {
	if table == nil {return .Invalid}
	if table.epoch != 0 {
		stop(table)
		qq.drain(&table.owner)
	}
	return discard_table(table)
}
