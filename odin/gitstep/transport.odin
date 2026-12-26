package gitstep

// The user's own git configuration, the URL rules and the credential helpers of
// a push (section 9). noko opens no connection and stores no credential: git
// does, with the user's helpers.

import "core:mem"
import "core:strings"

User_Entry :: struct {key, value: string}

@(private)
MAX_USER_ENTRIES :: 512

@(private)
inside :: proc(path, root: string) -> bool {
	if len(path) < len(root) || path[:len(root)] != root {return false}
	return len(path) == len(root) || path[len(root)] == '/'
}

// section.subsection.variable; subsection may be empty and may hold dots.
@(private)
split_key :: proc(key: string) -> (section, sub, name: string, ok: bool) {
	first := strings.index_byte(key, '.')
	last := strings.last_index_byte(key, '.')
	if first <= 0 || last == len(key) - 1 {return}
	section, name = key[:first], key[last + 1:]
	if last > first {sub = key[first + 1:last]}
	return section, sub, name, true
}

@(private)
kept_key :: proc(key: string) -> bool {
	section, sub, name, ok := split_key(key)
	if !ok {return false}
	switch section {
	case "credential":
		return name == "helper" || name == "username" || name == "usehttppath"
	case "http":
		switch name {
		case "sslcainfo", "sslcapath", "sslbackend", "version", "postbuffer", "lowspeedlimit", "lowspeedtime":
			return true
		}
	case "url":
		return sub != "" && (name == "insteadof" || name == "pushinsteadof")
	}
	return false
}

@(private)
next_field :: proc(rest: ^string) -> (string, bool) {
	end := strings.index_byte(rest^, 0)
	if end < 0 {return "", false}
	field := rest^[:end]
	rest^ = rest^[end + 1:]
	return field, true
}

// Reads `config --list -z --show-origin --show-scope --includes`: scope, origin
// and "key LF value", each ended by NUL. Only system and global entries count,
// plus the one bundled file with scope unknown, and nothing from a file inside
// the repository. lifetime: the strings borrow listing.
user_config :: proc(listing: []u8, repo, bundled: string, a: mem.Allocator) -> ([]User_Entry, Reason) {
	entries := make([dynamic]User_Entry, a)
	rest := string(listing)
	for len(rest) > 0 {
		scope, ok1 := next_field(&rest)
		origin, ok2 := next_field(&rest)
		pair, ok3 := next_field(&rest)
		if !ok1 || !ok2 || !ok3 {return nil, .User_Config}
		if !strings.has_prefix(origin, "file:") {continue}
		path := origin[len("file:"):]
		// A relative origin is relative to the working directory, the repository.
		if len(path) == 0 || path[0] != '/' || inside(path, repo) {continue}
		switch scope {
		case "system", "global":
		case "unknown":
			if bundled == "" || path != bundled {continue}
		case: continue
		}
		key, value := pair, "true"
		if at := strings.index_byte(pair, '\n'); at >= 0 {key, value = pair[:at], pair[at + 1:]}
		if !kept_key(key) {continue}
		if len(entries) == MAX_USER_ENTRIES {return nil, .User_Config}
		if _, err := append(&entries, User_Entry{key, value}); err != nil {return nil, .Memory}
	}
	return entries[:], .None // safety: the array belongs to the call arena, which releases it whole
}

// The longest configured prefix of url under the given variable.
@(private)
best_rewrite :: proc(entries: []User_Entry, url, variable: string) -> (base: string, length: int) {
	for e in entries {
		section, sub, name, ok := split_key(e.key)
		if !ok || section != "url" || name != variable || len(e.value) <= length {continue}
		if strings.has_prefix(url, e.value) {base, length = sub, len(e.value)}
	}
	return
}

// url.BASE.insteadOf and pushInsteadOf as git applies them to a push URL. The
// result borrows url or belongs to `a`.
rewrite_url :: proc(entries: []User_Entry, url: string, has_push_url: bool, a: mem.Allocator) -> (string, Reason) {
	base: string
	length: int
	if !has_push_url {base, length = best_rewrite(entries, url, "pushinsteadof")}
	if length == 0 {base, length = best_rewrite(entries, url, "insteadof")}
	if length == 0 {return url, .None}
	joined, err := strings.concatenate({base, url[length:]}, a)
	if err != nil {return "", .Memory}
	return joined, .None
}

Transport :: enum u8 {Ssh, Https, Local}

@(private)
host_ok :: proc(host: string) -> bool {
	if len(host) == 0 || host[0] == '-' {return false}
	if host[0] == '[' {
		if len(host) < 3 || host[len(host) - 1] != ']' {return false}
		for i in 1 ..< len(host) - 1 {
			switch host[i] {
			case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F', ':', '.':
			case: return false
			}
		}
		return true
	}
	for i in 0 ..< len(host) {
		switch host[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', '_':
		case: return false
		}
	}
	return true
}

