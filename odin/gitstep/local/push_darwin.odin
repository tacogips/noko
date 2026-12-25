#+build darwin
package gitstep_local

// The push effect (section 9). Only a commit handed in by the caller is sent,
// by its hash, to the configured upstream and never by force. git opens the
// connection and uses the user's own credential helpers.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import gs ".."

@(private)
SSH_COMMAND :: "/usr/bin/ssh -F /dev/null -oBatchMode=yes -oPermitLocalCommand=no -oProxyCommand=none"

// The file Apple's git reads with scope unknown, when no one else can write it.
@(private)
bundled_config :: proc(r: ^Run, exec_path: string) -> string {
	SUFFIX :: "/libexec/git-core"
	if !strings.has_suffix(exec_path, SUFFIX) {return ""}
	path, ok := join(r.a, exec_path[:len(exec_path) - len(SUFFIX)], "/share/git-core/gitconfig")
	if !ok {return ""}
	buf: [1100]u8
	cpath, named := c_name(buf[:], path)
	st: posix.stat_t
	if !named || posix.lstat(cpath, &st) != .OK {return ""}
	if u32(transmute(posix._mode_t)st.st_mode) & MODE_TYPE != MODE_REGULAR || !safe_owner(st) {return ""}
	return path
}

// The kept entries of the user's configuration and git's exec path.
@(private)
user_entries :: proc(r: ^Run, repo: ^Repo) -> (entries: []gs.User_Entry, exec_path: string, p: Problem) {
	exec := git_run(r, {"--exec-path"}, nil, nil, .Normal)
	if q := check(exec); q.kind != .Go {return nil, "", q}
	line, ok := one_line(exec.out)
	if !ok || len(line) == 0 || line[0] != '/' {return nil, "", refuse(.User_Config)}
	exec_path = line

	env, built := base_env(r)
	if !built {return nil, "", refuse(.Memory)}
	kept := 0
	for e in env {
		if e.name == "GIT_CONFIG_NOSYSTEM" || e.name == "GIT_CONFIG_GLOBAL" {continue}
		env[kept] = e
		kept += 1
	}
	resize(&env, kept)
	if r.h.env.home != "" && !env_set(&env, "HOME", r.h.env.home) {return nil, "", refuse(.Memory)}
	if r.h.env.xdg_config_home != "" && !env_set(&env, "XDG_CONFIG_HOME", r.h.env.xdg_config_home) {
		return nil, "", refuse(.Memory)
	}
	listing := git_run_env(r, {"config", "--list", "-z", "--show-origin", "--show-scope", "--includes"}, nil, env[:], .Normal)
	if listing.status == .Exit || listing.status == .Overflow {return nil, "", refuse(.User_Config)}
	if q := check(listing); q.kind != .Go {return nil, "", q}
	found, reason := gs.user_config(listing.out, r.h.repo, bundled_config(r, exec_path), r.a)
	if reason != .None {return nil, "", refuse(reason)}
	return found, exec_path, {}
}

// A helper program that lives in git's own exec path, named or stated in full.
@(private)
exec_helper :: proc(r: ^Run, exec_path, value: string) -> bool {
	if value == "" || value[0] == '!' || strings.index_byte(value, ' ') >= 0 {return false}
	path := ""
	ok := false
	if value[0] == '/' {
		if !strings.has_prefix(value, exec_path) || len(value) <= len(exec_path) + 1 || value[len(exec_path)] != '/' ||
		   strings.index_byte(value[len(exec_path) + 1:], '/') >= 0 {
			return false
		}
		path, ok = value, true
	} else {
		if strings.index_byte(value, '/') >= 0 {return false}
		path, ok = join(r.a, exec_path, "/git-credential-", value)
	}
	return ok && exists(path)
}

// Whether a credential.URL section covers the URL.
@(private)
covers :: proc(section, url, host: string) -> bool {
	if section == "" {return true}
	trimmed := strings.trim_right(section, "/")
	if strings.has_prefix(url, trimmed) && (len(url) == len(trimmed) || url[len(trimmed)] == '/') {return true}
	return strings.has_prefix(trimmed, "https://") && trimmed[len("https://"):] == host
}

