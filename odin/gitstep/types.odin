// Package gitstep holds the pure rules of the two git step operations
// (docs/migration/noko-git-steps.md): input, repository and user configuration,
// URL and helper admission, the decision tables and the rendered results. It
// runs no program and reads no file.
package gitstep

// The check driver sets it so that a local bare repository can be a remote.
// noko is never built with it.
LOCAL_REMOTES :: #config(GITSTEP_LOCAL_REMOTES, false)

MAX_FILES      :: 2048
MAX_PATH       :: 1023
MAX_MESSAGE    :: 4096
MAX_RESULT     :: 65536
MAX_EVIDENCE   :: 192
MAX_CONFIG     :: 65536
MAX_OUTPUT     :: 1 << 20
MAX_URL        :: 2048
MAX_FILE_BYTES :: 64 << 20
STEP_MS        :: 300_000
SETTLE_MS      :: 10_000
TOKEN_BYTES    :: 32

Op :: enum u8 {Commit, Push}

// None is success. Every other value is shown to the user as a fixed word.
Reason :: enum u8 {
	None, Git, Repository, Repository_Config, Identity, Input, Message, Files, No_Commit, Detached, Locked,
	Staged, Index, Filter, File, Changed, Unchanged, Ref_Update, Moved, Index_Not_Updated, Too_Large, Timeout,
	Expected_Commit, No_Upstream, Remote_Url, User_Config, Credentials, Remote_Unreachable, Diverged, Rejected,
	Memory, // never rendered: the host reports the attempt as lost
}

op_id :: proc "contextless" (op: Op) -> string {
	switch op {
	case .Commit: return "noko/git-commit"
	case .Push:   return "noko/git-push"
	}
	return ""
}

op_of :: proc "contextless" (id: string) -> (Op, bool) {
	for op in Op {
		if op_id(op) == id {return op, true}
	}
	return .Commit, false
}

reason_name :: proc "contextless" (r: Reason) -> string {
	switch r {
	case .None:               return "none"
	case .Git:                return "git"
	case .Repository:         return "repository"
	case .Repository_Config:  return "repository_config"
	case .Identity:           return "identity"
	case .Input:              return "input"
	case .Message:            return "message"
	case .Files:              return "files"
	case .No_Commit:          return "no_commit"
	case .Detached:           return "detached"
	case .Locked:             return "locked"
	case .Staged:             return "staged"
	case .Index:              return "index"
	case .Filter:             return "filter"
	case .File:               return "file"
	case .Changed:            return "changed"
	case .Unchanged:          return "unchanged"
	case .Ref_Update:         return "ref_update"
	case .Moved:              return "moved"
	case .Index_Not_Updated:  return "index_not_updated"
	case .Too_Large:          return "too_large"
	case .Timeout:            return "timeout"
	case .Expected_Commit:    return "expected_commit"
	case .No_Upstream:        return "no_upstream"
	case .Remote_Url:         return "remote_url"
	case .User_Config:        return "user_config"
	case .Credentials:        return "credentials"
	case .Remote_Unreachable: return "remote_unreachable"
	case .Diverged:           return "diverged"
	case .Rejected:           return "rejected"
	case .Memory:             return "memory"
	}
	return "git"
}

// An object name: 40 (SHA-1) or 64 (SHA-256) lowercase hex digits.
Oid :: struct {data: [64]u8, n: u8}

oid_parse :: proc "contextless" (s: string) -> (Oid, bool) {
	o: Oid
	if len(s) != 40 && len(s) != 64 {return o, false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9', 'a' ..= 'f': o.data[i] = s[i]
		case: return {}, false
		}
	}
	o.n = u8(len(s))
	return o, true
}

// lifetime: the result borrows o.
oid_text :: proc(o: ^Oid) -> string {
	return string(o.data[:o.n])
}
