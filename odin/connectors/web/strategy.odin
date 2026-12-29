package connector_web

import "core:mem/virtual"
import "core:os"
import "core:strings"
import transport "../transport"
import store "../webcollect"

Strategy_Action :: enum u8 { Invalid, Learn, Show, Update, Apply }

strategy_action_name :: proc(action: Strategy_Action) -> string {
	switch action {
	case .Invalid: return ""
	case .Learn: return "learn"
	case .Show: return "show"
	case .Update: return "update"
	case .Apply: return "apply"
	}
	return ""
}

@(private)
Strategy_Plan :: struct {
	action: Strategy_Action,
	key, field: string,
	revision: u64,
	model, model_intent: bool,
}

@(private)
Strategy_Flag :: enum { Key, Field, Revision, Model, Intent }

@(private)
parse_strategy :: proc(args: []string) -> (Command, bool) {
	if len(args) < 5 || args[2] == "" || strings.has_prefix(args[2], "-") {return {}, false}
	p: Strategy_Plan
	switch args[1] {
	case "learn": p.action = .Learn
	case "show": p.action = .Show
	case "update": p.action = .Update
	case "apply": p.action = .Apply
	case: return {}, false
	}
	seen: bit_set[Strategy_Flag]
	for i := 3; i < len(args); i += 1 {
		flag: Strategy_Flag
		switch args[i] {
		case "--key": flag = .Key
		case "--field": flag = .Field
		case "--revision": flag = .Revision
		case "--model-input": flag = .Model
		case "--allow-model-input": flag = .Intent
		case: return {}, false
		}
		if flag in seen {return {}, false}
		seen += {flag}
		#partial switch flag {
		case .Model: p.model = true; continue
		case .Intent: p.model_intent = true; continue
		}
		i += 1
		if i >= len(args) {return {}, false}
		value := args[i]
		#partial switch flag {
		case .Key:
			if !store.valid_key(value) {return {}, false}
			p.key = value
		case .Field:
			if p.action != .Update || !store.valid_field(value) {return {}, false}
			p.field = value
		case .Revision:
			revision, ok := store.decimal_u64(value)
			if p.action != .Update || !ok || revision == 0 {return {}, false}
			p.revision = revision
		}
	}
	if p.key == "" || (p.action == .Update && p.revision == 0) ||
	   (p.action == .Show && (p.model || p.model_intent)) ||
	   (p.model_intent && !p.model) || (p.model && p.field != "") {return {}, false}
	return {url = args[2], strategy = p}, true
}

@(private)
url_origin :: proc(url: string) -> string {
	end := strings.index_byte(url[8:], '/')
	return url[:8 + end] if end >= 0 else url
}

@(private)
execute_strategy :: proc(client: ^transport.Client, c: Command, out: ^strings.Builder, host: Host) -> (Status, int) {
	p := c.strategy
	if !registered_operation("strategy_read", .Read, "public_web") {return .Unsupported, 0}
	saving := p.action == .Learn || p.action == .Update
	if saving && !registered_operation("strategy_save", .Write, "web_strategy_local") {return .Unsupported, 0}
	if p.model && !p.model_intent {return .Permission_Denied, 0}
	if cancelled(host.cancel) {return .Permission_Denied if p.model else .Timeout, 0}
	if strings.index_byte(c.url, '?') >= 0 {return .Refused_Url, 0}
	url, st := canonical_https(c.url)
	if st != .Ok {return st, 0}
	defer delete(url)
	if len(url) > store.STRATEGY_SOURCE_LIMIT {return .Refused_Url, 0}

	home_buffer: [1025]u8
	home, home_error := os.lookup_env(home_buffer[:], "HOME")
	if home_error != nil || home == "" {return .Corrupt, 0}
	pinned: store.Strategy_Read
	rule, loaded := store.strategy_read(home, p.key, url, &pinned)
	if p.action == .Learn {
		if loaded == .Ok {return .Conflict, 0}
		if loaded != .Missing {return collection_status(loaded), 0}
		rule = {key = p.key, source = url}
	} else if loaded != .Ok {
		return collection_status(loaded), 0
	}
	if p.action == .Show {return render_strategy(out, rule), 0}
	if p.action == .Update && (p.revision != rule.revision || rule.revision == max(u64)) {return .Conflict, 0}

	if (rule.kind == .Model && !p.model) ||
	   (p.action == .Apply && p.model && rule.kind != .Model) {return .Permission_Denied, 0}
	model := Model_Request{url, p.key, p.action, rule.revision}
	if p.model {
		if grant := authorize_model(host, model); grant != .Ok {return grant, 0}
	}
	if cancelled(host.cancel) {return .Timeout, 0}

	active := client
	client_local: transport.Client
	if active == nil {
		if !open_web_client(&client_local) {return .Unsupported, 0}
		active = &client_local
	}
	defer if client == nil {transport.client_close(&client_local)}
	o := default_options()
	o.max_chars, o.limit = MAX_CHARS, store.STRATEGY_ITEMS
	answer, http_status, fetched := request(active, url, o, host.cancel, url_origin(url))
	if fetched != .Ok {
		if fetched == .Http_Status {render_failure(out, fetched, http_status); return .Ok, exit_code(fetched)}
		return fetched, 0
	}
	defer answer_destroy(&answer)

	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return .Memory, 0}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	items: Items
	if saving {
		rule.revision += 1
	}
	kind, field, extracted := extract_strategy(&answer, o, rule, p, host, model, &items, allocator)
	if extracted != .Ok {return extracted, 0}
	if cancelled(host.cancel) {return .Timeout, 0}
	if !saving {return render_items(out, items.values[:items.count]), 0}
	rule.kind, rule.field, rule.count = kind, field, items.count
	observer_host := host
	observer := store.Observer{data = &observer_host, probe = strategy_probe, permit = strategy_live}
	saved := store.strategy_save(home, &pinned, rule, observer)
	if saved == .Uncertain {
		reopened: store.Strategy_Read
		actual, checked := store.strategy_read(home, p.key, url, &reopened)
		if checked == .Ok && actual == rule {return render_strategy(out, actual), 0}
	}
	if saved != .Ok {return collection_status(saved), 0}
	return render_strategy(out, rule), 0
}

@(private)
strategy_live :: proc(data: rawptr) -> bool {
	return !cancelled((cast(^Host)data).cancel)
}

@(private)
strategy_probe :: proc(data: rawptr, point: store.Point, committing: bool) -> bool {
	host := cast(^Host)data
	return host.strategy_probe == nil || host.strategy_probe(host.strategy_probe_data, point, committing)
}
