package runhost

// The git permission: `--git-repo DIR --allow-git-commit [--allow-git-push]`
// (docs/migration/noko-git-steps.md section 5). Pure.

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
