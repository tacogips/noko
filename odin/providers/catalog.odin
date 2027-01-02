package providers

// The single built-in catalog authority. Every transport and the storage
// validator read this table. It names no model: the host supplies each default
// in the snapshot.

import "core:unicode/utf8"
import ms "../modelswitch"

Driver :: enum u8 {
	None,
	Claude_Code,
	Codex,
	Cursor_Acp,
	Kiro_Acp,
	Muse_Acp,
	OpenCode_Acp,
	Pi_Rpc,
	Antigravity,
	OpenAI,
	Anthropic,
	Gemini,
	OpenRouter,
	TypeSafe,
}

Kind :: enum u8 {
	Cli,
	Acp,
	Api_Key,
	Decision_Engine,
}

Descriptor :: struct {
	id:      string,
	kind:    Kind,
	profile: ms.Profile_ID, // .None for metadata-only entries
}

descriptor :: proc "contextless" (d: Driver) -> (Descriptor, bool) {
	switch d {
	case .Claude_Code: return Descriptor{"claude-code", .Cli, .Claude}, true
	case .Codex: return Descriptor{"codex", .Cli, .Codex}, true
	case .Cursor_Acp: return Descriptor{"cursor-acp", .Acp, .Cursor_Acp}, true
	case .Kiro_Acp: return Descriptor{"kiro-acp", .Acp, .Kiro_Acp}, true
	case .Muse_Acp: return Descriptor{"muse-acp", .Acp, .Muse_Acp}, true
	case .OpenCode_Acp: return Descriptor{"opencode-acp", .Acp, .OpenCode_Acp}, true
	case .Pi_Rpc: return Descriptor{"pi-rpc", .Acp, .Pi_Rpc}, true
	case .Antigravity: return Descriptor{"antigravity", .Cli, .Agy}, true
	case .OpenAI: return Descriptor{"openai", .Api_Key, .None}, true
	case .Anthropic: return Descriptor{"anthropic", .Api_Key, .None}, true
	case .Gemini: return Descriptor{"gemini", .Api_Key, .None}, true
	case .OpenRouter: return Descriptor{"openrouter", .Api_Key, .None}, true
	case .TypeSafe: return Descriptor{"typesafe", .Decision_Engine, .None}, true
	case .None:
	}
	return {}, false
}

driver_id :: proc "contextless" (d: Driver) -> string {
	desc, _ := descriptor(d)
	return desc.id
}

driver_parse :: proc "contextless" (s: string) -> (Driver, bool) {
	for d in Driver {
		if desc, ok := descriptor(d); ok && desc.id == s {return d, true}
	}
	return .None, false
}

// The configured default model of a driver, or "" for explicit-model and
// metadata-only drivers and when the host supplied none. effort is the trusted
// capability of that default. The model borrows s.
driver_default :: proc "contextless" (s: ^Snapshot, d: Driver) -> (model: string, effort: string) {
	desc, ok := descriptor(d)
	if !ok {return "", ""}
	spec, found := ms.profile_spec(desc.profile)
	if !found || spec.explicit_model {return "", ""}
	model = text_of(&s.defaults[d])
	if model != "" && spec.effort == .Medium {effort = "medium"}
	return
}

reserved_id :: proc "contextless" (id: string) -> bool {
	_, ok := driver_parse(id)
	return ok
}

// [a-z0-9][a-z0-9/_-]{0,63}. IDs never become paths.
valid_id :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_ID {return false}
	for i in 0 ..< len(s) {
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || (i > 0 && (c == '/' || c == '_' || c == '-'))
		if !ok {return false}
	}
	return true
}

valid_model :: proc(s: string) -> bool {
	return s != "default" && text_ok(s, MAX_MODEL)
}

// Newly declared custom IDs must contain a rune outside Unicode White_Space.
valid_custom_model_input :: proc(s: string) -> bool {
	if !valid_model(s) {return false}
	for r in s {
		switch r {
		case 0x09 ..= 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000 ..= 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
			continue
		case:
			return true
		}
	}
	return false
}

// Nonblank bounded UTF-8 without controls.
valid_label :: proc(s: string) -> bool {
	return text_ok(s, MAX_LABEL)
}

