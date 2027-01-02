package eventschedulefile

// Typed decode of the parsed tree, following the serde contract: sources deny
// unknown fields, the config and rules keep them, aliases may not collide.

import "core:mem"
import es "../eventschedules"

@(private)
MAX_ENTRIES :: 4096

// One decoded snapshot. Every string borrows from the text buffer.
@(private)
Loaded :: struct {
	parser:    Parser,
	config:    es.Config,
	nodes_of:  []int, // node index of each source
	sources:   []es.Source,
	rules:     []es.Rule,
	pool:      []string, // template and environment strings
	pooled:    int,
	allocator: mem.Allocator,
}

@(private)
loaded_destroy :: proc(l: ^Loaded) {
	if l.allocator.procedure == nil {
		return
	}
	delete(l.parser.data, l.allocator)
	delete(l.parser.nodes, l.allocator)
	delete(l.parser.text, l.allocator)
	delete(l.sources, l.allocator)
	delete(l.nodes_of, l.allocator)
	delete(l.rules, l.allocator)
	delete(l.pool, l.allocator)
	l^ = {}
}

@(private)
kind_of :: proc(name: string) -> (es.Kind, bool) {
	switch name {
	case "cron":
		return .Cron, true
	case "webhook":
		return .Webhook, true
	case "webhooky":
		return .Webhooky, true
	case "discord", "discord-gateway":
		return .Discord, true
	case "file-change":
		return .File_Change, true
	case "slack", "slack-gateway":
		return .Slack, true
	case "telegram", "telegram-gateway":
		return .Telegram, true
	case "matrix":
		return .Matrix, true
	case "s3-repository":
		return .S3_Repository, true
	case "sequential-list":
		return .Sequential_List, true
	case "chat-sdk":
		return .Chat_Sdk, true
	case "custom":
		return .Custom, true
	}
	return .Cron, false
}

@(private)
overlap_of :: proc(name: string) -> (es.Overlap, bool) {
	for each in es.Overlap {
		if es.OVERLAP_NAMES[each] == name {
			return each, true
		}
	}
	return .Skip, false
}

@(private)
required_string :: proc(p: ^Parser, object: int, name: string) -> (string, bool) {
	i, found := member(p, object, name)
	if !found || p.nodes[i].kind != .String {
		return "", fail(p, "missing or mistyped string field")
	}
	return p.nodes[i].text, true
}

// An absent field or a field of the wanted kind.
@(private)
optional :: proc(p: ^Parser, object: int, name: string, kind: Node_Kind, nullable := false) -> (index: int, present: bool, ok: bool) {
	i, found := member(p, object, name)
	if !found || (nullable && p.nodes[i].kind == .Null) {
		return 0, false, true
	}
	if p.nodes[i].kind != kind {
		return 0, false, fail(p, "mistyped field")
	}
	return i, true, true
}

@(private)
string_list :: proc(l: ^Loaded, array: int) -> (out: []string, ok: bool) {
	p := &l.parser
	start := l.pooled
	for i := p.nodes[array].first; i != 0; i = p.nodes[i].sibling {
		if p.nodes[i].kind != .String {
			return nil, fail(p, "expected a string array")
		}
		l.pool[l.pooled] = p.nodes[i].text
		l.pooled += 1
	}
	return l.pool[start:l.pooled], true
}

@(private)
collect_templates :: proc(l: ^Loaded, node: int) {
	p := &l.parser
	if p.nodes[node].kind == .String {
		l.pool[l.pooled] = p.nodes[node].text
		l.pooled += 1
		return
	}
	for i := p.nodes[node].first; i != 0; i = p.nodes[i].sibling {
		collect_templates(l, i)
	}
}

@(private)
STRING_FIELDS := [es.Kind][]string {
	.Cron            = {},
	.Webhook         = {},
	.Webhooky        = {},
	.Discord         = {"base_url", "token_env", "channel", "cursor_path"},
	.File_Change     = {},
	.Slack           = {"base_url", "token_env", "channel", "cursor_path"},
	.Telegram        = {"base_url", "token_env", "cursor_path"},
	.Matrix          = {"base_url", "token_env", "cursor_path"},
	.S3_Repository   = {},
	.Sequential_List = {},
	.Chat_Sdk        = {},
	.Custom          = {},
}

