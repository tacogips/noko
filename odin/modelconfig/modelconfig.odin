package modelconfig

// Which model each route uses when nothing names one. Pure: routes, the
// canonical text of the private file, the one resolution order and the two
// transitions. No file, network, environment or clock. There is no model name
// here: values come from the user or from a fetched list.
// See docs/migration/noko-model-discovery.md sections 4, 5 and 8.

import "core:mem"
import "core:strconv"
import "core:strings"
import pm "../profilemodels"

FORMAT :: "noko-models-1"
MAX_MODELS :: 1024
MAX_FILE_BYTES :: 2 * 1024 * 1024
MAX_REVISION :: u64(max(i64))

Route :: enum u8 {
	Claude_Code,
	Codex,
	Cursor,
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
	Cursor_Api,
}

Source :: enum u8 {
	None,
	Codex_App_Server,
	Anthropic_Api,
	OpenAI_Api,
	Gemini_Api,
	OpenRouter_Api,
	Models_Dev,
	Test_Loopback,
}

Origin :: enum u8 {
	None,
	Explicit,
	User,
	Fetched,
}

Reason :: enum u8 {
	None,
	Corrupt,
	Too_Large,
	Bad_Model,
	Empty,
	Too_Many,
	Bad_Default,
	Exhausted,
	Memory,
}

Entry :: struct {
	user, fetched, previous: string, // "" is absent
	source:                  Source,
	at:                      i64,
	models:                  []string,
}

Config :: struct {
	revision: u64,
	routes:   [Route]Entry,
}

Listing :: struct {
	source:   Source,
	at:       i64,
	declared: string,
	models:   []string,
}

Resolution :: struct {
	model:    string,
	origin:   Origin,
	revision: u64,
}

route_name :: proc "contextless" (r: Route) -> string {
	switch r {
	case .Claude_Code:  return "claude-code"
	case .Codex:        return "codex"
	case .Cursor:       return "cursor"
	case .Cursor_Acp:   return "cursor-acp"
	case .Kiro_Acp:     return "kiro-acp"
	case .Muse_Acp:     return "muse-acp"
	case .OpenCode_Acp: return "opencode-acp"
	case .Pi_Rpc:       return "pi-rpc"
	case .Antigravity:  return "antigravity"
	case .OpenAI:       return "openai"
	case .Anthropic:    return "anthropic"
	case .Gemini:       return "gemini"
	case .OpenRouter:   return "openrouter"
	case .Cursor_Api:   return "cursor-api"
	}
	return ""
}

route_parse :: proc "contextless" (s: string) -> (Route, bool) {
	for r in Route {
		if route_name(r) == s {
			return r, true
		}
	}
	return .Claude_Code, false
}

source_name :: proc "contextless" (s: Source) -> string {
	switch s {
	case .None:             return "none"
	case .Codex_App_Server: return "codex-app-server"
	case .Anthropic_Api:    return "anthropic-models-api"
	case .OpenAI_Api:       return "openai-models-api"
	case .Gemini_Api:       return "gemini-models-api"
	case .OpenRouter_Api:   return "openrouter-models-api"
	case .Models_Dev:       return "models-dev"
	case .Test_Loopback:    return "test-loopback"
	}
	return "none"
}

source_parse :: proc "contextless" (s: string) -> (Source, bool) {
	for v in Source {
		if v != .None && source_name(v) == s {
			return v, true
		}
	}
	return .None, false
}

// The default source of a route. `keyed` says that the user supplied a key.
// False when the route has no confirmed source, or a key would go to a source
// that takes none.
source_for :: proc "contextless" (r: Route, keyed: bool) -> (Source, bool) {
	#partial switch r {
	case .Codex:
		return .Codex_App_Server, !keyed
	case .OpenRouter:
		return .OpenRouter_Api, !keyed
	case .Claude_Code, .Anthropic:
		return .Anthropic_Api if keyed else .Models_Dev, true
	case .OpenAI:
		return .OpenAI_Api if keyed else .Models_Dev, true
	case .Gemini:
		return .Gemini_Api if keyed else .Models_Dev, true
	}
	return .None, false
}

