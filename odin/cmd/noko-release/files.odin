package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"

// How long a version command may run.
VERSION_TIMEOUT :: 10 * time.Second
MAX_VERSION_OUTPUT :: 256

Fault :: enum u8 {
	None,
	Read,
	Write,
	Exists,
	Too_Large,
	Out_Of_Memory,
	Version_Run,
}

Outcome :: enum u8 {
	Written,
	Unchanged,
}

fault_name :: proc(f: Fault) -> string {
	switch f {
	case .None: return "none"
	case .Read: return "read"
	case .Write: return "write"
	case .Exists: return "exists"
	case .Too_Large: return "too_large"
	case .Out_Of_Memory: return "out_of_memory"
	case .Version_Run: return "version_run"
	}
	return "unknown"
}

join_path :: proc(parts: []string, allocator: mem.Allocator) -> (string, Fault) {
	out, err := strings.concatenate(parts, allocator)
	if err != nil {
		return "", .Out_Of_Memory
	}
	return out, .None
}

// A whole regular file of at most `limit` bytes. A link as the last name is
// refused, and so is a file that changes size while it is read. The result
// lives in `allocator`.
read_bounded :: proc(path: string, limit: int, executable: bool, allocator: mem.Allocator) -> ([]u8, Fault) {
	before, before_err := os.lstat(path, allocator)
	if before_err != nil || before.type != .Regular {
		return nil, .Read
	}
	file, open_err := os.open(path, {.Read, .Non_Blocking})
	if open_err != nil {
		return nil, .Read
	}
	defer os.close(file)
	info, info_err := os.fstat(file, allocator)
	// The same file that lstat saw, so a link put there in between is refused.
	if info_err != nil || info.type != .Regular || info.inode != before.inode || info.device != before.device {
		return nil, .Read
	}
	if executable && .Execute_User not_in info.mode {
		return nil, .Read
	}
	if info.size < 0 || info.size > i64(limit) {
		return nil, .Too_Large
	}
	size := int(info.size)
	// One byte more than the size shows growth.
	data, make_err := make([]u8, size + 1, allocator)
	if make_err != nil {
		return nil, .Out_Of_Memory
	}
	got := 0
	for got < len(data) {
		n, err := os.read(file, data[got:])
		got += n
		if err == .EOF {
			break
		}
		if err != nil || n <= 0 {
			return nil, .Read
		}
	}
	if got != size {
		return nil, .Read
	}
	return data[:size], .None
}

// Whether the regular file at `path` holds exactly `data`.
@(private)
holds :: proc(path: string, data: []u8, allocator: mem.Allocator) -> bool {
	old, fault := read_bounded(path, len(data), false, allocator)
	return fault == .None && string(old) == string(data)
}

// Writes a new private file completely, syncs and closes it. The caller removes
// the name in every case.
@(private)
write_new :: proc(path: string, data: []u8) -> bool {
	file, open_err := os.open(path, {.Write, .Create, .Excl}, {.Read_User, .Write_User, .Read_Group, .Read_Other})
	if open_err != nil {
		return false
	}
	written := true
	for at := 0; at < len(data); {
		n, err := os.write(file, data[at:])
		if err != nil || n <= 0 {
			written = false
			break
		}
		at += n
	}
	if written && os.sync(file) != nil {
		written = false
	}
	if os.close(file) != nil {
		written = false
	}
	return written
}

// Puts `data` at dir/name in one step. Without `replace` an existing file is
// never changed: equal bytes are `Unchanged`, others are `Exists`.
publish :: proc(dir, name: string, data: []u8, replace: bool, allocator: mem.Allocator) -> (Outcome, Fault) {
	final, final_fault := join_path({dir, "/", name}, allocator)
	if final_fault != .None {
		return .Written, final_fault
	}
	if replace && holds(final, data, allocator) {
		return .Unchanged, .None
	}
	temporary := fmt.aprintf("%s/.%s.%d.tmp", dir, name, os.get_pid(), allocator = allocator)
	// A temporary that exists is not ours: leave it alone.
	if os.exists(temporary) {
		return .Written, .Write
	}
	defer os.remove(temporary)
	if !write_new(temporary, data) {
		return .Written, .Write
	}
	if replace {
		if os.rename(temporary, final) != nil {
			return .Written, .Write
		}
		return .Written, .None
	}
	// link cannot overwrite, unlike rename.
	link_err := os.link(temporary, final)
	if link_err == nil {
		return .Written, .None
	}
	if link_err != os.General_Error.Exist {
		return .Written, .Write
	}
	if holds(final, data, allocator) {
		return .Unchanged, .None
	}
	return .Written, .Exists
}

// Starts `program command` with only LC_ALL=C and requires a normal exit 0 and
// exactly `expected` on standard output within VERSION_TIMEOUT. The output goes
// to a private file in `dir`, which is removed again.
run_version :: proc(program, command, expected, dir: string, allocator: mem.Allocator) -> Fault {
	probe := fmt.aprintf("%s/.probe.%d", dir, os.get_pid(), allocator = allocator)
	output, open_err := os.open(probe, {.Read, .Write, .Create, .Excl}, {.Read_User, .Write_User})
	if open_err != nil {
		return .Write
	}
	defer {
		os.close(output)
		os.remove(probe)
	}
	// A nil environment would inherit ours, so it is given in full.
	environment := []string{"LC_ALL=C"}
	argv := []string{program, command}
	process, start_err := os.process_start({command = argv, env = environment, stdout = output})
	if start_err != nil {
		return .Version_Run
	}
	state, wait_err := os.process_wait(process, VERSION_TIMEOUT)
	if wait_err != nil {
		// Kill, then wait again to reap. The second wait is bounded too.
		_ = os.process_kill(process)
		_, _ = os.process_wait(process, VERSION_TIMEOUT)
		return .Version_Run
	}
	if !state.exited || !state.success {
		return .Version_Run
	}
	buffer: [MAX_VERSION_OUTPUT + 1]u8
	got, read_err := os.read_at(output, buffer[:], 0)
	if (read_err != nil && read_err != .EOF) || got < 0 || got > MAX_VERSION_OUTPUT {
		return .Version_Run
	}
	return string(buffer[:got]) == expected ? .None : .Version_Run
}