@(private)
field_allowed :: proc(kind: es.Kind, name: string) -> bool {
	switch name {
	case "kind", "id", "overlap_policy", "overlapPolicy":
		return true
	}
	for each in STRING_FIELDS[kind] {
		if each == name {
			return true
		}
	}
	#partial switch kind {
	case .Cron:
		return name == "schedule" || name == "paused"
	case .Webhooky:
		switch name {
		case "fetch_uuid", "fetchUuid", "plugin", "hook", "env", "network", "include_fetched":
			return true
		}
	case .Discord:
		switch name {
		case "ignore_bots", "ignore_self", "require_mention", "bot_application_id":
			return true
		}
	case .File_Change:
		return name == "path" || name == "paused"
	}
	return false
}

@(private)
decode_webhooky :: proc(l: ^Loaded, object: int, source: ^es.Source) -> bool {
	p := &l.parser
	_, snake := member(p, object, "fetch_uuid")
	_, camel := member(p, object, "fetchUuid")
	if snake && camel {
		return fail(p, "duplicate field")
	}
	source.fetch_uuid = required_string(p, object, "fetchUuid" if camel else "fetch_uuid") or_return
	source.plugin, source.has_plugin = "webhooky", true
	if i, present := member(p, object, "plugin"); present {
		_, set, ok := optional(p, object, "plugin", .String, true)
		if !ok {
			return false
		}
		source.plugin, source.has_plugin = p.nodes[i].text, set
	}
	source.hook, source.has_hook = "relay", true
	if i, present := member(p, object, "hook"); present {
		_, set, ok := optional(p, object, "hook", .String, true)
		if !ok {
			return false
		}
		source.hook, source.has_hook = p.nodes[i].text, set
	}
	// The default environment names are valid, so only explicit ones are kept.
	env, has_env, env_ok := optional(p, object, "env", .Array, true)
	if !env_ok {
		return false
	}
	if has_env {
		source.env = string_list(l, env) or_return
	}
	if _, _, ok := optional(p, object, "network", .Bool, true); !ok {
		return false
	}
	_, _, fetched_ok := optional(p, object, "include_fetched", .Bool)
	return fetched_ok
}

@(private)
decode_source :: proc(l: ^Loaded, object: int, source: ^es.Source) -> bool {
	p := &l.parser
	if p.nodes[object].kind != .Object {
		return fail(p, "source must be an object")
	}
	name := required_string(p, object, "kind") or_return
	kind, known := kind_of(name)
	if !known {
		return fail(p, "unknown source kind")
	}
	source.kind = kind
	for i := p.nodes[object].first; i != 0; i = p.nodes[i].sibling {
		if !field_allowed(kind, p.nodes[i].key) {
			return fail(p, "unknown source field")
		}
	}
	source.id = required_string(p, object, "id") or_return

	_, snake := member(p, object, "overlap_policy")
	_, camel := member(p, object, "overlapPolicy")
	if snake && camel {
		return fail(p, "duplicate field")
	}
	if snake || camel {
		i, _ := member(p, object, "overlapPolicy" if camel else "overlap_policy")
		if !(kind != .Cron && p.nodes[i].kind == .Null) {
			if p.nodes[i].kind != .String {
				return fail(p, "mistyped overlap policy")
			}
			policy, valid := overlap_of(p.nodes[i].text)
			if !valid {
				return fail(p, "unknown overlap policy")
			}
			source.overlap = policy
			source.has_overlap = kind != .Cron
		}
	}
	for field in STRING_FIELDS[kind] {
		if _, _, ok := optional(p, object, field, .String); !ok {
			return false
		}
	}
	#partial switch kind {
	case .Cron, .File_Change:
		if kind == .Cron {
			source.schedule = required_string(p, object, "schedule") or_return
		} else {
			_ = required_string(p, object, "path") or_return
		}
		i, present, ok := optional(p, object, "paused", .Bool)
		if !ok {
			return false
		}
		source.paused = present && p.nodes[i].boolean
	case .Webhooky:
		return decode_webhooky(l, object, source)
	case .Discord:
		for field in ([]string{"ignore_bots", "ignore_self", "require_mention"}) {
			if _, _, ok := optional(p, object, field, .Bool); !ok {
				return false
			}
		}
		_, _, ok := optional(p, object, "bot_application_id", .String, true)
		return ok
	}
	return true
}

