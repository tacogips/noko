#+build darwin
package runhome

// Reservation and inspection of run folders. A run owns runs/<N> only when its
// own mkdirat created it. No folder is ever renamed, deleted or repaired here.

import approot "../approot"
import "core:mem"
import "core:slice"
import "core:sys/posix"
@(require) import "core:time"

Reason :: enum u8 {
	None,
	No_Home,
	Unsafe,
	IO,
	Full,
	Contended,
	Too_Many,
}

// why names the refused folder for Unsafe and IO.
Failure :: struct {
	reason: Reason,
	why:    approot.Refusal,
}

MAX_RACES :: 1024
MAX_LISTED :: 65536

@(private)
DIRECTORY_FLAGS :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC}

@(private)
open_runs :: proc(home: string, create: bool) -> (fd: posix.FD, present: bool, failure: Failure) {
	raw, status, why := approot.open_explained(home, .Runs, create)
	switch status {
	case .Ready: return posix.FD(raw), true, {}
	case .Absent: return -1, false, {reason = create ? .IO : .None}
	case .No_Home: return -1, false, {reason = .No_Home}
	case .Unsafe: return -1, false, {reason = .Unsafe, why = why}
	case .IO: return -1, false, {reason = .IO, why = why}
	}
	return -1, false, {reason = .IO}
}

// Calls visit for every name in the directory, through a fresh descriptor.
// False on any read error or when visit stops.
@(private)
each_name :: proc(dir: posix.FD, data: rawptr, visit: proc(data: rawptr, name: string) -> bool) -> bool {
	again := posix.openat(dir, ".", DIRECTORY_FLAGS)
	if again < 0 {return false}
	stream := posix.fdopendir(again)
	if stream == nil {
		posix.close(again)
		return false
	}
	defer posix.closedir(stream)
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		if item == nil {return posix.errno() == .NONE}
		name := string(cstring(raw_data(item.d_name[:])))
		if name == "." || name == ".." {continue}
		if !visit(data, name) {return false}
	}
}

@(private)
name_c :: proc "contextless" (buf: ^[MAX_NAME + 1]u8, n: u64) -> cstring {
	digits: [MAX_NAME]u8
	text := number_text(n, &digits)
	copy(buf[:], text)
	buf[len(text)] = 0
	return cstring(&buf[0])
}

// The new folder of a number that this call made. Restores the mode that the
// umask may have narrowed before it is opened.
@(private)
settle_new :: proc(runs: posix.FD, name: cstring) -> Reason {
	mode := transmute(posix.mode_t)u16(0o700)
	if posix.fchmodat(runs, name, mode, {.SYMLINK_NOFOLLOW}) != .OK {return .IO}
	dir := posix.openat(runs, name, DIRECTORY_FLAGS)
	if dir < 0 {return .IO}
	defer posix.close(dir)
	if posix.fchmod(dir, mode) != .OK {return .IO}
	st: posix.stat_t
	if posix.fstat(dir, &st) != .OK {return .IO}
	if u32(transmute(posix._mode_t)st.st_mode) & 0o7777 != 0o700 || st.st_uid != posix.geteuid() {return .Unsafe}
	if posix.fsync(dir) != .OK || posix.fsync(runs) != .OK {return .IO}
	return .None
}

// The next free number, with its folder. A crash after mkdirat leaves the
// number taken.
reserve :: proc(home: string) -> (n: u64, failure: Failure) {
	runs, present, opened := open_runs(home, true)
	if !present {return 0, opened}
	defer posix.close(runs)
	for _ in 0 ..< MAX_RACES {
		f: Fold
		if !each_name(runs, &f, proc(data: rawptr, name: string) -> bool {
			fold((^Fold)(data), name)
			return true
		}) {
			return 0, {reason = .IO}
		}
		chosen, more := next(f)
		if !more {return 0, {reason = .Full}}
		when MUTANT == "share_number" {
			// Widens the window between the scan and mkdirat so that the race
			// is certain, instead of depending on the machine.
			time.sleep(200 * time.Millisecond)
		}
		name_buf: [MAX_NAME + 1]u8
		name := name_c(&name_buf, chosen)
		if posix.mkdirat(runs, name, transmute(posix.mode_t)u16(0o700)) != .OK {
			if posix.errno() != .EEXIST {return 0, {reason = .IO}}
			when MUTANT == "share_number" {
				return chosen, {}
			}
			continue
		}
		if reason := settle_new(runs, name); reason != .None {return 0, {reason = reason}}
		return chosen, {}
	}
	return 0, {reason = .Contended}
}

@(private)
Listing :: struct {
	list:     [dynamic]u64,
	too_many: bool,
	failed:   bool,
}

// Every run number, newest first, in storage of exactly that length. An absent
// runs folder is an empty list. The caller deletes list with a. Without memory
// there is no list and the reason is IO.
numbers :: proc(home: string, a: mem.Allocator) -> (list: []u64, failure: Failure) {
	runs, present, opened := open_runs(home, false)
	if !present {return nil, opened}
	defer posix.close(runs)
	found, made := make([dynamic]u64, a)
	if made != nil {return nil, {reason = .IO}}
	out := Listing{list = found}
	// The array grows while it is collected; only the exact copy leaves.
	defer delete(out.list)
	ok := each_name(runs, &out, proc(data: rawptr, name: string) -> bool {
		out := (^Listing)(data)
		n, is_number := number_of(name)
		if !is_number {return true}
		if len(out.list) >= MAX_LISTED {
			out.too_many = true
			return false
		}
		if _, err := append(&out.list, n); err != nil {
			out.failed = true
			return false
		}
		return true
	})
	if !ok {return nil, {reason = out.too_many ? .Too_Many : .IO}}
	slice.reverse_sort(out.list[:])
	when MUTANT == "hide_unrecorded" {
		kept := 0
		for n in out.list {
			facts, f := inspect(home, n)
			if f.reason == .None && facts.journal {
				out.list[kept] = n
				kept += 1
			}
		}
		resize(&out.list, kept)
	}
	if len(out.list) == 0 {return nil, {}}
	exact, err := make([]u64, len(out.list), a)
	if err != nil {return nil, {reason = .IO}}
	copy(exact, out.list[:])
	return exact, {}
}