source_allowed :: proc "contextless" (r: Route, s: Source) -> bool {
	switch s {
	case .None:
		return false
	case .Codex_App_Server:
		return r == .Codex
	case .Anthropic_Api:
		return r == .Claude_Code || r == .Anthropic
	case .OpenAI_Api:
		return r == .OpenAI
	case .Gemini_Api:
		return r == .Gemini
	case .OpenRouter_Api:
		return r == .OpenRouter
	case .Models_Dev:
		return r == .Claude_Code || r == .Anthropic || r == .OpenAI || r == .Gemini
	case .Test_Loopback:
		_, ok := source_for(r, false)
		return ok
	}
	return false
}

// The syntax the route's driver takes. Nothing here checks that a model exists.
model_ok :: proc "contextless" (r: Route, s: string) -> bool {
	#partial switch r {
	case .Claude_Code, .Codex:
		return pm.valid(s, .Restricted)
	case .Cursor:
		return pm.valid(s, .Cursor)
	case .Pi_Rpc:
		return pm.valid(s, .Pi)
	case .Gemini:
		return pm.valid(s, .Segment)
	case .OpenCode_Acp:
		return s != "opencode" && pm.valid(s, .Open)
	case .Muse_Acp:
		return s != "muse" && pm.valid(s, .Open)
	}
	return pm.valid(s, .Open)
}

@(private)
held :: proc "contextless" (e: Entry) -> bool {
	return e.user != "" || e.source != .None
}

@(private)
contains :: proc "contextless" (list: []string, s: string) -> bool {
	for m in list {
		if m == s {
			return true
		}
	}
	return false
}

// The one order: explicit, then the user default, then the fetched one.
resolve :: proc "contextless" (c: ^Config, r: Route, explicit: string) -> Resolution {
	if explicit != "" {
		return {explicit, .Explicit, c.revision}
	}
	e := c.routes[r]
	if e.user != "" {
		return {e.user, .User, c.revision}
	}
	if e.fetched != "" {
		return {e.fetched, .Fetched, c.revision}
	}
	return {"", .None, c.revision}
}

// One fetched list replaces the route's fetched state. The user value and every
// other route are untouched. A refusal returns the old config. The result
// borrows the old config and the listing.
apply_listing :: proc(c: ^Config, r: Route, l: Listing) -> (Config, Reason) {
	if !source_allowed(r, l.source) || l.at < 0 {
		return c^, .Corrupt
	}
	if len(l.models) == 0 {
		return c^, .Empty
	}
	if len(l.models) > MAX_MODELS {
		return c^, .Too_Many
	}
	for m, i in l.models {
		if !pm.valid(m, .Open) || contains(l.models[:i], m) {
			return c^, .Bad_Model
		}
	}
	if l.declared != "" && (!model_ok(r, l.declared) || !contains(l.models, l.declared)) {
		return c^, .Bad_Default
	}
	if c.revision >= MAX_REVISION {
		return c^, .Exhausted
	}
	next := c^
	next.revision += 1
	e := &next.routes[r]
	if l.declared != e.fetched && e.fetched != "" {
		e.previous = e.fetched
	}
	e.fetched = l.declared
	e.source = l.source
	e.at = l.at
	e.models = l.models
	return next, .None
}

// Set the user default, or clear it with "".
apply_user :: proc "contextless" (c: ^Config, r: Route, model: string) -> (Config, Reason) {
	if model != "" && !model_ok(r, model) {
		return c^, .Bad_Model
	}
	if c.revision >= MAX_REVISION {
		return c^, .Exhausted
	}
	next := c^
	next.revision += 1
	next.routes[r].user = model
	return next, .None
}

@(private)
line :: proc(b: ^strings.Builder, key, value: string) {
	strings.write_string(b, key)
	strings.write_byte(b, '=')
	strings.write_string(b, value)
	strings.write_byte(b, '\n')
}

