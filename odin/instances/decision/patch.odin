package instancedecision

// Pure partial-update decisions of one instance definition
// (docs/migration/noko-instance-console-authority.md, "Wire and visibility").
// The environment map is a bounded value without allocation. Records are
// `name NUL value NUL` in bytewise name order. Values are private. No storage,
// transport or IO.

ENV_MAX :: 16
ENV_NAME_BYTES :: 64
ENV_BYTES :: 2048

// The requested workflow selector stored beside a definition. It is separate
// from the instance partition Scope.
Workflow_Scope :: enum u8 {
	Auto,
	User,
	Project,
}

Env_Var :: struct {
	name, value: string,
}

Env :: struct {
	used:  u16,
	count: u8,
	b:     [ENV_BYTES]u8,
}

env_name_ok :: proc "contextless" (s: string) -> bool {
	return len(s) <= ENV_NAME_BYTES && identifier_ok(s)
}

// An ASCII identifier of any length.
identifier_ok :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || (s[0] >= '0' && s[0] <= '9') { return false }
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
		case: return false
		}
	}
	return true
}

@(private)
env_value_ok :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 { return false }
	}
	return true
}

// A patch has valid unique names and values without NUL.
env_patch_ok :: proc "contextless" (patch: []Env_Var) -> bool {
	if len(patch) > ENV_MAX { return false }
	for entry, i in patch {
		if !env_name_ok(entry.name) || !env_value_ok(entry.value) { return false }
		for other in patch[:i] {
			if other.name == entry.name { return false }
		}
	}
	return true
}

// Iterate from at = 0. The strings borrow env.
env_next :: proc "contextless" (env: ^Env, at: ^int) -> (entry: Env_Var, ok: bool) {
	used := int(env.used)
	if at^ >= used { return {}, false }
	start := at^
	end := start
	for end < used && env.b[end] != 0 { end += 1 }
	value_start := end + 1
	value_end := value_start
	for value_end < used && env.b[value_end] != 0 { value_end += 1 }
	if value_end >= used { return {}, false }
	entry = {string(env.b[start:end]), string(env.b[value_start:value_end])}
	at^ = value_end + 1
	return entry, true
}

@(private)
env_append :: proc "contextless" (env: ^Env, entry: Env_Var) -> bool {
	need := len(entry.name) + len(entry.value) + 2
	if int(env.count) >= ENV_MAX || need > ENV_BYTES - int(env.used) { return false }
	at := int(env.used)
	for i in 0 ..< len(entry.name) { env.b[at + i] = entry.name[i] }
	at += len(entry.name)
	env.b[at] = 0
	at += 1
	for i in 0 ..< len(entry.value) { env.b[at + i] = entry.value[i] }
	env.b[at + len(entry.value)] = 0
	env.used += u16(need)
	env.count += 1
	return true
}

// Merge by name. A patched name replaces its value, every omitted name is kept.
// Refusal returns an empty out. out must not alias prior.
env_merge :: proc "contextless" (prior: ^Env, patch: []Env_Var, out: ^Env) -> bool {
	out^ = {}
	if !env_patch_ok(patch) { return false }
	order: [ENV_MAX]int
	for i in 0 ..< len(patch) {
		j := i
		for j > 0 && patch[order[j - 1]].name > patch[i].name {
			order[j] = order[j - 1]
			j -= 1
		}
		order[j] = i
	}
	at, p := 0, 0
	old, have := env_next(prior, &at)
	for have || p < len(patch) {
		entry: Env_Var
		if p < len(patch) && (!have || patch[order[p]].name <= old.name) {
			entry = patch[order[p]]
			p += 1
			if have && entry.name == old.name { old, have = env_next(prior, &at) }
		} else {
			entry = old
			old, have = env_next(prior, &at)
		}
		if !env_append(out, entry) {
			out^ = {}
			return false
		}
	}
	return true
}

// Decode a stored map. Only the canonical form of env_merge is accepted.
env_load :: proc "contextless" (data: []u8, out: ^Env) -> bool {
	out^ = {}
	if len(data) > ENV_BYTES { return false }
	raw: Env
	raw.used = u16(len(data))
	for b, i in data { raw.b[i] = b }
	at := 0
	previous: string
	for at < len(data) {
		entry, ok := env_next(&raw, &at)
		if !ok || !env_name_ok(entry.name) || (out.count > 0 && previous >= entry.name) || !env_append(out, entry) {
			out^ = {}
			return false
		}
		previous = entry.name
	}
	return true
}

Amend_Result :: enum u8 {
	None,
	Rebinding, // another workflow or selector needs fresh admission
	Limit,
}

// Definition members a partial update may change, decided after step accepted
// the existence and revision checks. Rebinding is refused. Omitted members keep
// their prior value. out receives the merged environment.
amend :: proc "contextless" (
	prior: ^Env,
	patch: []Env_Var,
	stored: Workflow_Scope,
	has_selector: bool,
	selector: Workflow_Scope,
	same_workflow: bool,
	out: ^Env,
) -> Amend_Result {
	out^ = {}
	if !same_workflow || (has_selector && selector != stored) { return .Rebinding }
	if !env_merge(prior, patch, out) { return .Limit }
	return .None
}

// An omitted member keeps the prior value.
keep_or :: proc "contextless" (prior: $N, requested: N, omitted: bool) -> N {
	return prior if omitted else requested
}
