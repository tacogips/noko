package gitstep

// The repository's own configuration is a closed list (section 7). Anything
// that could make git run a program or read another file is refused before the
// first git call that would read it.

import "core:mem"
import "core:strings"

Remote :: struct {name: string, urls, push_urls: [dynamic]string}
Branch :: struct {name: string, remotes, merges: [dynamic]string}

// Every string borrows the text given to config_admit; the arrays belong to `a`.
Repo_Config :: struct {
	sha256, filemode, worktree_config: bool,
	worktree_config_seen:              bool,
	name, email:                       string,
	remotes:                           [dynamic]Remote,
	branches:                          [dynamic]Branch,
}

@(private)
Section :: enum u8 {None, Core, Extensions, Remote, Branch, User}

@(private)
config_bool :: proc(value: string) -> (result, ok: bool) {
	for word in ([?]string{"true", "yes", "on", "1"}) {
		if strings.equal_fold(value, word) {return true, true}
	}
	for word in ([?]string{"false", "no", "off", "0"}) {
		if strings.equal_fold(value, word) {return false, true}
	}
	return false, false
}

// A key without "=" is true.
@(private)
stated_bool :: proc(value: string, stated: bool) -> (result, ok: bool) {
	if !stated {return true, true}
	return config_bool(value)
}

// The index of the named entry, adding it when new. -1 when out of memory.
@(private)
remote_of :: proc(into: ^Repo_Config, name: string, a: mem.Allocator) -> int {
	for r, i in into.remotes {
		if r.name == name {return i}
	}
	row := Remote{name = name}
	row.urls.allocator = a
	row.push_urls.allocator = a
	if _, err := append(&into.remotes, row); err != nil {return -1}
	return len(into.remotes) - 1
}

@(private)
branch_of :: proc(into: ^Repo_Config, name: string, a: mem.Allocator) -> int {
	for b, i in into.branches {
		if b.name == name {return i}
	}
	row := Branch{name = name}
	row.remotes.allocator = a
	row.merges.allocator = a
	if _, err := append(&into.branches, row); err != nil {return -1}
	return len(into.branches) - 1
}

// `[name]` or `[name "sub"]`, the whole line.
@(private)
section_header :: proc(line: string) -> (section: Section, sub: string, ok: bool) {
	if len(line) < 3 || line[0] != '[' || line[len(line) - 1] != ']' {return}
	body := line[1:len(line) - 1]
	name := body
	quoted := false
	if at := strings.index_byte(body, ' '); at >= 0 {
		name = body[:at]
		rest := body[at + 1:]
		if len(rest) < 3 || rest[0] != '"' || rest[len(rest) - 1] != '"' {return}
		sub = rest[1:len(rest) - 1]
		if strings.index_byte(sub, '"') >= 0 {return}
		quoted = true
	}
	switch {
	case strings.equal_fold(name, "core"):       section = .Core
	case strings.equal_fold(name, "extensions"): section = .Extensions
	case strings.equal_fold(name, "user"):       section = .User
	case strings.equal_fold(name, "remote"):     section = .Remote
	case strings.equal_fold(name, "branch"):     section = .Branch
	case: return .None, "", false
	}
	named := section == .Remote || section == .Branch
	if named != quoted {return .None, "", false}
	return section, sub, true
}

@(private)
admit_key :: proc(into: ^Repo_Config, section: Section, sub, key, value: string, stated, worktree: bool, a: mem.Allocator) -> Reason {
	is :: strings.equal_fold
	switch section {
	case .None:
		return .Repository_Config
	case .Core:
		switch {
		case is(key, "repositoryformatversion"):
			if value != "0" && value != "1" {return .Repository_Config}
		case is(key, "bare"):
			b, ok := config_bool(value)
			if !stated || !ok || b {return .Repository_Config}
		case is(key, "filemode"):
			b, ok := stated_bool(value, stated)
			if !ok {return .Repository_Config}
			into.filemode = b
		case is(key, "logallrefupdates"), is(key, "ignorecase"), is(key, "precomposeunicode"),
		     is(key, "symlinks"), is(key, "autocrlf"):
		case: return .Repository_Config
		}
	case .Extensions:
		if worktree {return .Repository_Config}
		switch {
		case is(key, "objectformat"):
			if value != "sha1" && value != "sha256" {return .Repository_Config}
			into.sha256 = value == "sha256"
		case is(key, "refstorage"):
			if value != "files" {return .Repository_Config}
		case is(key, "worktreeconfig"):
			b, ok := stated_bool(value, stated)
			if !ok || into.worktree_config_seen {return .Repository_Config}
			into.worktree_config_seen = true
			into.worktree_config = b
		case: return .Repository_Config
		}
	case .User:
		switch {
		case is(key, "name"):  into.name = value
		case is(key, "email"): into.email = value
		case: return .Repository_Config
		}
	case .Remote:
		at := remote_of(into, sub, a)
		if at < 0 {return .Memory}
		row := &into.remotes[at]
		switch {
		case is(key, "url"):
			if _, err := append(&row.urls, value); err != nil {return .Memory}
		case is(key, "pushurl"):
			if _, err := append(&row.push_urls, value); err != nil {return .Memory}
		case is(key, "fetch"):
		case: return .Repository_Config
		}
	case .Branch:
		at := branch_of(into, sub, a)
		if at < 0 {return .Memory}
		row := &into.branches[at]
		switch {
		case is(key, "remote"):
			if _, err := append(&row.remotes, value); err != nil {return .Memory}
		case is(key, "merge"):
			if _, err := append(&row.merges, value); err != nil {return .Memory}
		case is(key, "rebase"):
		case: return .Repository_Config
		}
	}
	return .None
}

