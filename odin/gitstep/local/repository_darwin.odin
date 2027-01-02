#+build darwin
package gitstep_local

// The git program, the repository, its configuration and its head (section 7).
// Configuration files are read and admitted before the first git call.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import gs ".."

@(private)
join :: proc(a: mem.Allocator, parts: ..string) -> (string, bool) {
	out, err := strings.concatenate(parts, a)
	return out, err == nil
}

@(private)
safe_owner :: proc(st: posix.stat_t) -> bool {
	uid := u32(st.st_uid)
	mode := u32(transmute(posix._mode_t)st.st_mode)
	return (uid == 0 || uid == u32(posix.geteuid())) && mode & 0o022 == 0
}

// The canonical file is a safe executable and so are all its ancestors.
@(private)
program_ok :: proc(path: string) -> bool {
	buf: [1100]u8
	cpath, ok := c_name(buf[:], path)
	if !ok {return false}
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK {return false}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode & MODE_TYPE != MODE_REGULAR || mode & 0o111 == 0 || mode & 0o6000 != 0 || !safe_owner(st) {return false}
	dir := path
	for dir != "/" {
		dir = parent_of(dir)
		dir_path, good := c_name(buf[:], dir)
		if !good || posix.lstat(dir_path, &st) != .OK {return false}
		if u32(transmute(posix._mode_t)st.st_mode) & MODE_TYPE != MODE_DIRECTORY || !safe_owner(st) {return false}
	}
	return true
}

@(private)
resolve :: proc(path: string, buf: ^[1024]u8) -> (string, bool) {
	name: [1100]u8
	cpath, ok := c_name(name[:], path)
	if !ok || posix.realpath(cpath, raw_data(buf[:])) == nil {return "", false}
	return string(cstring(raw_data(buf[:]))), true
}

// The first candidate that passes. The result borrows buf.
find_git :: proc(path_list: string, buf: ^[1024]u8) -> (string, gs.Reason) {
	if found, ok := resolve("/Library/Developer/CommandLineTools/usr/bin/git", buf); ok && program_ok(found) {
		return found, .None
	}
	rest := path_list
	for len(rest) > 0 {
		at := strings.index_byte(rest, ':')
		dir := rest if at < 0 else rest[:at]
		rest = "" if at < 0 else rest[at + 1:]
		if len(dir) == 0 || dir[0] != '/' || len(dir) > 1000 {continue}
		candidate: [1024]u8
		n := copy(candidate[:], dir)
		n += copy(candidate[n:], "/git")
		if found, ok := resolve(string(candidate[:n]), buf); ok && program_ok(found) {return found, .None}
	}
	if found, ok := resolve("/usr/bin/git", buf); ok && program_ok(found) {return found, .None}
	return "", .Git
}

@(private)
Repo :: struct {
	git_dir, common_dir: string, // canonical, owned by the arena
	config:              gs.Repo_Config,
}

// "PREFIX value\n" or a bare path line, joined to base when relative.
@(private)
pointer_path :: proc(r: ^Run, file, prefix, base: string) -> (string, Problem) {
	data, found := read_bounded(file, 4096, r.a, r.probe, r.probe_ctx)
	if found != .Found {return "", refuse(.Repository)}
	text := strings.trim_right(string(data), "\n")
	if !strings.has_prefix(text, prefix) {return "", refuse(.Repository)}
	text = text[len(prefix):]
	if text == "" || strings.contains_rune(text, '\n') {return "", refuse(.Repository)}
	full := text
	if text[0] != '/' {
		joined, ok := join(r.a, base, "/", text)
		if !ok {return "", refuse(.Memory)}
		full = joined
	}
	buf: [1024]u8
	real, ok := resolve(full, &buf)
	if !ok {return "", refuse(.Repository)}
	owned, err := strings.clone(real, r.a)
	if err != nil {return "", refuse(.Memory)}
	return owned, {}
}

@(private)
admit_config :: proc(r: ^Run, path: string, worktree, optional: bool, into: ^gs.Repo_Config) -> Problem {
	data, found := read_bounded(path, gs.MAX_CONFIG, r.a, r.probe, r.probe_ctx)
	if found == .Missing && optional {return {}}
	if found != .Found {return refuse(.Repository_Config)}
	if reason := gs.config_admit(data, worktree, into, r.a); reason != .None {return refuse(reason)}
	return {}
}