@(private)
decode_rule :: proc(l: ^Loaded, object: int, rule: ^es.Rule) -> bool {
	p := &l.parser
	if p.nodes[object].kind != .Object {
		return fail(p, "rule must be an object")
	}
	rule.id = required_string(p, object, "id") or_return
	rule.source = required_string(p, object, "source") or_return
	rule.workflow = required_string(p, object, "workflow") or_return
	template, found := member(p, object, "input_template")
	if !found {
		return fail(p, "missing input_template")
	}
	start := l.pooled
	collect_templates(l, template)
	rule.templates = l.pool[start:l.pooled]
	return true
}

@(private)
Decode_Result :: enum u8 {
	Ok,
	Invalid,
	Out_Of_Memory,
}

// Takes a parser whose buffers are ready and fills the typed configuration.
@(private)
decode_document :: proc(l: ^Loaded) -> Decode_Result {
	p := &l.parser
	if !parse_document(p) {
		return .Invalid
	}
	if p.nodes[0].kind != .Object {
		_ = fail(p, "expected an object")
		return .Invalid
	}
	sources, has_sources := member(p, 0, "sources")
	rules, has_rules := member(p, 0, "rules")
	if !has_sources || !has_rules || p.nodes[sources].kind != .Array || p.nodes[rules].kind != .Array {
		_ = fail(p, "sources and rules must be arrays")
		return .Invalid
	}
	if p.nodes[sources].count > MAX_ENTRIES || p.nodes[rules].count > MAX_ENTRIES {
		_ = fail(p, "exceeded resource bounds")
		return .Invalid
	}
	err: mem.Allocator_Error
	l.sources, err = make([]es.Source, p.nodes[sources].count, l.allocator)
	if err != nil {
		return .Out_Of_Memory
	}
	l.nodes_of, err = make([]int, p.nodes[sources].count, l.allocator)
	if err != nil {
		return .Out_Of_Memory
	}
	l.rules, err = make([]es.Rule, p.nodes[rules].count, l.allocator)
	if err != nil {
		return .Out_Of_Memory
	}
	l.pool, err = make([]string, p.used, l.allocator)
	if err != nil {
		return .Out_Of_Memory
	}
	at := 0
	for i := p.nodes[sources].first; i != 0; i = p.nodes[i].sibling {
		if !decode_source(l, i, &l.sources[at]) {
			return .Invalid
		}
		l.nodes_of[at] = i
		at += 1
	}
	at = 0
	for i := p.nodes[rules].first; i != 0; i = p.nodes[i].sibling {
		if !decode_rule(l, i, &l.rules[at]) {
			return .Invalid
		}
		at += 1
	}
	l.config.sources = l.sources
	l.config.rules = l.rules
	if _, _, ok := optional(p, 0, "event_root", .String, true); !ok {
		return .Invalid
	}
	if _, _, ok := optional(p, 0, "read_only", .Bool); !ok {
		return .Invalid
	}
	names, present, names_ok := optional(p, 0, "env_names", .Array)
	if !names_ok {
		return .Invalid
	}
	if present {
		list, list_ok := string_list(l, names)
		if !list_ok {
			return .Invalid
		}
		l.config.env_names = list
	}
	return .Ok
}

// Builds a snapshot from owned bytes. data is released by loaded_destroy.
@(private)
load_bytes :: proc(l: ^Loaded, data: []u8, allocator: mem.Allocator) -> Decode_Result {
	l.allocator = allocator
	l.parser.data = data
	// The one size rule, so that no rewrite stores what a reader refuses.
	if len(data) > MAX_DOCUMENT {
		_ = fail(&l.parser, "exceeded resource bounds")
		return .Invalid
	}
	bound := node_bound(data)
	if bound > MAX_NODES {
		_ = fail(&l.parser, "exceeded resource bounds")
		return .Invalid
	}
	err: mem.Allocator_Error
	l.parser.nodes, err = make([]Node, bound, allocator)
	if err != nil {
		return .Out_Of_Memory
	}
	l.parser.text, err = make([]u8, len(data), allocator)
	if err != nil {
		return .Out_Of_Memory
	}
	return decode_document(l)
}