// Parses one configuration file into `into`, which starts zeroed. worktree is
// true for config.worktree, read after the common file. lifetime: the strings
// of `into` borrow text.
config_admit :: proc(text: []u8, worktree: bool, into: ^Repo_Config, a: mem.Allocator) -> Reason {
	if len(text) > MAX_CONFIG {return .Repository_Config}
	for c in text {
		if c >= 0x80 || c == 0 || c == '\r' || c == '\\' {return .Repository_Config}
	}
	if !worktree {
		into.filemode = true
		into.remotes.allocator = a
		into.branches.allocator = a
	}
	section := Section.None
	sub := ""
	rest := string(text)
	for len(rest) > 0 {
		end := strings.index_byte(rest, '\n')
		line := rest if end < 0 else rest[:end]
		rest = "" if end < 0 else rest[end + 1:]
		line = strings.trim_space(line)
		if line == "" || line[0] == '#' || line[0] == ';' {continue}
		if line[0] == '[' {
			next, name, ok := section_header(line)
			if !ok {return .Repository_Config}
			section, sub = next, name
			continue
		}
		key, value := line, ""
		stated := false
		if at := strings.index_byte(line, '='); at >= 0 {
			key, value = strings.trim_space(line[:at]), strings.trim_space(line[at + 1:])
			stated = true
		}
		if key == "" || strings.index_byte(value, '#') >= 0 || strings.index_byte(value, ';') >= 0 ||
		   strings.index_byte(value, '"') >= 0 {
			return .Repository_Config
		}
		if r := admit_key(into, section, sub, key, value, stated, worktree, a); r != .None {return r}
	}
	return .None
}

@(private)
control_free :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 127 {return false}
	}
	return true
}

// The commit identity git would take unchanged.
identity_ok :: proc(name, email: string) -> bool {
	if len(name) < 1 || len(name) > 256 || len(email) < 1 || len(email) > 254 {return false}
	if !control_free(name) || !control_free(email) {return false}
	if strings.trim_space(name) != name || strings.index_byte(name, '<') >= 0 || strings.index_byte(name, '>') >= 0 {
		return false
	}
	// git strips these from either edge of a name.
	CRUD :: ".,:;\"\\'"
	if strings.index_byte(CRUD, name[0]) >= 0 || strings.index_byte(CRUD, name[len(name) - 1]) >= 0 {return false}
	for i in 0 ..< len(email) {
		switch email[i] {
		case ' ', '<', '>': return false
		}
	}
	return true
}

Upstream :: struct {remote, merge, url: string}

// The configured upstream of a local branch, and the one URL to push to.
upstream :: proc(c: ^Repo_Config, branch: string) -> (Upstream, Reason) {
	if !branch_ok(branch) {return {}, .No_Upstream}
	short := branch[len("refs/heads/"):]
	for b in c.branches {
		if b.name != short {continue}
		if len(b.remotes) != 1 || len(b.merges) != 1 || !branch_ok(b.merges[0]) {return {}, .No_Upstream}
		name := b.remotes[0]
		if name == "" || name == "." || name[0] == '-' {return {}, .No_Upstream}
		for r in c.remotes {
			if r.name != name {continue}
			switch {
			case len(r.push_urls) == 1: return {name, b.merges[0], r.push_urls[0]}, .None
			case len(r.push_urls) == 0 && len(r.urls) == 1: return {name, b.merges[0], r.urls[0]}, .None
			}
			return {}, .No_Upstream
		}
		return {}, .No_Upstream
	}
	return {}, .No_Upstream
}

// Whether the remote of the branch states its own push URL, which
// pushInsteadOf then leaves alone.
has_push_url :: proc(c: ^Repo_Config, remote: string) -> bool {
	for r in c.remotes {
		if r.name == remote {return len(r.push_urls) > 0}
	}
	return false
}
