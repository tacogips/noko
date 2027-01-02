#+build darwin
package cache

import "core:c"
import "core:sys/posix"

@(private)
COPY_LIMIT :: 256 * 1024 * 1024
@(private)
AT_REMOVEDIR :: i32(0x80)

@(private)
Probe_File :: struct {
	recorded: bool,
	identity: Identity,
}

@(private)
Probe_Slot :: enum { Main, Wal, Shm }

@(private)
Probe_Stage :: struct {
	parent, target: posix.FD,
	name, root, database, journal: cstring,
	names: [Probe_Slot]cstring,
	files: [Probe_Slot]Probe_File,
	identity: Identity,
}

@(private)
private_probe_file :: proc(info: File_Info) -> bool {
	return regular_owned(info) && info.mode == 0o100600
}

@(private)
create_probe_file :: proc(dir: posix.FD, name: cstring) -> posix.FD {
	return posix.openat(dir, name, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, permissions(0o600))
}

@(private)
record_probe_file :: proc(fd: posix.FD, slot: ^Probe_File) -> Error {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return .Io
	}
	info := info_of(st)
	if !private_probe_file(info) {
		return .Io
	}
	slot^ = {true, info.identity}
	return .None
}

@(private)
reserve_probe_file :: proc(dir: posix.FD, name: cstring, slot: ^Probe_File) -> Error {
	fd := create_probe_file(dir, name)
	if fd < 0 {
		return .Io
	}
	result := record_probe_file(fd, slot)
	if posix.close(fd) != .OK && result == .None {
		result = .Io
	}
	return result
}

