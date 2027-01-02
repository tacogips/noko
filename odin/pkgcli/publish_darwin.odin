#+build darwin
// One destination write: pinned parent, cooperating writer lock, exclusive
// private staging, rechecked evidence and an atomic rename. Every commit goes
// through view.decide_publish.
package pkgcli

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import view "../pkgview"

@(private)
LOCK_EXCLUSIVE_NONBLOCKING :: 2 | 4

@(private)
Target :: struct {
	parent: i32, // -1 when a check finds no parent folder
	leaf:   string,
}

@(private)
private_dir_mode :: proc() -> posix.mode_t {
	return transmute(posix.mode_t)u16(0o700)
}

// Open an absolute directory, creating missing components with mode 0700.
// Existing permissions are never changed.
@(private)
make_dirs :: proc(path: string) -> (fd: i32, ok: bool) {
	cur := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if cur < 0 {return -1, false}
	rest := path[1:]
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		if part == "" {continue}
		next := open_dir_at(cur, part)
		if next < 0 && c_errno()^ == ENOENT {
			posix.mkdirat(posix.FD(cur), cstr(part), private_dir_mode())
			next = open_dir_at(cur, part)
		}
		close_fd(cur)
		if next < 0 {return -1, false}
		cur = next
	}
	return cur, true
}

@(private)
safe_parent :: proc(m: Meta) -> bool {
	trusted := m.uid == 0 || m.uid == u32(posix.geteuid())
	return trusted && (m.mode & 0o022 == 0 || m.mode & 0o1000 != 0)
}

// Pin the parent folder of an absolute file path and take the writer lock. The
// lock is released when the descriptor closes.
@(private)
open_target :: proc(path: string, create: bool) -> (t: Target, err: string) {
	t.parent = -1
	slash := strings.last_index_byte(path, '/')
	if slash < 0 {return t, "unsafe destination"}
	t.leaf = path[slash + 1:]
	if t.leaf == "" || t.leaf == "." || t.leaf == ".." {return t, "unsafe destination"}
	folder := path[:max(slash, 1)]
	fd, found := open_dir(folder)
	if found == .Failed {return t, "unsafe destination parent"}
	if found == .Absent {
		if !create {return t, ""}
		made: bool
		fd, made = make_dirs(folder)
		if !made {return t, "cannot create destination folder"}
	}
	t.parent = fd
	m, ok := fd_meta(fd)
	if !ok || !safe_parent(m) {return t, "unsafe destination parent"}
	if c_flock(fd, LOCK_EXCLUSIVE_NONBLOCKING) != 0 {return t, "destination is busy"}
	return t, ""
}

// The identity of the current destination, "" when absent. Links, foreign
// owners and multiply linked files are refused.
@(private)
destination_generation :: proc(t: Target) -> (string, string) {
	if t.parent < 0 {return "", ""}
	m, found := stat_at(t.parent, t.leaf)
	if found == .Absent {return "", ""}
	if found != .Found || !is_reg(m) || m.uid != u32(posix.geteuid()) || m.links != 1 {return "", "unsafe destination"}
	return fmt.aprintf("%d:%d:%d:%d:%d", m.ino, m.size, m.mtime, m.mtime_ns, m.mode), ""
}

// True when the open folder is `root` or lies below it, whatever the spelling.
@(private)
inside :: proc(folder: i32, root: Meta) -> bool {
	cur := open_dir_at(folder, ".")
	for _ in 0 ..< 1024 {
		if cur < 0 {return true}
		m, ok := fd_meta(cur)
		if !ok || (m.dev == root.dev && m.ino == root.ino) {
			close_fd(cur)
			return true
		}
		up := open_dir_at(cur, "..")
		close_fd(cur)
		above, known := fd_meta(up)
		if up < 0 || !known {
			close_fd(up)
			return true
		}
		if above.dev == m.dev && above.ino == m.ino {
			close_fd(up)
			return false
		}
		cur = up
	}
	close_fd(cur)
	return true
}

@(private)
fault_is :: proc(name: string) -> bool {
	when FAULTS {
		return string(posix.getenv("NOKO_PKG_FAULT")) == name
	} else {
		return false
	}
}

