package runhost

// Binding version 5 of the explicit prompt repair opt-in. The layout is the
// shared 232-byte binding around a version 3 run header. Its fingerprint field
// commits the full grant, route, resolved policy, replacement and revision
// bounds, step limit L, charge ceiling C and prompt limit B. A fixed manifest
// repeats those values and commits the finished header. Nothing is stored that
// names a path, a grant string or a prompt. `workflow run --prompt-limit`
// creates this binding.

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"

BINDING_MAGIC_V5 :: "NOKOHST5"
PROMPT_BINDING_PREFIX :: "noko-prompt-admission-v1/binding"
PROMPT_MANIFEST_NAME :: "prompt"
PROMPT_MANIFEST_MAGIC :: "NOKOPMF1"
PROMPT_MANIFEST_BODY :: 144
PROMPT_MANIFEST_BYTES :: PROMPT_MANIFEST_BODY + 32
// The one supported route. The value is the engine route identifier.
PROMPT_ROUTE :: 1

// Caller choices sealed at creation. A zero ceiling means the step limit.
Prompt_Config :: struct {
	stall_s: u64,
	max_replacements, max_steps, step_ceiling: u32,
	deadline_ms, prompt_limit: u64,
}

Prompt_Policy :: struct {
	header: rs.Header,
	boot: [16]u8,
	grant, field: st.Digest,
	recovery: rc.Policy,
	anchor: st.Prompt_Anchor,
	// The policy generation, derived from header.identity.policy.
	rule: Access_Rule,
}

// The monitored defaults with final_limit replaced by B.
prompt_recovery_policy :: proc(stall_s, replacements, deadline_ms, prompt_limit: u64) -> (p: rc.Policy, ok: bool) {
	if prompt_limit == 0 || prompt_limit > rc.DEFAULT_FINAL_BYTES {return {}, false}
	resolved, status := rp.request_policy(stall_s, replacements, deadline_ms)
	if status != .Ok {return {}, false}
	resolved.final_limit = prompt_limit
	if !rc.policy_valid(resolved) {return {}, false}
	return resolved, true
}

@(private)
prompt_field :: proc(grant: st.Digest, p: rc.Policy, limit, ceiling: u32) -> st.Digest {
	g := grant
	digest := rc.policy_digest(p)
	buf: [len(PROMPT_BINDING_PREFIX) + 32 + 32 + 4 + 4 + 4 + 4 + 4 + 8]u8
	n := copy(buf[:], PROMPT_BINDING_PREFIX)
	n += copy(buf[n:], g[:])
	n += copy(buf[n:], digest[:])
	put_le(buf[n:n + 4], PROMPT_ROUTE)
	put_le(buf[n + 4:n + 8], u64(p.max_replacements))
	put_le(buf[n + 8:n + 12], st.PROMPT_MAX_REVISION)
	put_le(buf[n + 12:n + 16], u64(limit))
	put_le(buf[n + 16:n + 20], u64(ceiling))
	put_le(buf[n + 20:n + 28], p.final_limit)
	return sha256(buf[:])
}

@(private)
prompt_manifest_encode :: proc(p: Prompt_Policy) -> (out: [PROMPT_MANIFEST_BYTES]u8, ok: bool) {
	encoded := st.encode_prompt_header(p.header) or_return
	grant := p.grant
	digest := rc.policy_digest(p.recovery)
	copy(out[0:8], PROMPT_MANIFEST_MAGIC)
	put_le(out[8:10], 1)
	copy(out[12:44], encoded[112:144])
	copy(out[44:76], grant[:])
	copy(out[76:108], digest[:])
	put_le(out[108:112], PROMPT_ROUTE)
	put_le(out[112:116], u64(p.recovery.max_replacements))
	put_le(out[116:120], st.PROMPT_MAX_REVISION)
	put_le(out[120:124], u64(p.header.limit))
	put_le(out[124:128], u64(p.anchor.step_ceiling))
	put_le(out[128:136], p.recovery.final_limit)
	put_le(out[136:144], p.header.stall_ms)
	sum := sha256(out[:PROMPT_MANIFEST_BODY])
	copy(out[PROMPT_MANIFEST_BODY:], sum[:])
	return out, true
}

@(private)
prompt_anchor_of :: proc(manifest: []u8, p: rc.Policy, ceiling: u32) -> (a: st.Prompt_Anchor) {
	copy(a.manifest[:], manifest[PROMPT_MANIFEST_BODY:])
	a.final_limit = p.final_limit
	a.step_ceiling = ceiling
	a.max_replacements = p.max_replacements
	return
}