// Both descriptors are released once, and the first failure is the result.
@(private)
copy_file :: proc(source_dir: posix.FD, target_dir: posix.FD, name: cstring, slot: ^Probe_File, budget: ^i64, probe: ^Probe) -> Error {
	buffer := make([]u8, 65536)
	if len(buffer) != 65536 {
		return .Io
	}
	input := posix.openat(source_dir, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if input < 0 {
		return .Foreign_Database
	}
	output := create_probe_file(target_dir, name)
	if output < 0 {
		_ = release(input, probe, .Copy_Source)
		return .Io
	}
	result := record_probe_file(output, slot)
	if result == .None {
		result = copy_bytes(input, output, buffer, budget)
	}
	if !release(output, probe, .Copy_Target) && result == .None {
		result = .Io
	}
	if !release(input, probe, .Copy_Source) && result == .None {
		result = .Io
	}
	return result
}

@(private)
copy_bytes :: proc(input, output: posix.FD, buffer: []u8, budget: ^i64) -> Error {
	for {
		n := int(posix.read(input, raw_data(buffer), c.size_t(len(buffer))))
		if n < 0 {
			return .Io
		}
		if n == 0 {
			return .None
		}
		budget^ -= i64(n)
		if budget^ < 0 {
			return .Foreign_Database
		}
		done := 0
		for done < n {
			remaining: int = n - done
			written := int(posix.write(output, raw_data(buffer[done:]), c.size_t(remaining)))
			if written <= 0 {
				return .Io
			}
			done += written
		}
	}
}

@(private)
private_probe_dir :: proc(info: File_Info) -> bool {
	return info.owned && info.mode == 0o040700
}

@(private)
probe_name_bound :: proc(stage: ^Probe_Stage) -> bool {
	named, err := inspect_cname(stage.parent, stage.name)
	return err == .None && private_probe_dir(named) && named.identity == stage.identity
}

@(private)
probe_dir_bound :: proc(stage: ^Probe_Stage) -> bool {
	st: posix.stat_t
	if posix.fstat(stage.target, &st) != .OK {
		return false
	}
	held := info_of(st)
	return private_probe_dir(held) && held.identity == stage.identity && probe_name_bound(stage)
}

@(private)
matches_probe_file :: proc(file: Probe_File, info: File_Info) -> bool {
	return file.recorded && private_probe_file(info) && file.identity == info.identity
}

@(private)
verify_probe_stage :: proc(stage: ^Probe_Stage, allow_missing_sides: bool) -> Error {
	st: posix.stat_t
	if !probe_dir_bound(stage) || posix.lstat(stage.root, &st) != .OK {
		return .Io
	}
	root := info_of(st)
	if !private_probe_dir(root) || root.identity != stage.identity {
		return .Io
	}
	if posix.lstat(stage.database, &st) != .OK || !matches_probe_file(stage.files[.Main], info_of(st)) {
		return .Io
	}
	for slot in ([]Probe_Slot{.Wal, .Shm}) {
		now, err := inspect_cname(stage.target, stage.names[slot])
		if err != .None {
			return .Io
		}
		if !now.exists && allow_missing_sides {
			continue
		}
		if !matches_probe_file(stage.files[slot], now) {
			return .Io
		}
	}
	journal, err := inspect_cname(stage.target, stage.journal)
	return .Io if err != .None || journal.exists else .None
}

@(private)
inspect_probe_db :: proc(stage: ^Probe_Stage, db: rawptr) -> Error {
	verify_probe_stage(stage, true) or_return
	_, err := inspect_layout(db)
	return err
}

@(private)
inspect_probe :: proc(stage: ^Probe_Stage, has_wal: bool, probe: ^Probe) -> Error {
	budget := i64(COPY_LIMIT)
	copy_file(stage.parent, stage.target, stage.names[.Main], &stage.files[.Main], &budget, probe) or_return
	if has_wal {
		copy_file(stage.parent, stage.target, stage.names[.Wal], &stage.files[.Wal], &budget, probe) or_return
	} else {
		reserve_probe_file(stage.target, stage.names[.Wal], &stage.files[.Wal]) or_return
	}
	reserve_probe_file(stage.target, stage.names[.Shm], &stage.files[.Shm]) or_return
	when CACHE_FAULTS {
		probe_step(probe, .Before_Handoff, string(stage.name))
	}
	verify_probe_stage(stage, false) or_return
	db := open_db(string(stage.database), OPEN_READWRITE | OPEN_NOFOLLOW) or_return
	result := inspect_probe_db(stage, db)
	if sqlite3_close(db) != SQLITE_OK && result == .None {
		result = .Io
	}
	return result
}

@(private)
release_probe_file :: proc(target: posix.FD, name: cstring, file: Probe_File) -> Error {
	if !file.recorded {
		return .None
	}
	now, err := inspect_cname(target, name)
	if err != .None {
		return .Io
	}
	if !now.exists {
		return .None
	}
	if !matches_probe_file(file, now) || unlinkat(i32(target), name, 0) != 0 {
		return .Io
	}
	return .None
}

// Inspect a WAL database on an owned copy so the live files stay untouched.
@(private)
probe_copy :: proc(dir: posix.FD, full, leaf: string, has_wal: bool, probe: ^Probe) -> Error {
	name := random_name(".probe-")
	// Keep the syscall names available through cleanup even if allocation fails.
	stage_name: [32]u8
	root_path, db_path: [PATH_BYTES]u8
	main, wal, shm, journal: [256]u8
	if len(name) <= len(".probe-") || len(name) >= len(stage_name) ||
	   len(leaf) + len("-journal") >= len(main) ||
	   len(full) + len(name) + len(leaf) + 2 >= len(db_path) {
		return .Io
	}
	copy(stage_name[:], name)
	end := copy(root_path[:], full)
	root_path[end] = '/'
	root_len := end + 1 + copy(root_path[end + 1:], name)
	copy(db_path[:], root_path[:root_len])
	db_path[root_len] = '/'
	copy(db_path[root_len + 1:], leaf)
	copy(main[:], leaf)
	copy(wal[:], leaf)
	copy(wal[len(leaf):], "-wal")
	copy(shm[:], leaf)
	copy(shm[len(leaf):], "-shm")
	copy(journal[:], leaf)
	copy(journal[len(leaf):], "-journal")
	stage := Probe_Stage {
		parent = dir,
		name = cstring(&stage_name[0]),
		root = cstring(&root_path[0]),
		database = cstring(&db_path[0]),
		journal = cstring(&journal[0]),
		names = {
			.Main = cstring(&main[0]),
			.Wal = cstring(&wal[0]),
			.Shm = cstring(&shm[0]),
		},
	}
	if posix.mkdirat(dir, stage.name, permissions(0o700)) != .OK {
		return .Io
	}
	made, err := inspect_cname(dir, stage.name)
	if err != .None || !private_probe_dir(made) {
		return .Io
	}
	stage.identity = made.identity
	stage.target = posix.openat(dir, stage.name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if stage.target < 0 {
		if probe_name_bound(&stage) {
			// The open failure takes precedence over a removal failure.
			_ = unlinkat(i32(dir), stage.name, AT_REMOVEDIR)
		}
		return .Io
	}
	if !probe_dir_bound(&stage) {
		_ = posix.close(stage.target)
		return .Io
	}
	when CACHE_FAULTS {
		probe_step(probe, .After_Pin, name)
	}
	result := inspect_probe(&stage, has_wal, probe)
	when CACHE_FAULTS {
		probe_step(probe, .Before_Cleanup, name)
	}
	for file, slot in stage.files {
		cleaned := release_probe_file(stage.target, stage.names[slot], file)
		if result == .None {
			result = cleaned
		}
	}
	if (!probe_dir_bound(&stage) || unlinkat(i32(dir), stage.name, AT_REMOVEDIR) != 0) && result == .None {
		result = .Io
	}
	if posix.close(stage.target) != .OK && result == .None {
		result = .Io
	}
	return result
}