@(private)
Plan :: struct {
	kind:             view.Write_Kind,
	check, overwrite: bool,
	captured:         string, // generation of the input evidence
	content:          string, // staged bytes when produce is nil
	data:             rawptr,
	current:          proc(data: rawptr) -> string, // reads the inputs again
	produce:          proc(data: rawptr, fd: i32) -> string, // writes and verifies
}

@(private)
refusal_message :: proc(r: view.Publish_Reason) -> string {
	switch r {
	case .None: return ""
	case .Cancelled: return "cancelled"
	case .Invalid: return "invalid input"
	case .Stale_Inputs: return "inputs changed during the operation"
	case .Stale_Destination: return "destination changed during the operation"
	case .Stale_Index: return "registry index is stale"
	case .Exists: return "destination exists; use --overwrite"
	case .Not_Staged: return "cannot stage the destination"
	case .Not_Flushed: return "cannot flush the destination"
	}
	return "write refused"
}

// The staged file is removed only while it is still the one created here.
@(private)
discard_stage :: proc(dir: i32, name: string, ino: u64) {
	m, found := stat_at(dir, name)
	if found == .Found && m.ino == ino {posix.unlinkat(posix.FD(dir), cstr(name), {})}
}

// Returns "" for a completed check, an unchanged index or a committed write.
@(private)
commit_write :: proc(t: Target, plan: Plan) -> string {
	before, unsafe := destination_generation(t)
	if unsafe != "" {return unsafe}
	identical := false
	if plan.produce == nil && before != "" {
		prior, _, result := read_at(t.parent, t.leaf, MANIFEST_LIMIT)
		if result != .Found {return "cannot read destination"}
		identical = string(prior) == plan.content
	}
	facts := view.Publication {
		kind                 = plan.kind,
		check                = plan.check,
		valid                = true,
		overwrite            = plan.overwrite,
		staged               = true,
		flushed              = true,
		identical            = identical,
		captured             = plan.captured,
		current              = plan.captured,
		expected_destination = before,
		destination          = before,
	}
	if plan.check {
		facts.current = plan.current(plan.data)
		now, problem := destination_generation(t)
		if problem != "" {return problem}
		facts.destination = now
		_, reason := view.decide_publish(facts)
		return refusal_message(reason)
	}
	early, refused := view.decide_publish(facts)
	if early != .Committed {return refusal_message(refused)}
	if t.parent < 0 {return "destination parent is missing"}

	stage := fmt.aprintf(".noko-stage-%d", posix.getpid())
	fd := i32(posix.openat(posix.FD(t.parent), cstr(stage), {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return "cannot create staging file"}
	defer close_fd(fd)
	created, known := fd_meta(fd)
	if !known {return "cannot inspect staging file"}
	committed := false
	defer if !committed {discard_stage(t.parent, stage, created.ino)}

	if plan.produce != nil {
		if problem := plan.produce(plan.data, fd); problem != "" {return problem}
	} else if !write_all(fd, plan.content) {
		return refusal_message(.Not_Staged)
	}
	facts.flushed = posix.fsync(posix.FD(fd)) == .OK && !fault_is("fail-flush")
	interrupt_point("commit", t.parent)
	when FAULTS {
		if fault_is("race-destination") {create_file(t.parent, t.leaf, "competing writer\n")}
	}
	facts.cancelled = fault_is("cancel")
	facts.current = plan.current(plan.data)
	now, problem := destination_generation(t)
	if problem != "" {return problem}
	facts.destination = now
	staged, found := stat_at(t.parent, stage)
	facts.staged = found == .Found && staged.ino == created.ino && staged.links == 1
	outcome, reason := view.decide_publish(facts)
	if outcome != .Committed {return refusal_message(reason)}

	// An absent destination is created without replacing a late competitor.
	flags := u32(RENAME_EXCL) if now == "" else u32(0)
	if c_renameatx(t.parent, cstr(stage), t.parent, cstr(t.leaf), flags) != 0 {
		return refusal_message(.Stale_Destination)
	}
	committed = true
	final, present := stat_at(t.parent, t.leaf)
	if posix.fsync(posix.FD(t.parent)) != .OK || present != .Found || final.ino != created.ino {
		return "committed, but durability is uncertain"
	}
	return ""
}
