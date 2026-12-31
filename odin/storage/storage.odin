// Pure grant and request decisions for `noko storage`.
// See docs/migration/noko-storage-soko.md. No process, file, HTTP or provider imports.
package storage

Verb :: enum u8 {
	Put,
	Get,
	Head,
	List,
	Delete,
}

Verbs :: bit_set[Verb;u8]

MAX_CONTENT :: 1 << 20
MAX_NAME :: 1024
MAX_COMPONENTS :: 64
MAX_PAGE :: 100
// Fixed relative child of the granted directory, shared with the worker preflight.
STORE_CHILD :: "store"
// Segments starting with this text are reserved for staging files.
RESERVED_SEGMENT :: ".soko"

Decision :: enum u8 {
	Allow,
	Not_Live,
	Stopped,
	Already_Started,
	Wrong_Owner,
	Wrong_Generation,
	Wrong_Bucket,
	Verb_Denied,
	Bad_Name,
	Outside_Prefix,
	Bad_Length,
	Too_Large,
	Bad_Limit,
}

// The grant is trusted launcher data. The prefix ends in one slash.
Grant :: struct {
	bucket:     string,
	prefix:     string,
	verbs:      Verbs,
	max_bytes:  int,
	owner:      u64,
	generation: u64,
	live:       bool,
}

// A request is untrusted. For list the name is the listing prefix.
Request :: struct {
	bucket:     string,
	name:       string,
	verb:       Verb,
	length:     int,
	limit:      int,
	owner:      u64,
	generation: u64,
}

// One attempt starts at most once and a stopped attempt never starts.
Attempt :: struct {
	stopped: bool,
	starts:  int,
}

segment_ok :: proc(seg: string) -> bool {
	if len(seg) == 0 || seg == "." || seg == ".." {
		return false
	}
	if len(seg) >= len(RESERVED_SEGMENT) && seg[:len(RESERVED_SEGMENT)] == RESERVED_SEGMENT {
		return false
	}
	for c in transmute([]u8)seg {
		switch c {
		case 'a' ..= 'z', '0' ..= '9', '.', '_', '-':
		case:
			return false
		}
	}
	return true
}

// A key has no trailing slash. A directory name ends in exactly one slash.
valid_name :: proc(s: string, directory: bool) -> bool {
	if len(s) == 0 || len(s) > MAX_NAME {
		return false
	}
	body := s
	if directory {
		if len(s) < 2 || s[len(s) - 1] != '/' {
			return false
		}
		body = s[:len(s) - 1]
	}
	count := 0
	start := 0
	for i in 0 ..= len(body) {
		if i == len(body) || body[i] == '/' {
			if !segment_ok(body[start:i]) {
				return false
			}
			count += 1
			if count > MAX_COMPONENTS {
				return false
			}
			start = i + 1
		}
	}
	return true
}

// Byte prefix ownership. Both names are valid, so the slash makes it segment exact.
// A key must extend the prefix. A listing prefix may equal it.
owns :: proc(prefix, name: string, strict: bool) -> bool {
	if len(name) < len(prefix) || (strict && len(name) == len(prefix)) {
		return false
	}
	return name[:len(prefix)] == prefix
}

content_cap :: proc(g: Grant) -> int {
	return max(0, min(MAX_CONTENT, g.max_bytes))
}

admit :: proc(g: Grant, r: Request) -> Decision {
	if !g.live {
		return .Not_Live
	}
	if g.owner != r.owner {
		return .Wrong_Owner
	}
	if g.generation != r.generation {
		return .Wrong_Generation
	}
	if g.bucket != r.bucket {
		return .Wrong_Bucket
	}
	if r.verb not_in g.verbs {
		return .Verb_Denied
	}
	if !valid_name(g.prefix, true) {
		return .Bad_Name
	}
	listing := r.verb == .List
	if !valid_name(r.name, listing) {
		return .Bad_Name
	}
	if !owns(g.prefix, r.name, !listing) {
		return .Outside_Prefix
	}
	if r.verb == .Put {
		if r.length < 0 {
			return .Bad_Length
		}
		if r.length > content_cap(g) {
			return .Too_Large
		}
	} else if r.length != 0 {
		return .Bad_Length
	}
	if listing {
		if r.limit < 1 || r.limit > MAX_PAGE {
			return .Bad_Limit
		}
	} else if r.limit != 0 {
		return .Bad_Limit
	}
	return .Allow
}

// The single start decision. Only an admitted first start counts.
start :: proc(a: ^Attempt, g: Grant, r: Request) -> Decision {
	if a.stopped {
		return .Stopped
	}
	if a.starts != 0 {
		return .Already_Started
	}
	d := admit(g, r)
	if d == .Allow {
		a.starts += 1
	}
	return d
}

stop :: proc(a: ^Attempt) {
	a.stopped = true
}
