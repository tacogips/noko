package providers

// Pure local provider metadata. Nothing here performs IO, reads the
// environment or starts a process. Values are bounded and copy by value, so a
// Snapshot owns everything it names and never aliases caller memory.

MAX_ID :: 64
MAX_MODEL :: 256
MAX_LABEL :: 128
MAX_ENV :: 64
MAX_CUSTOM :: 32
MAX_REGISTRATIONS :: 32
BUILTIN_COUNT :: 13
MAX_VIEW :: BUILTIN_COUNT + MAX_REGISTRATIONS
MAX_VIEW_MODELS :: MAX_CUSTOM + 1
// Stored revisions are SQLite signed integers.
MAX_REVISION :: u64(max(i64))

// Bounded text. Unused bytes stay zero so values compare with ==.
Text :: struct {
	buf: [MAX_MODEL]u8,
	n:   u16,
}

text_make :: proc "contextless" (s: string) -> (t: Text, ok: bool) {
	if len(s) > MAX_MODEL {return {}, false}
	copy(t.buf[:], s)
	t.n = u16(len(s))
	return t, true
}

// The result borrows t.
text_of :: proc "contextless" (t: ^Text) -> string {
	return string(t.buf[:t.n])
}

Models :: struct {
	count: int,
	items: [MAX_CUSTOM]Text,
}

Registration :: struct {
	id:     Text,
	driver: Driver,
	env:    Text, // symbolic environment name, never dereferenced
	custom: Models,
	label:  Text, // public display label, empty when absent
}

// What one passive observation says. None means no observation was taken.
// Only Configured is positive, and it says locally configured, not reachable
// and not authenticated.
Availability :: enum u8 {
	None,
	Unknown,
	Configured,
	Unavailable,
	Failed,
}

Observation :: struct {
	id:     Text,
	driver: Driver,
	state:  Availability,
	at:     i64,
}

// One namespace at one revision. Registrations are sorted by bytewise ID.
Snapshot :: struct {
	// Configured default model per driver, supplied by the host after each load.
	// Not stored, not part of the revision and not compared by any store.
	defaults:  [Driver]Text,
	revision:  u64,
	reg_count: int,
	regs:      [MAX_REGISTRATIONS]Registration,
	obs_count: int,
	obs:       [MAX_VIEW]Observation,
}

Op :: enum u8 {
	List,
	Show,
	Add,
	Update,
	Refresh,
	Remove,
}

Grant :: bit_set[Op]

// One checked request. reports is borrowed for the call.
Command :: struct {
	op:         Op,
	grant:      Grant,
	expected:   u64,
	id:         Text, // empty only for List and for Refresh of every entry
	driver:     Driver,
	has_env:    bool,
	env:        Text,
	has_custom: bool,
	custom:     Models,
	has_label:  bool,
	label:      Text,
	// A typed update keeps the registered driver and refuses a different one.
	keep_driver: bool,
	reports:    []Observation,
}

Reason :: enum u8 {
	None,
	Bad_Value,
	Bad_Revision,
	Bad_Locator,
	Bad_Profile,
	Forbidden,
	Stale,
	Exhausted,
	Exists,
	Reserved,
	Missing,
	Full,
	Mismatch,
	Source,
	Invalid,
	Unsafe,
	Busy,
	IO,
	Uncertain,
	Unsupported,
}

reason_text :: proc "contextless" (r: Reason) -> string {
	switch r {
	case .None: return "ok"
	case .Bad_Value: return "bad_value"
	case .Bad_Revision: return "bad_revision"
	case .Bad_Locator: return "bad_locator"
	case .Bad_Profile: return "bad_profile"
	case .Forbidden: return "forbidden"
	case .Stale: return "stale_revision"
	case .Exhausted: return "revision_exhausted"
	case .Exists: return "exists"
	case .Reserved: return "reserved"
	case .Missing: return "missing"
	case .Full: return "full"
	case .Mismatch: return "mismatch"
	case .Source: return "source_unreadable"
	case .Invalid: return "invalid"
	case .Unsafe: return "unsafe"
	case .Busy: return "busy"
	case .IO: return "io_error"
	case .Uncertain: return "uncertain_durability"
	case .Unsupported: return "unsupported"
	}
	return "io_error"
}

// 0 success, 2 usage, 3 stale or existing, 1 everything else.
reason_exit :: proc "contextless" (r: Reason) -> int {
	#partial switch r {
	case .None: return 0
	case .Bad_Value, .Bad_Revision, .Bad_Locator, .Bad_Profile: return 2
	case .Exists, .Stale: return 3
	}
	return 1
}

availability_text :: proc "contextless" (a: Availability) -> string {
	switch a {
	case .None: return ""
	case .Unknown: return "unknown"
	case .Configured: return "configured"
	case .Unavailable: return "unavailable"
	case .Failed: return "failed"
	}
	return ""
}

// Safe fixed failure codes. No backend text is ever retained.
failure_text :: proc "contextless" (a: Availability) -> string {
	#partial switch a {
	case .Unavailable: return "declared_unavailable"
	case .Failed: return "observation_failed"
	}
	return ""
}