@(private)
text_ok :: proc(s: string, limit: int) -> bool {
	if len(s) == 0 || len(s) > limit || !utf8.valid_string(s) {return false}
	blank := true
	for r in s {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {return false}
		if r != ' ' {blank = false}
	}
	return !blank
}

// [A-Z_][A-Z0-9_]*. The name is stored and never looked up.
valid_env :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_ENV {return false}
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= 'A' && c <= 'Z') || c == '_' || (i > 0 && c >= '0' && c <= '9')) {return false}
	}
	return true
}

accepts_env :: proc "contextless" (d: Driver) -> bool {
	desc, ok := descriptor(d)
	return ok && (desc.kind == .Api_Key || desc.kind == .Decision_Engine)
}

// Append one declaration in first-occurrence order. False for an invalid ID or
// when the unique bound is exceeded.
models_add :: proc(m: ^Models, id: string) -> bool {
	if !valid_custom_model_input(id) {return false}
	for i in 0 ..< m.count {
		if text_of(&m.items[i]) == id {return true}
	}
	if m.count >= MAX_CUSTOM {return false}
	m.items[m.count], _ = text_make(id)
	m.count += 1
	return true
}

Source :: enum u8 {
	Default,
	Custom,
}

Sources :: bit_set[Source]

Model_View :: struct {
	id:      string, // borrows the declaration inputs
	sources: Sources,
	effort:  string, // trusted capability, only for a default entry
}

// stableUnique(D ++ C) by exact ID. A collision keeps the first position,
// keeps the trusted capability and carries both source tags.
project :: proc "contextless" (d: []string, d_effort: string, c: []string, out: []Model_View) -> int {
	n := 0
	for id in d {
		found := false
		for i in 0 ..< n {
			if out[i].id == id {found = true}
		}
		if !found && n < len(out) {
			out[n] = Model_View{id = id, sources = {.Default}, effort = d_effort}
			n += 1
		}
	}
	for id in c {
		found := false
		for i in 0 ..< n {
			if out[i].id == id {
				out[i].sources += {.Custom}
				found = true
			}
		}
		if !found && n < len(out) {
			out[n] = Model_View{id = id, sources = {.Custom}}
			n += 1
		}
	}
	return n
}

// One visible instance. The pointers borrow the snapshot.
Instance :: struct {
	id:       string,
	driver:   Driver,
	built_in: bool,
	reg:      ^Registration, // nil for a built-in
	obs:      ^Observation, // nil before any observation
	default_model, default_effort: string, // "" without a configured default
}

view_count :: proc "contextless" (s: ^Snapshot) -> int {
	return BUILTIN_COUNT + s.reg_count
}

find_observation :: proc "contextless" (s: ^Snapshot, id: string, driver: Driver) -> ^Observation {
	for i in 0 ..< s.obs_count {
		o := &s.obs[i]
		if o.driver == driver && text_of(&o.id) == id {return o}
	}
	return nil
}

// Built-ins in descriptor order, then registrations by bytewise ID.
view_at :: proc "contextless" (s: ^Snapshot, i: int) -> Instance {
	v: Instance
	if i < BUILTIN_COUNT {
		v.driver = Driver(i + 1)
		v.id = driver_id(v.driver)
		v.built_in = true
	} else {
		v.reg = &s.regs[i - BUILTIN_COUNT]
		v.driver = v.reg.driver
		v.id = text_of(&v.reg.id)
	}
	v.obs = find_observation(s, v.id, v.driver)
	v.default_model, v.default_effort = driver_default(s, v.driver)
	return v
}

find_view :: proc "contextless" (s: ^Snapshot, id: string) -> (Instance, bool) {
	for i in 0 ..< view_count(s) {
		v := view_at(s, i)
		if v.id == id {return v, true}
	}
	return {}, false
}

// The ordered model view of one instance, recomputed on every call.
instance_models :: proc "contextless" (v: Instance, out: ^[MAX_VIEW_MODELS]Model_View) -> int {
	model, effort := v.default_model, v.default_effort
	d: [1]string
	dn := 0
	if model != "" {
		d[0] = model
		dn = 1
	}
	c: [MAX_CUSTOM]string
	cn := 0
	if v.reg != nil {
		for i in 0 ..< v.reg.custom.count {
			c[i] = text_of(&v.reg.custom.items[i])
		}
		cn = v.reg.custom.count
	}
	return project(d[:dn], effort, c[:cn], out[:])
}
