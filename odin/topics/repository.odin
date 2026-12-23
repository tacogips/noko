// Repository metadata of one topic and the one pure decision shared by create,
// replacement, validation and replay. A sync mode exists only on a repository
// topic. None of this grants launch, provider or remote authority.
package topics

import "core:unicode/utf8"

// The zero value is a legacy local topic written before kinds existed.
Topic_Kind :: enum u8 {
	Local,
	General,
	Project,
	Git_Repo,
}

// Stored mode. None is the only value of a topic without a repository.
Sync_Mode :: enum u8 {
	None,
	Git_Bundle_Delta,
	Pre_Synced_Checkout,
}

// What a caller asked for. Remote_Ref is recognized only to be refused.
Sync_Request :: enum u8 {
	Omitted,
	Bundle,
	Presynced,
	Remote_Ref,
}

MAX_ROOT :: 1024

// An inline absolute path. Unused bytes stay zero.
Root :: struct {
	n:     u16,
	bytes: [MAX_ROOT]u8,
}

// Stored repository metadata. It holds only bytes, so it has no padding.
Repository :: struct {
	kind: Topic_Kind,
	mode: Sync_Mode,
	root: Root,
}

Repository_Request :: struct {
	kind: Topic_Kind,
	root: Root,
	sync: Sync_Request,
}

// The historical topic that a pristine default store starts with.
GENERAL_ID :: "topic:general"
GENERAL_TITLE :: "General"

root_string :: proc(r: ^Root) -> string {
	return string(r.bytes[:min(int(r.n), MAX_ROOT)])
}

// A complete absolute UTF-8 path of 1..MAX_ROOT bytes without NUL.
root_make :: proc(path: string) -> (r: Root, ok: bool) {
	if len(path) < 1 || len(path) > MAX_ROOT || path[0] != '/' || !utf8.valid_string(path) {return {}, false}
	for c in transmute([]u8)path {
		if c == 0 {return {}, false}
	}
	r.n = u16(copy(r.bytes[:], path))
	return r, true
}

@(private)
root_valid :: proc(r: ^Root) -> bool {
	if int(r.n) > MAX_ROOT {return false}
	if r.n == 0 {return r^ == {}}
	clean, ok := root_make(root_string(r))
	return ok && clean == r^
}

// A repository has a root and a mode. A project may have a root. No other kind
// has either.
repository_valid :: proc(r: ^Repository) -> bool {
	if r.kind > .Git_Repo || r.mode > .Pre_Synced_Checkout || !root_valid(&r.root) {return false}
	switch r.kind {
	case .Local, .General: return r.mode == .None && r.root.n == 0
	case .Project: return r.mode == .None
	case .Git_Repo: return r.mode != .None && r.root.n != 0
	}
	return false
}

@(private)
requested_mode :: proc(sync: Sync_Request) -> Sync_Mode {
	return sync == .Presynced ? Sync_Mode.Pre_Synced_Checkout : Sync_Mode.Git_Bundle_Delta
}

// Metadata of a new topic. A repository defaults to the bundle mode.
repository_create :: proc(q: Repository_Request) -> (r: Repository, why: Reason) {
	if q.sync == .Remote_Ref {return {}, .Remote_Ref_Unsupported}
	if q.kind != .Git_Repo && q.sync != .Omitted {return {}, .Not_Repository}
	r = Repository{kind = q.kind, root = q.root}
	if q.kind == .Git_Repo {r.mode = requested_mode(q.sync)}
	if !repository_valid(&r) {return {}, .Invalid}
	return r, .None
}

// Metadata after a policy replacement. Kind and root never change, and an
// omitted mode keeps the stored one.
sync_replace :: proc(current: Repository, sync: Sync_Request) -> (r: Repository, why: Reason) {
	r = current
	when MUTANT == "omitted_to_bundle" {
		if sync == .Omitted && r.kind == .Git_Repo {r.mode = .Git_Bundle_Delta}
	}
	switch sync {
	case .Omitted: return r, .None
	case .Remote_Ref: return current, .Remote_Ref_Unsupported
	case .Bundle, .Presynced:
		if current.kind != .Git_Repo {return current, .Not_Repository}
		r.mode = requested_mode(sync)
	}
	return r, .None
}