// Drops every credential helper that is not admitted, so git never runs one.
// have says that an admitted helper applies to the URL.
@(private)
admitted_entries :: proc(r: ^Run, entries: []gs.User_Entry, exec_path, url, host: string, https: bool) -> (kept: []gs.User_Entry, have: bool, p: Problem) {
	out := make([dynamic]gs.User_Entry, r.a)
	for e in entries {
		helper := strings.has_prefix(e.key, "credential.") && strings.has_suffix(e.key, ".helper")
		if helper {
			if !https {continue}
			if e.value != "" && !gs.helper_admit(e.value, host) && !exec_helper(r, exec_path, e.value) {continue}
			section := ""
			if e.key != "credential.helper" {section = e.key[len("credential."):len(e.key) - len(".helper")]}
			if covers(section, url, host) {have = e.value != ""}
		}
		if _, err := append(&out, e); err != nil {return nil, false, refuse(.Memory)}
	}
	return out[:], have, {} // safety: the array belongs to the call arena, which releases it whole
}

@(private)
Push_Run :: struct {
	r:        ^Run, // lifetime: the Run of the enclosing call
	at:       Attempt,
	branch:   string, // lifetime: borrowed for the call
	commit:   gs.Oid,
	out:      []u8, // lifetime: borrowed for the call
	upstream: gs.Upstream, // borrows the arena
	url:      string, // arena; never rendered
	env:      []Env_Pair, // arena
	parent:   string, // the commit's one parent, empty without one
	known:    bool,
	updating: bool,
}

// What the remote branch shows, relative to the commit.
@(private)
remote_tip :: proc(c: ^Push_Run, mode: Mode) -> (tip: gs.Remote_Tip, p: Problem) {
	args := make([dynamic]string, c.r.a)
	if !protocol_args(&args) {return .Unreadable, refuse(.Memory)}
	if _, e := append(&args, "ls-remote", "--refs", "--", c.url, c.upstream.merge); e != nil {
		return .Unreadable, refuse(.Memory)
	}
	end := git_run_env(c.r, args[:], nil, c.env, mode)
	#partial switch end.status {
	case .Ok:
	case .Cancelled, .Lost, .Not_Launched: return .Unreadable, check(end)
	case .Timeout:
		if mode == .Normal {return .Unreadable, refuse(.Timeout)}
		return .Unreadable, {}
	case: return .Unreadable, {}
	}
	commit := c.commit
	rest := string(end.out)
	for len(rest) > 0 {
		at := strings.index_byte(rest, '\n')
		if at < 0 {return .Unreadable, {}}
		line := rest[:at]
		rest = rest[at + 1:]
		tab := strings.index_byte(line, '\t')
		if tab < 0 {return .Unreadable, {}}
		if line[tab + 1:] != c.upstream.merge {continue}
		switch line[:tab] {
		case gs.oid_text(&commit): return .Commit, {}
		case c.parent:             return .Parent, {}
		}
		return .Other, {}
	}
	return .Missing, {}
}

@(private)
protocol_args :: proc(args: ^[dynamic]string) -> bool {
	if _, e := append(args, "-c", "protocol.https.allow=always", "-c", "protocol.ssh.allow=always"); e != nil {
		return false
	}
	when gs.LOCAL_REMOTES {
		if _, e := append(args, "-c", "protocol.file.allow=always"); e != nil {return false}
	}
	return true
}

@(private)
render_pushed :: proc(c: ^Push_Run, already: bool) -> (int, Problem) {
	commit := c.commit
	n, ok := gs.render_push(c.out, gs.oid_text(&commit), c.upstream.remote, c.upstream.merge, already)
	if !ok {return 0, refuse(.Too_Large)}
	return n, {}
}

@(private)
push_env :: proc(r: ^Run, config_path: string) -> (env: []Env_Pair, ok: bool) {
	built := base_env(r) or_return
	e := r.h.env
	if e.home != "" {env_set(&built, "HOME", e.home) or_return}
	env_set(&built, "GIT_CONFIG_GLOBAL", config_path) or_return
	env_set(&built, "GIT_SSH_COMMAND", SSH_COMMAND) or_return
	if e.ssh_auth_sock != "" {env_set(&built, "SSH_AUTH_SOCK", e.ssh_auth_sock) or_return}
	if e.xdg_config_home != "" {env_set(&built, "XDG_CONFIG_HOME", e.xdg_config_home) or_return}
	if e.gh_config_dir != "" {env_set(&built, "GH_CONFIG_DIR", e.gh_config_dir) or_return}
	return built[:], true
}