// Admits the repository: derives its directories, admits its configuration and
// only then asks git, whose answers must be the same.
@(private)
admit_repository :: proc(r: ^Run, mode: Mode) -> (repo: ^Repo, p: Problem) {
	root := r.h.repo
	fd, opened := open_dir(root)
	if !opened {return nil, refuse(.Repository)}
	exact := spelled(fd, root)
	posix.close(fd)
	if !exact {return nil, refuse(.Repository)}

	out, err := new(Repo, r.a)
	if err != nil {return nil, refuse(.Memory)}
	dot, ok := join(r.a, root, "/.git")
	if !ok {return nil, refuse(.Memory)}
	buf: [1100]u8
	cdot, named := c_name(buf[:], dot)
	st: posix.stat_t
	if !named || posix.lstat(cdot, &st) != .OK {return nil, refuse(.Repository)}
	kind := u32(transmute(posix._mode_t)st.st_mode) & MODE_TYPE
	switch kind {
	case MODE_DIRECTORY:
		out.git_dir, out.common_dir = dot, dot
	case MODE_REGULAR: // a linked worktree
		git_dir, q1 := pointer_path(r, dot, "gitdir: ", root)
		if q1.kind != .Go {return nil, q1}
		common_file, joined := join(r.a, git_dir, "/commondir")
		if !joined {return nil, refuse(.Memory)}
		common, q2 := pointer_path(r, common_file, "", git_dir)
		if q2.kind != .Go {return nil, q2}
		out.git_dir, out.common_dir = git_dir, common
	case:
		return nil, refuse(.Repository)
	}
	common_config, ok1 := join(r.a, out.common_dir, "/config")
	if !ok1 {return nil, refuse(.Memory)}
	if q := admit_config(r, common_config, false, false, &out.config); q.kind != .Go {return nil, q}
	if out.config.worktree_config {
		own, ok2 := join(r.a, out.git_dir, "/config.worktree")
		if !ok2 {return nil, refuse(.Memory)}
		if q := admit_config(r, own, true, true, &out.config); q.kind != .Go {return nil, q}
	}

	end := git_run(r, {"rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir",
		"--git-common-dir", "--show-object-format"}, nil, nil, mode)
	if end.status == .Exit {return nil, refuse(.Repository)}
	if q := check(end); q.kind != .Go {return nil, q}
	text := string(end.out)
	lines: [4]string
	for i in 0 ..< len(lines) {
		at := strings.index_byte(text, '\n')
		if at < 0 {return nil, refuse(.Repository)}
		lines[i], text = text[:at], text[at + 1:]
	}
	format := "sha256" if out.config.sha256 else "sha1"
	if text != "" || lines[0] != root || lines[1] != out.git_dir || lines[2] != out.common_dir || lines[3] != format {
		return nil, refuse(.Repository)
	}
	return out, {}
}

@(private)
identity_problem :: proc(repo: ^Repo) -> Problem {
	if !gs.identity_ok(repo.config.name, repo.config.email) {return refuse(.Identity)}
	return {}
}

// The first line of a git output, without its end.
@(private)
one_line :: proc(out: []u8) -> (string, bool) {
	text := string(out)
	if len(text) == 0 || text[len(text) - 1] != '\n' {return "", false}
	text = text[:len(text) - 1]
	return text, !strings.contains_rune(text, '\n')
}

// The object a revision names, of the repository's hash length.
@(private)
rev_of :: proc(r: ^Run, repo: ^Repo, revision: string, mode: Mode, missing: gs.Reason) -> (gs.Oid, Problem) {
	end := git_run(r, {"rev-parse", "--verify", "--end-of-options", revision}, nil, nil, mode)
	if end.status == .Exit {return {}, refuse(missing)}
	if p := check(end); p.kind != .Go {return {}, p}
	line, ok := one_line(end.out)
	oid, good := gs.oid_parse(line)
	if !ok || !good || int(oid.n) != (64 if repo.config.sha256 else 40) {return {}, refuse(.Git)}
	return oid, {}
}

// The checked out branch and its tip. HEAD must name the branch directly: an
// alias in between would be a ref that the index transaction does not lock.
@(private)
head :: proc(r: ^Run, repo: ^Repo, mode: Mode) -> (branch: string, tip: gs.Oid, p: Problem) {
	end := git_run(r, {"symbolic-ref", "--no-recurse", "-q", "HEAD"}, nil, nil, mode)
	if end.status == .Exit {return "", {}, refuse(.Detached)}
	if q := check(end); q.kind != .Go {return "", {}, q}
	name, ok := one_line(end.out)
	if !ok || !gs.branch_ok(name) {return "", {}, refuse(.Detached)}
	// The branch itself must be a real ref. Only exit 1, which git documents for
	// a name that is not symbolic, shows that.
	symbolic := git_run(r, {"symbolic-ref", "--no-recurse", "-q", name}, nil, nil, mode)
	if symbolic.status == .Ok {return "", {}, refuse(.Detached)}
	if symbolic.status != .Exit || symbolic.code != 1 {return "", {}, check(symbolic)}
	at, unborn := rev_of(r, repo, "HEAD^{commit}", mode, .No_Commit)
	if unborn.kind != .Go {return "", {}, unborn}
	return name, at, {}
}

// Permission-time admission: nothing durable exists when this refuses. With
// push the user's configuration must be readable too.
preflight :: proc(h: ^Host, push: bool) -> gs.Reason {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, h.a, h.a)
	defer mem.dynamic_arena_destroy(&arena)
	r := Run{h = h, a = mem.dynamic_arena_allocator(&arena), begun = start_tick()}
	repo, p := admit_repository(&r, .Normal)
	if p.kind == .Go {p = identity_problem(repo)}
	if p.kind == .Go && push {
		_, _, p = user_entries(&r, repo)
		if p.kind != .Go && p.reason != .Memory {return .User_Config}
	}
	switch p.kind {
	case .Go: return .None
	case .Refuse:
		#partial switch p.reason {
		case .Repository_Config, .Identity: return p.reason
		}
		return .Repository
	case .Lost, .Stopped, .Not_Launched: return .Repository
	}
	return .Repository
}
