#+build darwin
package researchcli

// Host binding from the process environment. It is never a flag or request
// field. There are no defaults, fallbacks or home lookups.

import kn "../knowledge"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

@(private)
PATH_LIMIT :: 4096

@(private)
Dir :: struct {
	path:        string,
	fd:          i32,
	device, ino: u64,
}

@(private)
Dir_Name :: enum u8 {
	Store,
	Topics,
	Knowledge,
	Board,
	Agent_Cwd,
	Agent_Home,
	Runs,
}

@(private)
DIR_ENV := [Dir_Name]string{
	.Store = "NOKO_RESEARCH_STORE",
	.Topics = "NOKO_RESEARCH_TOPICS",
	.Knowledge = "NOKO_RESEARCH_KNOWLEDGE",
	.Board = "NOKO_RESEARCH_BOARD",
	.Agent_Cwd = "NOKO_RESEARCH_AGENT_CWD",
	.Agent_Home = "NOKO_RESEARCH_AGENT_HOME",
	.Runs = "NOKO_RESEARCH_RUNS",
}

@(private)
Binding :: struct {
	owner:    u64,
	policy:   Source_Policy,
	dirs:     [Dir_Name]Dir,
	library:  string,
	notebook: string,
	agent:    string,
	tool:     bool,
	reading_run: bool,
	run:      ^Run_Source, // lifetime: the synchronous ask owns this through the final callback
	active:   ^Run, // lifetime: the synchronous ask owns this through the final callback
	model:    string, // the configured claude-code model, borrowed. Set for ask.
}

@(private)
binding_release :: proc(b: ^Binding) {
	for &d in b.dirs {
		if d.path != "" {
			if d.fd >= 0 {_ = posix.close(posix.FD(d.fd))}
			delete(d.path)
		}
	}
	delete(b.library)
	delete(b.notebook)
	delete(b.agent)
	b^ = {}
}

@(private)
env :: proc(name: string) -> (string, bool) {
	value, found := os.lookup_env_alloc(name, context.allocator)
	if !found || len(value) == 0 {
		delete(value)
		return "", false
	}
	return value, true
}

@(private)
directory_allowed :: proc(st: posix.stat_t, final: bool) -> bool {
	if !posix.S_ISDIR(st.st_mode) {return false}
	mode := transmute(u16)st.st_mode
	owned := st.st_uid == posix.geteuid()
	if final {return owned && mode & 0o7777 == 0o700}
	return (owned || st.st_uid == 0) && mode & 0o022 == 0
}

// Walk from the root with no-follow opens. With checked set every ancestor and
// the final directory obey the private directory rule.
@(private)
walk :: proc(path: string, checked: bool) -> i32 {
	if len(path) < 2 || len(path) > PATH_LIMIT || path[0] != '/' {return -1}
	fd := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {return -1}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {
			if path[i] == 0 {
				_ = posix.close(posix.FD(fd))
				return -1
			}
			continue
		}
		part := path[start:i]
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {
			_ = posix.close(posix.FD(fd))
			return -1
		}
		name: [256]u8
		copy(name[:], part)
		next := i32(posix.openat(posix.FD(fd), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		closed := posix.close(posix.FD(fd)) == .OK
		if next < 0 {return -1}
		if !closed {
			_ = posix.close(posix.FD(next))
			return -1
		}
		fd = next
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) != .OK || (checked && !directory_allowed(st, i == len(path))) {
			_ = posix.close(posix.FD(fd))
			return -1
		}
		start = i + 1
	}
	return fd
}

@(private)
bind_dir :: proc(b: ^Binding, which: Dir_Name) -> bool {
	path, ok := env(DIR_ENV[which])
	if !ok {return false}
	fd := walk(path, true)
	if fd < 0 {
		delete(path)
		return false
	}
	b.dirs[which] = Dir{path = path, fd = fd}
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return false}
	b.dirs[which].device, b.dirs[which].ino = u64(u32(st.st_dev)), u64(st.st_ino)
	for other, name in b.dirs {
		if name != which && other.path != "" && other.device == b.dirs[which].device && other.ino == b.dirs[which].ino {
			return false
		}
	}
	return true
}

// An absolute regular executable reached without any symlink.
@(private)
launcher_safe :: proc(path: string) -> bool {
	slash := strings.last_index_byte(path, '/')
	if slash < 1 || slash == len(path) - 1 || len(path) > 1023 {return false}
	parent := walk(path[:slash], false)
	if parent < 0 {return false}
	defer posix.close(posix.FD(parent))
	leaf := path[slash + 1:]
	if len(leaf) > 255 || leaf == "." || leaf == ".." {return false}
	name: [256]u8
	copy(name[:], leaf)
	st: posix.stat_t
	if posix.fstatat(posix.FD(parent), cstring(&name[0]), &st, {.SYMLINK_NOFOLLOW}) != .OK {return false}
	mode := transmute(u16)st.st_mode
	return posix.S_ISREG(st.st_mode) && mode & 0o111 != 0 && mode & 0o022 == 0
}

@(private)
within :: proc(path, dir: string) -> bool {
	return len(path) > len(dir) && strings.has_prefix(path, dir) && path[len(dir)] == '/'
}

// Read only the names the command needs and validate all of them before any
// store is opened. The caller releases the binding on every result.
@(private)
binding_load :: proc(b: ^Binding, op: Op) -> bool {
	for &d in b.dirs {d.fd = -1}
	owner, ok := env("NOKO_RESEARCH_MAINBOT")
	if !ok {return false}
	defer delete(owner)
	if owner[0] == '0' {return false}
	for c in transmute([]u8)owner {
		if c < '0' || c > '9' {return false}
	}
	b.owner, ok = strconv.parse_u64_of_base(owner, 10)
	// A parse that wraps does not print the same digits again.
	digits: [32]u8
	if !ok || b.owner == 0 || strconv.write_uint(digits[:], b.owner, 10) != owner {return false}
	bind_dir(b, .Store) or_return
	if op != .Show && op != .Pending {
		write, wok := env("NOKO_RESEARCH_WRITE")
		defer delete(write)
		if !wok || write != "1" {return false}
	}
	if op == .Pending || op == .Cancel || op == .Remove {return true}
	if op == .Ask {bind_dir(b, .Topics) or_return}
	if op != .Show {bind_dir(b, .Knowledge) or_return}
	if op == .Ask || op == .Promote {bind_dir(b, .Board) or_return}
	if op != .Ask {return true}
	b.library = env("NOKO_RESEARCH_LIBRARY") or_return
	b.notebook = env("NOKO_RESEARCH_NOTEBOOK") or_return
	if !kn.name_valid(b.library) || !kn.name_valid(b.notebook) {return false}
	bind_dir(b, .Agent_Cwd) or_return
	bind_dir(b, .Agent_Home) or_return
	b.agent = env("NOKO_RESEARCH_AGENT") or_return
	if !launcher_safe(b.agent) {return false}
	for d in b.dirs {
		if d.path != "" && within(b.agent, d.path) {return false}
	}
	return true
}