@(private)
send :: proc(c: ^Push_Run) -> (n: int, p: Problem) {
	r := c.r
	commit := c.commit
	// Step 9.
	tip, unread := remote_tip(c, .Normal)
	if unread.kind != .Go {return 0, unread}
	switch gs.before_push(tip, c.at.repeated) {
	case .Already:
		c.known = true
		return render_pushed(c, true)
	case .Send:        c.known = true
	case .Unreachable: return 0, refuse(.Remote_Unreachable)
	case .Diverged:    return 0, refuse(.Diverged)
	case .Lost:        return 0, {kind = .Lost}
	}
	at_cut(r, .Before_Send)
	if cancel_seen(r) {return 0, {kind = .Stopped}}
	// Step 10. The hash is sent, so a branch that moves cannot change what goes.
	refspec, ok := join(r.a, gs.oid_text(&commit), ":", c.upstream.merge)
	args := make([dynamic]string, r.a)
	if !ok || !protocol_args(&args) {return 0, refuse(.Memory)}
	if _, e := append(&args, "push", "--porcelain", "--no-verify", "--no-follow-tags", "--recurse-submodules=no",
		"--", c.url, refspec); e != nil {
		return 0, refuse(.Memory)
	}
	c.updating = true
	sent := git_run_env(r, args[:], nil, c.env, .Normal)
	#partial switch sent.status {
	case .Cancelled, .Lost: return 0, {kind = .Lost}
	case .Not_Launched:     return 0, refuse(.Git)
	}
	at_cut(r, .After_Send)
	// Step 11. Only a real nonzero exit counts as a failed send.
	after, q := remote_tip(c, .Settle)
	if q.kind == .Lost {return 0, q}
	if q.kind != .Go {after = .Unreadable}
	switch gs.after_push(after, sent.status != .Exit) {
	case .Pushed:   return render_pushed(c, false)
	case .Rejected: return 0, refuse(.Rejected)
	case .Lost:     return 0, {kind = .Lost}
	}
	return 0, {kind = .Lost}
}

@(private)
push_steps :: proc(c: ^Push_Run) -> (n: int, p: Problem) {
	r := c.r
	repo, s0 := admit_repository(r, .Normal)
	if s0.kind != .Go {return 0, s0}
	if int(c.commit.n) != (64 if repo.config.sha256 else 40) {return 0, refuse(.Expected_Commit)}
	branch, tip, h := head(r, repo, .Normal)
	if h.kind == .Refuse && (h.reason == .Detached || h.reason == .No_Commit) {return 0, refuse(.Moved)}
	if h.kind != .Go {return 0, h}
	if branch != c.branch || tip != c.commit {return 0, refuse(.Moved)}
	upstream, reason := gs.upstream(&repo.config, branch)
	if reason != .None {return 0, refuse(reason)}
	c.upstream = upstream

	entries, exec_path, s1 := user_entries(r, repo)
	if s1.kind != .Go {return 0, s1}
	url, rewrite_reason := gs.rewrite_url(entries, upstream.url, gs.has_push_url(&repo.config, upstream.remote), r.a)
	if rewrite_reason != .None {return 0, refuse(rewrite_reason)}
	transport, host, url_reason := gs.url_admit(url)
	if url_reason != .None {return 0, refuse(url_reason)}
	c.url = url
	kept, have, q := admitted_entries(r, entries, exec_path, url, host, transport == .Https)
	if q.kind != .Go {return 0, q}
	if transport == .Https && !have {return 0, refuse(.Credentials)}

	// The one parent, read locally.
	commit := c.commit
	parents := git_run(r, {"rev-list", "--parents", "-n", "1", gs.oid_text(&commit)}, nil, nil, .Normal)
	if s := check(parents); s.kind != .Go {return 0, s}
	line, ok := one_line(parents.out)
	if !ok {return 0, refuse(.Git)}
	if space := strings.index_byte(line, ' '); space >= 0 && strings.index_byte(line[space + 1:], ' ') < 0 {
		c.parent = line[space + 1:]
	}

	// Step 8.
	config, config_reason := gs.config_file(kept, r.a)
	if config_reason != .None {return 0, refuse(config_reason)}
	path, ok2 := join(r.a, repo.git_dir, "/noko-config-", c.at.token)
	if !ok2 {return 0, refuse(.Memory)}
	if !write_private(path, config) {return 0, refuse(.User_Config)}
	defer remove_file(path)
	env, built := push_env(r, path)
	if !built {return 0, refuse(.Memory)}
	c.env = env
	return send(c)
}

// commit is the predecessor's; the caller has compared it. out holds the result
// for Done and the evidence for Refused.
push :: proc(h: ^Host, at: Attempt, branch: string, commit: gs.Oid, out: []u8) -> (n: int, o: Outcome) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, h.a, h.a)
	defer mem.dynamic_arena_destroy(&arena)
	r := Run{h = h, a = mem.dynamic_arena_allocator(&arena), begun = start_tick()}
	c := Push_Run{r = &r, at = at, branch = branch, commit = commit, out = out[:min(len(out), gs.MAX_RESULT)]}
	size, p := push_steps(&c)
	if p.kind == .Go {return size, .Done}
	return finish(&r, at, .Push, p, c.known, c.updating, out)
}
