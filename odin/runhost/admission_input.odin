package runhost

// Pure inputs of the RC3 explicit repair: the fixed local handover assembly
// and the versioned commitment over the whole supplied grant. Neither stores
// text or grant strings. No launch path calls these yet.

import fr "../flowrun"
import rp "../runprogress"
import "core:crypto/sha2"
import "core:strings"
import "core:unicode/utf8"

ADMISSION_GRANT_PREFIX :: "noko-prompt-admission-v1/grant"
HANDOVER_LOCAL_OVERFLOW :: "[local handover: local overflow]\n"
HANDOVER_PROVIDER_REFUSAL :: "[local handover: provider refusal]\n"

// Write the handover line and the replacement into caller storage. Nothing is
// trimmed to fit and nothing is written on refusal. The result borrows dst.
assemble_repair :: proc(dst: []u8, rejection: rp.Rejection, text: string) -> (assembled: string, ok: bool) {
	line: string
	switch rejection {
	case .None:
		return "", false
	case .Local_Overflow:
		line = HANDOVER_LOCAL_OVERFLOW
	case .Provider_Refusal:
		line = HANDOVER_PROVIDER_REFUSAL
	}
	if len(text) > fr.MAX_TEXT_BYTES - len(line) || len(line) + len(text) > len(dst) {
		return "", false
	}
	if !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 || len(strings.trim_space(text)) == 0 {
		return "", false
	}
	n := copy(dst, line)
	n += copy(dst[n:], text)
	return string(dst[:n]), true
}

@(private = "file")
grant_field :: proc(ctx: ^sha2.Context_256, value: string) {
	size: [8]u8
	put_le(size[:], u64(len(value)))
	sha2.update(ctx, size[:])
	sha2.update(ctx, transmute([]u8)value)
}

// Commitment over every field of a one-shot Claude Code grant, including route
// and effort that the legacy fingerprint omits. Other routes and noncanonical
// inactive fields are refused. The child mode is committed.
admission_grant_commitment :: proc(grant: fr.Grant) -> (out: [32]u8, ok: bool) {
	if grant.route != .Claude_Code || grant.standalone.active ||
	   len(grant.standalone.node_id) != 0 || len(grant.standalone.model) != 0 {
		return {}, false
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	grant_field(&ctx, ADMISSION_GRANT_PREFIX)
	grant_field(&ctx, grant.executable)
	grant_field(&ctx, grant.working_dir)
	grant_field(&ctx, grant.home)
	grant_field(&ctx, grant.model)
	flags := [3]u8{u8(grant.route), u8(grant.effort_medium), u8(grant.child_per_dispatch)}
	sha2.update(&ctx, flags[:])
	sha2.final(&ctx, out[:])
	return out, true
}