// host[:port]; the port is digits only.
@(private)
host_of :: proc(authority: string) -> (string, bool) {
	host := authority
	colon := strings.last_index_byte(authority, ':')
	if colon >= 0 && colon > strings.last_index_byte(authority, ']') {
		port := authority[colon + 1:]
		if len(port) == 0 {return "", false}
		for i in 0 ..< len(port) {
			if port[i] < '0' || port[i] > '9' {return "", false}
		}
		host = authority[:colon]
	}
	return host, host_ok(host)
}

// ssh://, the scp form user@host:path, or https:// without user information.
// The host borrows url.
url_admit :: proc(url: string) -> (Transport, string, Reason) {
	refused :: proc() -> (Transport, string, Reason) {return .Ssh, "", .Remote_Url}
	if len(url) == 0 || len(url) > MAX_URL || url[0] == '-' {return refused()}
	for i in 0 ..< len(url) {
		if url[i] <= ' ' || url[i] == 127 {return refused()}
	}
	if LOCAL_REMOTES && strings.has_prefix(url, "file:///") {return .Local, "", .None}
	transport := Transport.Ssh
	rest := ""
	switch {
	case strings.has_prefix(url, "ssh://"):
		rest = url[len("ssh://"):]
	case strings.has_prefix(url, "https://"):
		rest, transport = url[len("https://"):], .Https
	case:
		if strings.contains(url, "://") || strings.contains(url, "::") {return refused()}
		at := strings.index_byte(url, '@')
		if at <= 0 {return refused()}
		user, tail := url[:at], url[at + 1:]
		colon := strings.index_byte(tail, ':')
		if colon <= 0 || strings.index_byte(user, '/') >= 0 || strings.index_byte(user, ':') >= 0 {return refused()}
		host, path := tail[:colon], tail[colon + 1:]
		if !host_ok(host) || len(path) == 0 || path[0] == '-' {return refused()}
		return .Ssh, host, .None
	}
	slash := strings.index_byte(rest, '/')
	if slash <= 0 || slash == len(rest) - 1 {return refused()}
	authority := rest[:slash]
	if at := strings.last_index_byte(authority, '@'); at >= 0 {
		if transport == .Https {return refused()}
		user := authority[:at]
		if len(user) == 0 || user[0] == '-' || strings.index_byte(user, ':') >= 0 {return refused()}
		authority = authority[at + 1:]
	}
	host, ok := host_of(authority)
	if !ok {return refused()}
	return transport, host, .None
}

// The helpers that are admitted by their text alone. Helper programs inside
// git's own exec path are checked by package gitstep/local.
helper_admit :: proc(value, host: string) -> bool {
	if value == "osxkeychain" {return true}
	if host != "github.com" {return false}
	return value == "!/opt/homebrew/bin/gh auth git-credential" || value == "!/usr/local/bin/gh auth git-credential"
}

@(private)
put_config_text :: proc(out: ^[dynamic]u8, s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		piece := s[i:i + 1]
		switch c {
		case '\\': piece = `\\`
		case '"':  piece = `\"`
		case '\n': piece = `\n`
		case '\t': piece = `\t`
		case:
			if c < 0x20 || c == 127 {return false}
		}
		if _, err := append(out, piece); err != nil {return false}
	}
	return true
}

// What git reads as its global file during a push. url.* entries are left out:
// noko has already rewritten the URL, and git must not rewrite it again. The
// caller has removed every helper it does not admit. The result belongs to `a`.
config_file :: proc(entries: []User_Entry, a: mem.Allocator) -> ([]u8, Reason) {
	out := make([dynamic]u8, a)
	for e in entries {
		section, sub, name, ok := split_key(e.key)
		if !ok {return nil, .User_Config}
		if section == "url" {continue}
		if section != "credential" && section != "http" || strings.index_byte(sub, '\n') >= 0 {
			return nil, .User_Config
		}
		if _, err := append(&out, "["); err != nil {return nil, .Memory}
		if _, err := append(&out, section); err != nil {return nil, .Memory}
		if sub != "" {
			if _, err := append(&out, ` "`); err != nil {return nil, .Memory}
			if !put_config_text(&out, sub) {return nil, .User_Config}
			if _, err := append(&out, `"`); err != nil {return nil, .Memory}
		}
		if _, err := append(&out, "]\n\t"); err != nil {return nil, .Memory}
		if _, err := append(&out, name); err != nil {return nil, .Memory}
		if _, err := append(&out, ` = "`); err != nil {return nil, .Memory}
		if !put_config_text(&out, e.value) {return nil, .User_Config}
		if _, err := append(&out, "\"\n"); err != nil {return nil, .Memory}
	}
	return out[:], .None // safety: the array belongs to the call arena, which releases it whole
}
