package flowcore

import fr "result"

// The run rules of node kinds (docs/migration/noko-data-steps.md section 4).
// The switch is exhaustive on purpose: the compiler reports a kind without a row.

Repeat_Rule :: enum u8 {Never, Declared, Always}

Kind_Traits :: struct {
	input:     bool, // receives the flowplan projection
	recorded:  bool, // runs on the effect pool; its text is a result blob
	evidence:  bool, // a failure may store a text
	versioned: bool, // needs journal header version 4
	repeat:    Repeat_Rule,
	limit:     int, // result bytes outside a fan-out wave
}

MAX_RESULT_BYTES :: fr.MAX_RESULT_BYTES

kind_traits :: proc "contextless" (k: Node_Kind) -> Kind_Traits {
	switch k {
	case .Literal, .Pass, .Fail: return {}
	case .Agent:   return {input = true, recorded = true, limit = MAX_TEXT_BYTES}
	case .Command: return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = MAX_TEXT_BYTES}
	case .Sleep:   return {recorded = true, versioned = true, repeat = .Always, limit = MAX_TEXT_BYTES}
	case .Data:    return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Always, limit = MAX_RESULT_BYTES}
	case .Container: return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = MAX_TEXT_BYTES}
	case .Records: return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = MAX_RESULT_BYTES}
	// Declared, not Always: it has outside effects and repeats only because it reconciles.
	case .Git:     return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = MAX_RESULT_BYTES}
	case .Plugin:  return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = fr.PLUGIN_LIMIT}
	case .Workflow: return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Always, limit = MAX_RESULT_BYTES}
	}
	return {}
}

// A fan-out worker keeps 4096 bytes: item buffers and the join bound depend on it.
result_limit :: proc "contextless" (k: Node_Kind, wave: u32) -> int {
	limit := kind_traits(k).limit
	return min(limit, MAX_TEXT_BYTES) if wave != 0 else limit
}

result_valid :: proc(k: Node_Kind, wave: u32, t: []u8) -> bool {
	return text_ok(t, result_limit(k, wave))
}

// A run of this plan writes version 4 records.
plan_versioned :: proc(p: ^Plan) -> bool {
	return p.versioned > 0
}