// The canonical bytes. Revision 0 is the absent file and has no bytes.
render :: proc(c: ^Config, a: mem.Allocator) -> ([]u8, Reason) {
	if c.revision == 0 || c.revision > MAX_REVISION {
		return nil, .Corrupt
	}
	b, err := strings.builder_make(a)
	if err != nil {
		return nil, .Memory
	}
	num: [32]u8
	line(&b, "format", FORMAT)
	line(&b, "revision", strconv.write_uint(num[:], c.revision, 10))
	for r in Route {
		e := c.routes[r]
		if !held(e) {
			continue
		}
		line(&b, "route", route_name(r))
		if e.user != "" {
			line(&b, "user", e.user)
		}
		if e.source != .None {
			if e.fetched != "" {
				line(&b, "default", e.fetched)
			}
			if e.previous != "" {
				line(&b, "previous", e.previous)
			}
			line(&b, "source", source_name(e.source))
			line(&b, "fetched", strconv.write_int(num[:], e.at, 10))
			for m in e.models {
				line(&b, "model", m)
			}
		}
		if strings.builder_len(b) > MAX_FILE_BYTES {
			break
		}
	}
	if strings.builder_len(b) > MAX_FILE_BYTES {
		strings.builder_destroy(&b)
		return nil, .Too_Large
	}
	return b.buf[:], .None
}

@(private)
Cursor :: struct {
	rest: string,
}

// The next "key=value" line. False at the end or for a line without LF or '='.
@(private)
peek :: proc(c: ^Cursor) -> (key, value: string, ok: bool) {
	end := strings.index_byte(c.rest, '\n')
	if end < 0 {
		return "", "", false
	}
	text := c.rest[:end]
	eq := strings.index_byte(text, '=')
	if eq < 0 {
		return "", "", false
	}
	return text[:eq], text[eq + 1:], true
}

// Consume the next line when it has the key.
@(private)
take :: proc(c: ^Cursor, key: string) -> (value: string, ok: bool) {
	k, v := peek(c) or_return
	if k != key {
		return "", false
	}
	c.rest = c.rest[strings.index_byte(c.rest, '\n') + 1:]
	return v, true
}

// Accepts only the bytes that render produces. Strings are copied into `a`,
// which the caller makes an arena: nothing borrows `data`.
parse :: proc(data: []u8, a: mem.Allocator) -> (Config, Reason) {
	if len(data) > MAX_FILE_BYTES {
		return {}, .Too_Large
	}
	copied, err := strings.clone(string(data), a)
	if err != nil {
		return {}, .Memory
	}
	c: Config
	cur := Cursor{copied}
	if v, ok := take(&cur, "format"); !ok || v != FORMAT {
		return {}, .Corrupt
	}
	{
		v, ok := take(&cur, "revision")
		n, nok := strconv.parse_u64_of_base(v, 10)
		if !ok || !nok || n == 0 || n > MAX_REVISION {
			return {}, .Corrupt
		}
		c.revision = n
	}
	next_route := 0
	for len(cur.rest) > 0 {
		name, ok := take(&cur, "route")
		r, known := route_parse(name)
		if !ok || !known || int(r) < next_route {
			return {}, .Corrupt
		}
		next_route = int(r) + 1
		e: Entry
		if v, has := take(&cur, "user"); has {
			if !model_ok(r, v) {
				return {}, .Corrupt
			}
			e.user = v
		}
		if v, has := take(&cur, "default"); has {
			if !model_ok(r, v) {
				return {}, .Corrupt
			}
			e.fetched = v
		}
		if v, has := take(&cur, "previous"); has {
			if !pm.valid(v, .Open) {
				return {}, .Corrupt
			}
			e.previous = v
		}
		if v, has := take(&cur, "source"); has {
			src, sok := source_parse(v)
			at_text, aok := take(&cur, "fetched")
			at, atok := strconv.parse_i64_of_base(at_text, 10)
			if !sok || !source_allowed(r, src) || !aok || !atok || at < 0 {
				return {}, .Corrupt
			}
			e.source, e.at = src, at
			list: [dynamic]string
			list.allocator = a
			for {
				m, more := take(&cur, "model")
				if !more {
					break
				}
				if len(list) >= MAX_MODELS || !pm.valid(m, .Open) || contains(list[:], m) {
					return {}, .Corrupt
				}
				if _, aerr := append(&list, m); aerr != nil {
					return {}, .Memory
				}
			}
			if len(list) == 0 || (e.fetched != "" && !contains(list[:], e.fetched)) {
				return {}, .Corrupt
			}
			e.models = list[:]
		} else if e.fetched != "" || e.previous != "" {
			return {}, .Corrupt
		}
		if !held(e) {
			return {}, .Corrupt
		}
		c.routes[r] = e
	}
	// Canonical spelling only: leading zeros, signs and other variants differ.
	again, why := render(&c, a)
	if why != .None || string(again) != string(data) {
		return {}, .Corrupt
	}
	return c, .None
}
