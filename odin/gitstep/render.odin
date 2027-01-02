package gitstep

// The stored results and the failure evidence. Compact JSON, members in byte
// order, escaped as package datastep writes strings.

import "core:crypto/sha2"
import "core:encoding/json"
import "core:mem"

@(private)
Writer :: struct {dst: []u8, n: int, ok: bool}

@(private)
put :: proc "contextless" (w: ^Writer, s: string) {
	if !w.ok || len(s) > len(w.dst) - w.n {
		w.ok = false
		return
	}
	w.n += copy(w.dst[w.n:], s)
}

@(private)
put_quoted :: proc "contextless" (w: ^Writer, s: string) {
	HEX := "0123456789abcdef"
	put(w, `"`)
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		escape := ""
		switch c {
		case '"':  escape = `\"`
		case '\\': escape = `\\`
		case '\b': escape = `\b`
		case '\f': escape = `\f`
		case '\n': escape = `\n`
		case '\r': escape = `\r`
		case '\t': escape = `\t`
		case:
			if c >= 0x20 {continue}
		}
		put(w, s[start:i])
		start = i + 1
		if escape != "" {
			put(w, escape)
			continue
		}
		code := [6]u8{'\\', 'u', '0', '0', HEX[c >> 4], HEX[c & 15]}
		put(w, string(code[:]))
	}
	put(w, s[start:])
	put(w, `"`)
}

// ok is false when dst is too small; n is then meaningless.
render_commit :: proc(dst: []u8, branch, hash, message: string, files: []string, already: bool) -> (n: int, ok: bool) {
	w := Writer{dst = dst, ok = true}
	put(&w, `{"git":{"branch":`)
	put_quoted(&w, branch)
	put(&w, `,"commitHash":`)
	put_quoted(&w, hash)
	put(&w, `,"commitMessage":`)
	put_quoted(&w, message)
	put(&w, `,"committedFiles":[`)
	for file, i in files {
		if i > 0 {put(&w, ",")}
		put_quoted(&w, file)
	}
	put(&w, `],"operation":"commit","status":`)
	put(&w, `"already-committed"}}` if already else `"committed"}}`)
	return w.n, w.ok
}

// The push result. remote is the configured name, never its URL.
render_push :: proc(dst: []u8, hash, remote, branch: string, already: bool) -> (n: int, ok: bool) {
	w := Writer{dst = dst, ok = true}
	put(&w, `{"git":{"commitHash":`)
	put_quoted(&w, hash)
	put(&w, `,"operation":"push","pushedBranch":`)
	put_quoted(&w, branch)
	put(&w, `,"pushedRemote":`)
	put_quoted(&w, remote)
	put(&w, `,"status":`)
	put(&w, `"already-pushed"}}` if already else `"pushed"}}`)
	return w.n, w.ok
}

// Fixed words and, for index_not_updated, the hash of the commit that exists.
// Never a path, a message, a URL or git's own text.
render_failure :: proc(dst: []u8, op: Op, r: Reason, commit := "") -> (n: int, ok: bool) {
	w := Writer{dst = dst[:min(len(dst), MAX_EVIDENCE)], ok = true}
	put(&w, `{"status":"failed","op":"`)
	put(&w, op_id(op))
	put(&w, `","reason":"`)
	put(&w, reason_name(r))
	put(&w, `"`)
	if commit != "" {
		put(&w, `,"commitHash":`)
		put_quoted(&w, commit)
	}
	put(&w, "}")
	return w.n, w.ok
}

// Reads the form render_commit writes. branch borrows memory of `a`.
commit_result :: proc(text: string, a: mem.Allocator) -> (branch: string, hash: Oid, ok: bool) {
	if len(text) == 0 || len(text) > MAX_RESULT {return}
	value, err := json.parse_string(text, .JSON, false, a)
	if err != .None {return}
	root, is_object := value.(json.Object)
	if !is_object {return}
	git, has_git := root["git"].(json.Object)
	if !has_git {return}
	operation, o1 := git["operation"].(json.String)
	name, o2 := git["branch"].(json.String)
	commit, o3 := git["commitHash"].(json.String)
	if !o1 || !o2 || !o3 || string(operation) != "commit" || !branch_ok(string(name)) {return}
	oid, good := oid_parse(string(commit))
	if !good {return}
	return string(name), oid, true
}

@(private)
put_u32 :: proc "contextless" (dst: []u8, v: u32) {
	for i in 0 ..< 4 {dst[i] = u8(v >> uint(8 * i))}
}

// Names one ticket's commit in the reflog. The attempt number is left out on
// purpose: every attempt of a ticket has the same token.
token :: proc(run_id: u64, definition, policy: [32]u8, serial, step, wave, item: u32) -> [TOKEN_BYTES]u8 {
	DOMAIN :: "noko-git-step-1"
	buf: [len(DOMAIN) + 8 + 32 + 32 + 16]u8
	definition, policy := definition, policy
	n := copy(buf[:], DOMAIN)
	for i in 0 ..< 8 {buf[n + i] = u8(run_id >> uint(8 * i))}
	n += 8
	n += copy(buf[n:], definition[:])
	n += copy(buf[n:], policy[:])
	for v in ([4]u32{serial, step, wave, item}) {
		put_u32(buf[n:], v)
		n += 4
	}
	digest: [32]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, buf[:n])
	sha2.final(&ctx, digest[:])
	HEX := "0123456789abcdef"
	out: [TOKEN_BYTES]u8
	for i in 0 ..< TOKEN_BYTES / 2 {
		out[2 * i] = HEX[digest[i] >> 4]
		out[2 * i + 1] = HEX[digest[i] & 15]
	}
	return out
}
