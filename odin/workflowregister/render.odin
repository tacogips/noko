package workflowregister

// Deterministic output. JSON keys are written in sorted order.

import "core:strings"

@(private)
json_string :: proc(out: ^strings.Builder, value: string) {
	digits := "0123456789abcdef"
	strings.write_byte(out, '"')
	for i in 0 ..< len(value) {
		c := value[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(out, '\\')
			strings.write_byte(out, c)
		case c < 0x20:
			strings.write_string(out, `\u00`)
			strings.write_byte(out, digits[c >> 4])
			strings.write_byte(out, digits[c & 15])
		case:
			strings.write_byte(out, c)
		}
	}
	strings.write_byte(out, '"')
}

register_render :: proc(out: ^strings.Builder, format: Output, id, digest: string, revision: i64) {
	if format == .Text {
		strings.write_string(out, id)
		strings.write_byte(out, '\n')
		return
	}
	strings.write_string(out, `{"digest":`)
	json_string(out, digest)
	strings.write_string(out, `,"id":`)
	json_string(out, id)
	strings.write_string(out, `,"revision":`)
	strings.write_i64(out, revision)
	strings.write_string(out, `,"workflow_id":`)
	json_string(out, id)
	strings.write_string(out, "}\n")
}

// expected_digest and operator_reason are null when empty.
Self_Improve_Report :: struct {
	base_revision, change_set_id, expected_digest, operator_reason: string,
	proposal_id, reason, source_session_id, status:                 string,
	replayed:                                                       bool,
}

@(private)
json_nullable :: proc(out: ^strings.Builder, value: string) {
	if value == "" {
		strings.write_string(out, "null")
		return
	}
	json_string(out, value)
}

self_improve_render :: proc(out: ^strings.Builder, r: Self_Improve_Report) {
	strings.write_string(out, `{"baseRevision":`)
	json_string(out, r.base_revision)
	strings.write_string(out, `,"changeSetId":`)
	json_string(out, r.change_set_id)
	strings.write_string(out, `,"expectedDigest":`)
	json_nullable(out, r.expected_digest)
	strings.write_string(out, `,"operatorReason":`)
	json_nullable(out, r.operator_reason)
	strings.write_string(out, `,"proposalId":`)
	json_string(out, r.proposal_id)
	strings.write_string(out, `,"reason":`)
	json_nullable(out, r.reason)
	strings.write_string(out, `,"replayed":`)
	strings.write_string(out, "true" if r.replayed else "false")
	strings.write_string(out, `,"sourceSessionId":`)
	json_string(out, r.source_session_id)
	strings.write_string(out, `,"status":`)
	json_string(out, r.status)
	strings.write_string(out, "}\n")
}