// The path of one run root, borrowed from buf. Text only.
root :: proc(home: string, n: u64, buf: []u8) -> (path: string, ok: bool) {
	base_buf: [approot.MAX_PATH]u8
	base := approot.locate(home, .Runs, base_buf[:]) or_return
	digits: [MAX_NAME]u8
	text := number_text(n, &digits)
	size := len(base) + 1 + len(text)
	if n == 0 || size > len(buf) {return "", false}
	copy(buf, base)
	buf[len(base)] = '/'
	copy(buf[len(base) + 1:], text)
	return string(buf[:size]), true
}

Facts :: struct {
	present:    bool, // any entry named <N>, of any kind
	private:    bool, // every entry found on the walk is safe
	inside:     bool, // the unsafe entry is below <N>, not <N> itself
	cause:      approot.Cause, // None exactly when private or not present
	journal:    bool, // only ever true when private
	snapshot:   [512]u8,
	snapshot_n: int, // zero when absent or oversized
}

@(private)
Kind :: enum u8 {
	Folder,
	Journal,
}

@(private)
Entry :: enum u8 {
	Absent,
	Safe,
	Unsafe,
	Failed,
}

// The type, mode and owner that runstore requires of its own entries.
@(private)
judge :: proc(parent: posix.FD, name: cstring, kind: Kind) -> (entry: Entry, cause: approot.Cause) {
	st: posix.stat_t
	if posix.fstatat(parent, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return posix.errno() == .ENOENT ? .Absent : .Failed, .None
	}
	wanted := u32(0o700) if kind == .Folder else u32(0o600)
	right_type := posix.S_ISDIR(st.st_mode) if kind == .Folder else posix.S_ISREG(st.st_mode)
	switch {
	case !right_type: return .Unsafe, .Not_Directory
	case st.st_uid != posix.geteuid(): return .Unsafe, .Owner
	case u32(transmute(posix._mode_t)st.st_mode) & 0o7777 != wanted: return .Unsafe, .Mode
	}
	return .Safe, .None
}

@(private)
hex_name :: proc "contextless" (buf: ^[2 + 16 + 1]u8, host: bool, n: u64) -> cstring {
	digits := "0123456789abcdef"
	at := 0
	if host {
		buf[0], buf[1] = 'h', '-'
		at = 2
	}
	for i in 0 ..< 16 {
		buf[at + 15 - i] = digits[int((n >> uint(4 * i)) & 15)]
	}
	buf[at + 16] = 0
	return cstring(&buf[0])
}

// The pinned snapshot token of a catalog run, read without following a link.
// The caller checks and decodes it.
@(private)
read_snapshot :: proc(run: posix.FD, n: u64, facts: ^Facts) {
	name_buf: [2 + 16 + 1]u8
	host := posix.openat(run, hex_name(&name_buf, true, n), DIRECTORY_FLAGS)
	if host < 0 {return}
	defer posix.close(host)
	fd := posix.openat(host, "snapshot", {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > len(facts.snapshot) {return}
	used := 0
	for used < int(st.st_size) {
		got := posix.read(fd, raw_data(facts.snapshot[used:]), uint(int(st.st_size) - used))
		if got <= 0 {return}
		used += int(got)
	}
	facts.snapshot_n = used
}

// What is in runs/<N>. Opens nothing for writing and follows no link. An unsafe
// entry stops the walk without entering it.
inspect :: proc(home: string, n: u64) -> (facts: Facts, failure: Failure) {
	runs, present, opened := open_runs(home, false)
	if !present {return facts, opened}
	defer posix.close(runs)
	name_buf: [MAX_NAME + 1]u8
	name := name_c(&name_buf, n)
	entry, cause := judge(runs, name, .Folder)
	switch entry {
	case .Absent: return facts, {}
	case .Failed: return facts, {reason = .IO}
	case .Unsafe:
		facts.present, facts.cause = true, cause
		return facts, {}
	case .Safe:
	}
	facts.present = true
	run := posix.openat(runs, name, DIRECTORY_FLAGS)
	if run < 0 {return facts, {reason = .IO}}
	defer posix.close(run)

	unsafe_inside :: proc(facts: ^Facts, cause: approot.Cause) {
		facts.private, facts.inside, facts.cause = false, true, cause
	}
	hex_buf: [2 + 16 + 1]u8
	hex := hex_name(&hex_buf, false, n)
	entry, cause = judge(run, hex, .Folder)
	switch entry {
	case .Failed: return facts, {reason = .IO}
	case .Unsafe:
		unsafe_inside(&facts, cause)
		return facts, {}
	case .Absent:
		facts.private = true
	case .Safe:
		store := posix.openat(run, hex, DIRECTORY_FLAGS)
		if store < 0 {return facts, {reason = .IO}}
		defer posix.close(store)
		entry, cause = judge(store, "journal", .Journal)
		switch entry {
		case .Failed: return facts, {reason = .IO}
		case .Unsafe:
			unsafe_inside(&facts, cause)
			return facts, {}
		case .Absent:
			facts.private = true
		case .Safe:
			facts.private, facts.journal = true, true
		}
	}
	read_snapshot(run, n, &facts)
	return facts, {}
}
