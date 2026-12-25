package runhost

// The git permission: `--git-repo DIR --allow-git-commit [--allow-git-push]`
// (docs/migration/noko-git-steps.md section 5). Pure.

import fr "../flowrun"

GIT_GRANT_TAG :: "noko-git-grant-1"

Git_Request :: struct {on, push: bool, repo: string} // repo borrows argv

// Removes the three git options. Each appears at most once. Any one of them
// without both --git-repo and --allow-git-commit is refused. Without any of
// them out is rest itself.
strip_git :: proc(rest: []string, buf: ^[32]string) -> (out: []string, g: Git_Request, ok: bool) {
	repo_at := -1
	commit, push: bool
	for i := 0; i < len(rest); i += 1 {
		switch rest[i] {
		case "--git-repo":
			if repo_at >= 0 || i + 1 >= len(rest) {return nil, {}, false}
			repo_at = i
			i += 1
		case "--allow-git-commit":
			if commit {return nil, {}, false}
			commit = true
		case "--allow-git-push":
			if push {return nil, {}, false}
			push = true
		}
	}
	if repo_at < 0 && !commit && !push {return rest, {}, true}
	if repo_at < 0 || !commit || len(rest) > len(buf) {return nil, {}, false}
	repo := rest[repo_at + 1]
	if !root_spelling_ok(repo) {return nil, {}, false}
	n := 0
	for token, i in rest {
		if i == repo_at || i == repo_at + 1 || token == "--allow-git-commit" || token == "--allow-git-push" {continue}
		buf[n] = token
		n += 1
	}
	return buf[:n], {on = true, push = push, repo = repo}, true
}

// Seals the repository and the push permission around the grant's own value.
git_fingerprint :: proc(base: [32]u8, repo: string, push: bool) -> [32]u8 {
	base := base
	buf: [len(GIT_GRANT_TAG) + 32 + 4 + 1023 + 1]u8
	n := copy(buf[:], GIT_GRANT_TAG)
	n += copy(buf[n:], base[:])
	put_le(buf[n:n + 4], u64(len(repo)))
	n += 4
	n += copy(buf[n:], repo)
	buf[n] = 1 if push else 0
	return sha256(buf[:n + 1])
}

// What a run or resume request seals: the command or agent grant, with git
// around it when git is permitted.
request_fingerprint :: proc(req: ^Request) -> [32]u8 {
	base := grant_fingerprint(req.has_grant, req.grant)
	if req.commands {base = command_fingerprint(req.command_dir, req.has_grant, req.grant)}
	if req.git.on {return git_fingerprint(base, req.git.repo, req.git.push)}
	return base
}

// Fresh authority of a resume for a plan with command or git steps: every
// permission the plan needs, none it does not, and the sealed bytes.
step_grants_match :: proc(req: ^Request, plan: ^fr.Plan, fp: [32]u8) -> bool {
	return req.commands == (plan.commands > 0) && req.git.on == (plan.gits > 0) && len(req.allow_model) == 0 &&
		!req.profile_mode && (!req.has_grant || fr.grant_valid(&req.grant)) && (plan.agents == 0 || req.has_grant) &&
		request_fingerprint(req) == fp
}

// "" when the permission fits the plan. The first matching row decides.
git_grant_code :: proc(plan: ^fr.Plan, g: Git_Request) -> string {
	switch {
	case plan.gits > 0 && !g.on:     return "denied"
	case plan.pushes > 0 && !g.push: return "push_denied"
	case g.on && plan.gits == 0:     return "denied"
	case g.push && plan.pushes == 0: return "denied"
	}
	return ""
}

@(private)
git_within :: proc(path, root: []u8) -> bool {
	if len(path) < len(root) {return false}
	for c, i in root {
		if ascii_fold(path[i]) != ascii_fold(c) {return false}
	}
	return len(path) == len(root) || string(root) == "/" || path[len(root)] == '/'
}

@(private)
ascii_fold :: proc "contextless" (c: u8) -> u8 {
	return c + 32 if c >= 'A' && c <= 'Z' else c
}

// The repository and the store must not contain each other. Case is ignored,
// because the usual macOS volume ignores it.
git_paths_apart :: proc(repo, root: string) -> bool {
	a, b := transmute([]u8)repo, transmute([]u8)root
	return !git_within(a, b) && !git_within(b, a)
}
