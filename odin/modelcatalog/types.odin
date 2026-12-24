// Legacy `model list` and `model show` decisions. Pure. Nothing here performs
// IO, reads the environment or starts a process. The only input is a checked
// provider snapshot or explicit candidates.
package modelcatalog

import pv "../providers"

// Declaration order is precedence order. Later sources win a row.
Source :: enum u8 {
	Default,
	Manifest,
	Reported,
	Custom,
}

Sources :: bit_set[Source]

MAX_EFFORTS :: 4
// Bound checked before any allocation.
MAX_CANDIDATES :: pv.MAX_VIEW * pv.MAX_VIEW_MODELS * 2 + MAX_REPORTED
// Fetched lists the host may add: 14 routes of 1024 models.
MAX_REPORTED :: 14 * 1024

Option :: struct {
	name, value: string,
}

// One public row. Strings and the options slice borrow the candidate inputs.
Entry :: struct {
	backend:      pv.Driver,
	id:           string,
	label:        string,
	effort_count: int,
	efforts:      [MAX_EFFORTS]string,
	options:      []Option, // sorted by name, unique names
	sources:      Sources,  // supplied tags, plus the layer after a merge
}

// One input row and the layer that supplied it.
Candidate :: struct {
	using entry: Entry,
	layer:       Source,
}

Reason :: enum u8 {
	None,
	Provider_Invalid,
	Provider_Unknown,
	Model_Unknown,
	Too_Many,
	Memory,
}

reason_text :: proc "contextless" (r: Reason) -> string {
	switch r {
	case .None: return "ok"
	case .Provider_Invalid: return "provider_instance_invalid"
	case .Provider_Unknown: return "provider_unknown"
	case .Model_Unknown: return "model_unknown"
	case .Too_Many: return "catalog_bound"
	case .Memory: return "out_of_memory"
	}
	return "out_of_memory"
}

reason_exit :: proc "contextless" (r: Reason) -> int {
	#partial switch r {
	case .None: return 0
	case .Provider_Invalid: return 2
	}
	return 1
}
