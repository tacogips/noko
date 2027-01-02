// Pure typed local work deliverables. This package holds the closed typed
// value, its strict decoder, the deterministic projection collector and the
// association decision against a validated workboard image. It has no file,
// environment, clock, database or host import. A deliverable is local evidence
// bound to one accepted delivery. It never proves a remote publication.
package workdeliverables

import wb "../workboard"

MAX_META :: 16 * 1024
MAX_DEPTH :: 16
MAX_ENTRIES :: 256
MAX_FILES :: 16
MAX_BUNDLE_BYTES :: 524288
MAX_PAYLOAD :: wb.MAX_TEXT
MAX_ROWS :: 4096
MAX_PAGE :: 32
MAX_PROJECTION_OUTPUT :: 64 * 1024

Digest :: wb.Digest

Reason :: enum u8 {
	None,
	Invalid,
	Denied,
	Stale,
	Absent,
	Busy,
	Limit,
	Corrupt,
	IO,
	Indeterminate,
	Unsafe,
	Out_Of_Memory,
	Foreign,
	Unsupported,
}

reason_slug :: proc "contextless" (r: Reason) -> string {
	switch r {
	case .None: return "none"
	case .Invalid: return "invalid"
	case .Denied: return "denied"
	case .Stale: return "stale"
	case .Absent: return "absent"
	case .Busy: return "busy"
	case .Limit: return "limit"
	case .Corrupt: return "corrupt"
	case .IO: return "io"
	case .Indeterminate: return "indeterminate"
	case .Unsafe: return "unsafe"
	case .Out_Of_Memory: return "out_of_memory"
	case .Foreign: return "foreign_store"
	case .Unsupported: return "unsupported"
	}
	return "invalid"
}

Kind :: enum u8 {
	Repository = 1,
	Document,
	Artifact_Bundle,
	Local_Only,
}

kind_tag :: proc "contextless" (k: Kind) -> string {
	switch k {
	case .Repository: return "repository"
	case .Document: return "document"
	case .Artifact_Bundle: return "artifactBundle"
	case .Local_Only: return "localOnly"
	}
	return ""
}

kind_parse :: proc "contextless" (tag: string) -> (Kind, bool) {
	for k in Kind {
		if kind_tag(k) == tag {return k, true}
	}
	return .Repository, false
}

// The parent identity of a deliverable. Every field comes from handover
// inspection and is checked again against the confirmed board.
Fence :: struct {
	topic:      wb.Topic_ID,
	task:       wb.Task_ID,
	revision:   u64,
	generation: u64,
	attempt:    u64,
	delivery:   Digest,
	accept:     Digest,
}