// Seal every value for a new run. identity carries the run and definition. The
// policy digest of the header is derived here.
prompt_seal_policy :: proc(run_id: u64, definition, grant: st.Digest, boot: [16]u8, now_ms: u64, cfg: Prompt_Config) -> (p: Prompt_Policy, ok: bool) {
	ceiling := cfg.step_ceiling == 0 ? cfg.max_steps : cfg.step_ceiling
	if cfg.max_steps == 0 || ceiling < cfg.max_steps || ceiling > fr.MAX_BUDGET || grant == (st.Digest{}) {
		return {}, false
	}
	p.recovery = prompt_recovery_policy(cfg.stall_s, u64(cfg.max_replacements), cfg.deadline_ms, cfg.prompt_limit) or_return
	p.boot = boot
	p.grant = grant
	p.field = prompt_field(grant, p.recovery, cfg.max_steps, ceiling)
	p.header = {
		identity = {run_id = run_id, definition = definition},
		limit = cfg.max_steps, start_ms = now_ms, deadline_ms = cfg.deadline_ms,
		stall_ms = p.recovery.stall_ms, monitored = true, prompt_retry = true,
	}
	p.rule = ACCESS_CREATE_RULE
	p.header.identity.policy = policy_digest(p.field, boot, cfg.max_steps, now_ms, cfg.deadline_ms, p.recovery.stall_ms, p.rule)
	if !rs.header_valid(p.header) {return {}, false}
	p.anchor.step_ceiling = ceiling
	manifest := prompt_manifest_encode(p) or_return
	p.anchor = prompt_anchor_of(manifest[:], p.recovery, ceiling)
	return p, true
}

binding_is_v5 :: proc(bytes: []u8) -> bool {
	return len(bytes) == BINDING_BYTES && string(bytes[:8]) == BINDING_MAGIC_V5
}

@(private)
build_binding_v5 :: proc(p: Prompt_Policy) -> (out: [BINDING_BYTES]u8, ok: bool) {
	encoded := st.encode_prompt_header(p.header) or_return
	boot := p.boot
	field := p.field
	copy(out[:8], BINDING_MAGIC_V5)
	copy(out[8:8 + st.HEADER_BYTES], encoded[:])
	copy(out[152:168], boot[:])
	copy(out[168:200], field[:])
	digest := sha256(out[:200])
	copy(out[200:], digest[:])
	return out, true
}

// The binding and manifest must reproduce each other exactly. Every value is
// rebuilt and re-encoded, so a changed byte in either file is refused.
@(private)
prompt_open_policy :: proc(binding, manifest: []u8) -> (p: Prompt_Policy, ok: bool) {
	if !binding_is_v5(binding) || len(manifest) != PROMPT_MANIFEST_BYTES {return {}, false}
	p.header = st.decode_prompt_header(binding[8:8 + st.HEADER_BYTES]) or_return
	copy(p.boot[:], binding[152:168])
	copy(p.field[:], binding[168:200])
	copy(p.grant[:], manifest[44:76])
	replacements := u64(prompt_le(manifest[112:116]))
	ceiling := u32(prompt_le(manifest[124:128]))
	limit := prompt_le(manifest[128:136])
	if p.header.stall_ms % 1000 != 0 || ceiling < p.header.limit || ceiling > fr.MAX_BUDGET ||
	   p.grant == (st.Digest{}) {return {}, false}
	p.recovery = prompt_recovery_policy(p.header.stall_ms / 1000, replacements, p.header.deadline_ms, limit) or_return
	h := p.header
	if p.field != prompt_field(p.grant, p.recovery, h.limit, ceiling) {
		return {}, false
	}
	matched := false
	for rule in ([2]Access_Rule{.Node_Access_V2, .Locked_V1}) {
		if h.identity.policy == policy_digest(p.field, p.boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms, rule) {
			p.rule, matched = rule, true
			break
		}
	}
	if !matched {return {}, false}
	p.anchor.step_ceiling = ceiling
	want := prompt_manifest_encode(p) or_return
	for b, i in want {
		if b != manifest[i] {return {}, false}
	}
	rebuilt := build_binding_v5(p) or_return
	for b, i in rebuilt {
		if b != binding[i] {return {}, false}
	}
	p.anchor = prompt_anchor_of(manifest, p.recovery, ceiling)
	return p, true
}

@(private)
prompt_le :: proc(src: []u8) -> (v: u64) {
	for b, i in src {
		v |= u64(b) << uint(8 * i)
	}
	return
}
