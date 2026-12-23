package localconfig

import ca "../configadmin"

// Local profile settings for Noko: a typed, bounded, strictly admitted
// key=value file under ROOT/NAME/settings. The package is independent of the
// CLI, provider launch profiles and runhost. Pure admission and revision
// decisions live in pure.odin; private descriptor I/O lives in fs_darwin.odin.

MAX_SETTINGS_BYTES :: 4096
MAX_PATH_BYTES :: 1023
MAX_NAME :: 32
MAX_LEAF :: 32
// Longest derived suffix after ROOT: "/" NAME "/" plus a leaf or staging name.
STAGING_SLACK :: 40

DEFAULT_RUN_STORE :: "runs"
DEFAULT_ARTIFACT_ROOT :: "artifacts"
SETTINGS_NAME :: "settings"

Reason :: enum u8 {
	None,
	Bad_Locator, // ROOT is not an admitted absolute spelling
	Bad_Profile, // NAME is not an admitted profile name
	Bad_Key,
	Bad_Value,
	Bad_Revision, // expected revision is not canonical decimal 1..u64 max
	Missing,
	Invalid, // present but malformed, unknown, duplicate, oversized or conflicting
	Unsafe, // links, ownership, permissions, ACL, aliasing
	Exists, // init target already present
	Stale, // expected revision differs from the stored one
	Exhausted, // revision cannot be incremented
	Rollback, // reload saw an older revision or a changed equal revision
	Busy, // exclusive lock not obtained
	IO,
	Uncertain, // renamed, but the directory sync failed
}

reason_text :: proc(r: Reason) -> string {
	switch r {
	case .None: return "ok"
	case .Bad_Locator: return "bad_locator"
	case .Bad_Profile: return "bad_profile"
	case .Bad_Key: return "bad_key"
	case .Bad_Value: return "bad_value"
	case .Bad_Revision: return "bad_revision"
	case .Missing: return "missing"
	case .Invalid: return "invalid"
	case .Unsafe: return "unsafe"
	case .Exists: return "exists"
	case .Stale: return "stale_revision"
	case .Exhausted: return "revision_exhausted"
	case .Rollback: return "rollback"
	case .Busy: return "busy"
	case .IO: return "io_error"
	case .Uncertain: return "uncertain_durability"
	}
	return "io_error"
}

// Meaningful process exit status: 0 success, 2 usage or locator syntax,
// 3 stale or existing target, 1 everything else.
reason_exit :: proc(r: Reason) -> int {
	switch r {
	case .None: return 0
	case .Bad_Locator, .Bad_Profile, .Bad_Key, .Bad_Value, .Bad_Revision: return 2
	case .Exists, .Stale: return 3
	case .Missing, .Invalid, .Unsafe, .Exhausted, .Rollback, .Busy, .IO, .Uncertain: return 1
	}
	return 1
}

// A bounded value copy of one data-directory leaf name. n == 0 means the
// documented default applies.
Leaf :: struct {
	buf: [MAX_LEAF]u8,
	n:   u8,
}

// The stored appearance choice. Unset means the line is absent and reads as
// system. An explicit system stays stored.
Color :: enum u8 {
	Unset,
	Light,
	Dark,
	System,
}

// The optional administrative extension record, stored as one "admin=" line.
// Unused bytes stay zero so whole Settings values remain comparable.
Admin_Blob :: struct {
	buf: [ca.MAX_RECORD_BYTES]u8,
	n:   u16,
}

admin_string :: proc(b: ^Admin_Blob) -> string {
	return string(b.buf[:b.n])
}

Settings :: struct {
	revision:      u64,
	run_store:     Leaf,
	artifact_root: Leaf,
	color:         Color,
	admin:         Admin_Blob,
}

Key :: enum u8 {
	None,
	Run_Store,
	Artifact_Root,
}

Source :: enum u8 {
	Default,
	Settings,
}

// A locator owns bounded copies of its spelling, so it never aliases caller
// memory. A zero Locator is not admitted.
Locator :: struct {
	root:   [MAX_PATH_BYTES]u8,
	root_n: u16,
	name:   [MAX_NAME]u8,
	name_n: u8,
	valid:  bool,
}

locator_root :: proc(l: ^Locator) -> string {
	return string(l.root[:l.root_n])
}

locator_name :: proc(l: ^Locator) -> string {
	return string(l.name[:l.name_n])
}

leaf_string :: proc(l: ^Leaf) -> string {
	return string(l.buf[:l.n])
}

// Effective leaf and its source. The result aliases the Settings value or a
// constant; copy it before the Settings goes away.
effective :: proc(s: ^Settings, key: Key) -> (leaf: string, source: Source) {
	l := &s.run_store
	def := DEFAULT_RUN_STORE
	if key == .Artifact_Root {
		l = &s.artifact_root
		def = DEFAULT_ARTIFACT_ROOT
	}
	if l.n == 0 {return def, .Default}
	return leaf_string(l), .Settings
}

// An admitted snapshot is a complete value; State publishes whole snapshots.
Snapshot :: struct {
	settings: Settings,
}

// Process-local state bound to one locator. It starts empty; reopen starts
// empty again. There is no global cache and no persisted fallback.
State :: struct {
	locator:  Locator,
	admitted: bool,
	snapshot: Snapshot,
}
