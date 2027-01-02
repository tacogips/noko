package main

import registry "../../connectors/registry"
import web "../../connectors/web"
import collect "../../connectors/webcollect"
import sm "../../servicemanifest"
import "core:strings"
import "core:time"

@(private)
Web_Effect_Group :: struct {
	id, operation: string,
	effect: registry.Effect,
	scope: string,
	first, count: int,
}

@(private, rodata)
WEB_EFFECT_GROUPS := [?]Web_Effect_Group {
	{"web.fetch", "fetch", .Read, "public_web", 0, 1},
	{"web.feed", "feed", .Read, "public_web", 1, 1},
	{"web.collect", "collect", .Read, "public_web", 2, 3},
	{"web.rest_get", "rest_get", .Read, "public_web", 5, 1},
	{"web.rest_write", "rest_write", .Write, "web_mutate", 6, 3},
	{"web.rest_delete", "rest_delete", .Delete, "web_mutate", 9, 1},
	{"web.strategy_read", "strategy_read", .Read, "public_web", 10, 2},
	{"web.strategy_save", "strategy_save", .Write, "web_strategy_local", 12, 2},
	{"web.strategy_model", "strategy_model", .Send, "web_model_input", 14, 3},
}

@(private)
Web_Effect_Form :: struct {
	route: web.Route,
	id, args, cli, input, output: string,
	effect: sm.Connector_Effect,
	grants: []string,
	persistence, requirements: string,
	condition: sm.Effect_Condition,
}

@(private)
WEB_READ_OPTIONS :: " [--max-chars N] [--max-bytes N] [--timeout SECONDS] [--redirects N]"
@(private)
REST_OPTIONS :: " [--max-bytes N] [--timeout SECONDS] [--fail-on-http-error]"
@(private)
REST_APPROVAL :: "exact --approve-mutation METHOD and one-use web_mutate approval bound to method, canonical HTTPS URL, body hash and expiry; no redirects"
@(private)
STRATEGY_SOURCE :: "canonical public HTTPS source without query or fragment and exact key"
@(private)
STRATEGY_MODEL :: STRATEGY_SOURCE + "; both model flags, configured model host and exact one-use approval bound to source, key, action, revision, configured route and model, and expiry; sends bounded untrusted page text and may incur charges"
@(private)
COLLECTION_SOURCE :: "exact lowercase HTTPS directory URL with trailing slash and key [a-z][a-z0-9_-]{0,31}"

@(private, rodata)
WEB_EFFECT_FORMS := [?]Web_Effect_Form {
	{.Fetch, "fetch", "fetch https://example.invalid/", "noko web fetch URL [--text | --raw]" + WEB_READ_OPTIONS,
		"Public_Url", "Web_Page", .Read_Public, {"public_web"}, "none", "public URL with HTTPS transport, checked redirects, no credentials", .Cli_Only},
	{.Feed, "feed", "feed https://example.invalid/", "noko web feed URL [--text] [--limit N] [--since TIME] [--until TIME]" + WEB_READ_OPTIONS,
		"Feed_Url_And_Window", "Web_Feed", .Read_Public, {"public_web"}, "none", "public URL with HTTPS transport, checked redirects, no credentials; RSS or Atom without DTD or entities", .Cli_Only},
	{.Collect, "collect", "collect https://example.invalid/ --key sample", "noko web collect URL --key KEY",
		"Directory_Url_And_Key", "Collection_Checkpoint", .Read_Public_Write_Local, {"public_web"}, "writes a private collection checkpoint",
		COLLECTION_SOURCE + "; bounded public reads within the pinned source; one index.html alias per page; no credentials", .Cli_Only},
	{.Read, "read", "read https://example.invalid/ --key sample", "noko web read URL --key KEY",
		"Directory_Url_And_Key", "Collection_Checkpoint", .Read_Local, nil, "reads a private collection checkpoint",
		COLLECTION_SOURCE + "; local checkpoint inspection", .Cli_Only},
	{.Stop, "stop", "stop https://example.invalid/ --key sample", "noko web stop URL --key KEY",
		"Directory_Url_And_Key", "Collection_Checkpoint", .Write_Local, nil, "records stop in the private collection checkpoint",
		COLLECTION_SOURCE + "; local stop recording", .Cli_Only},
	{.Rest_Get, "get", "rest https://example.invalid/ --method GET", "noko web rest URL [--method GET]" + REST_OPTIONS,
		"Rest_Get_Request", "Rest_Response", .Read_Public, {"public_web"}, "none", "public HTTPS GET without body, credentials or redirects", .Cli_Only},
	{.Rest_Post, "post", "rest https://example.invalid/ --method POST --approve-mutation POST",
		"noko web rest URL --method POST --approve-mutation POST [--body TEXT]" + REST_OPTIONS,
		"Rest_Write_Request", "Rest_Response", .Write_Remote, {"web_mutate"}, "none", REST_APPROVAL, .Separate_Approval_Required},
	{.Rest_Put, "put", "rest https://example.invalid/ --method PUT --approve-mutation PUT",
		"noko web rest URL --method PUT --approve-mutation PUT [--body TEXT]" + REST_OPTIONS,
		"Rest_Write_Request", "Rest_Response", .Write_Remote, {"web_mutate"}, "none", REST_APPROVAL, .Separate_Approval_Required},
	{.Rest_Patch, "patch", "rest https://example.invalid/ --method PATCH --approve-mutation PATCH",
		"noko web rest URL --method PATCH --approve-mutation PATCH [--body TEXT]" + REST_OPTIONS,
		"Rest_Write_Request", "Rest_Response", .Write_Remote, {"web_mutate"}, "none", REST_APPROVAL, .Separate_Approval_Required},
	{.Rest_Delete, "delete", "rest https://example.invalid/ --method DELETE --approve-mutation DELETE",
		"noko web rest URL --method DELETE --approve-mutation DELETE" + REST_OPTIONS,
		"Rest_Delete_Request", "Rest_Response", .Delete_Remote, {"web_mutate"}, "none", REST_APPROVAL + "; no body", .Separate_Approval_Required},
	{.Strategy_Show, "show", "strategy show https://example.invalid/ --key sample", "noko web strategy show URL --key KEY",
		"Strategy_Source_And_Key", "Web_Strategy", .Read_Local, nil, "reads a private saved strategy", STRATEGY_SOURCE, .Cli_Only},
	{.Strategy_Apply, "apply", "strategy apply https://example.invalid/ --key sample", "noko web strategy apply URL --key KEY",
		"Strategy_Source_And_Key", "Strategy_Items", .Read_Public, {"public_web"}, "reads a private saved strategy",
		STRATEGY_SOURCE + "; matching saved rule and fresh same-origin public read", .Cli_Only},
	{.Strategy_Learn, "learn", "strategy learn https://example.invalid/ --key sample", "noko web strategy learn URL --key KEY",
		"Strategy_Create_Request", "Web_Strategy", .Read_Public_Write_Local, {"public_web", "web_strategy_local"}, "creates a private saved strategy",
		STRATEGY_SOURCE + "; fresh same-origin public read and a new key", .Cli_Only},
	{.Strategy_Update, "update", "strategy update https://example.invalid/ --key sample --revision 1",
		"noko web strategy update URL --key KEY --revision N [--field NAME]", "Strategy_Update_Request", "Web_Strategy",
		.Read_Public_Write_Local, {"public_web", "web_strategy_local"}, "updates a private saved strategy",
		STRATEGY_SOURCE + "; fresh same-origin public read and matching revision", .Cli_Only},
	{.Model_Learn, "learn", "strategy learn https://example.invalid/ --key sample --model-input --allow-model-input",
		"noko web strategy learn URL --key KEY --model-input --allow-model-input", "Strategy_Model_Create_Request", "Web_Strategy",
		.Send_Model, {"public_web", "web_model_input", "web_strategy_local"}, "separately creates a private saved strategy",
		STRATEGY_MODEL + "; requires a new key", .Separate_Approval_Required},
	{.Model_Update, "update", "strategy update https://example.invalid/ --key sample --revision 1 --model-input --allow-model-input",
		"noko web strategy update URL --key KEY --revision N --model-input --allow-model-input", "Strategy_Model_Update_Request", "Web_Strategy",
		.Send_Model, {"public_web", "web_model_input", "web_strategy_local"}, "separately updates a private saved strategy",
		STRATEGY_MODEL + "; requires a matching revision", .Separate_Approval_Required},
	{.Model_Apply, "apply", "strategy apply https://example.invalid/ --key sample --model-input --allow-model-input",
		"noko web strategy apply URL --key KEY --model-input --allow-model-input", "Strategy_Model_Apply_Request", "Strategy_Items",
		.Send_Model, {"public_web", "web_model_input"}, "reads a private saved strategy",
		STRATEGY_MODEL + "; requires a matching model rule", .Separate_Approval_Required},
}

WEB_EFFECT_OPERATION_COUNT :: len(WEB_EFFECT_FORMS)

@(private)
web_read_limits :: proc(l: ^sm.Effect_Limits) {
	o := web.default_options()
	sm.effect_limit_set(l, .Url_Bytes, web.MAX_URL)
	sm.effect_limit_set(l, .Response_Default_Bytes, u32(o.max_bytes))
	sm.effect_limit_set(l, .Response_Bytes, web.MAX_BYTES)
	sm.effect_limit_set(l, .Chars_Default, u32(o.max_chars))
	sm.effect_limit_set(l, .Chars_Max, web.MAX_CHARS)
	sm.effect_limit_set(l, .Redirects_Default, u32(o.redirects))
	sm.effect_limit_set(l, .Redirects_Max, web.MAX_REDIRECTS)
	sm.effect_limit_set(l, .Timeout_Default_Seconds, u32(o.timeout / time.Second))
	sm.effect_limit_set(l, .Timeout_Seconds, web.MAX_TIMEOUT_SECONDS)
}

@(private)
web_effect_limits :: proc(route: web.Route) -> sm.Effect_Limits {
	l: sm.Effect_Limits
	switch route {
	case .Fetch, .Feed:
		web_read_limits(&l)
		if route == .Feed {
			sm.effect_limit_set(&l, .Feed_Default_Items, u32(web.default_options().limit))
			sm.effect_limit_set(&l, .Feed_Items, web.MAX_FEED_ITEMS)
			sm.effect_limit_set(&l, .Feed_Scan_Entries, web.MAX_ENTRIES)
			sm.effect_limit_set(&l, .Feed_Markup_Angles, web.MAX_ANGLES)
			sm.effect_limit_set(&l, .Markup_Depth, web.XML_LEVELS)
			sm.effect_limit_set(&l, .Field_Bytes, web.MAX_FIELD)
		}
	case .Collect, .Read, .Stop:
		sm.effect_limit_set(&l, .Url_Bytes, collect.SOURCE_LIMIT)
		sm.effect_limit_set(&l, .Key_Bytes, collect.KEY_LIMIT)
		sm.effect_limit_set(&l, .Encoded_Bytes, web.COLLECT_WIRE)
		sm.effect_limit_set(&l, .Timeout_Seconds, web.COLLECT_TIMEOUT_SECONDS)
		if route == .Collect {
			sm.effect_limit_set(&l, .Request_Timeout_Seconds, web.COLLECT_REQUEST_SECONDS)
			sm.effect_limit_set(&l, .Response_Bytes, collect.BODY_LIMIT)
			sm.effect_limit_set(&l, .Link_Url_Bytes, collect.URL_LIMIT)
			sm.effect_limit_set(&l, .Collection_Decoded_Bytes, collect.DECODED_LIMIT)
			sm.effect_limit_set(&l, .Collection_Pages, collect.PAGE_LIMIT)
			sm.effect_limit_set(&l, .Collection_Depth, collect.DEPTH_LIMIT)
			sm.effect_limit_set(&l, .Collection_Queue, collect.QUEUE_LIMIT)
			sm.effect_limit_set(&l, .Collection_Links, collect.LINK_LIMIT)
			sm.effect_limit_set(&l, .Collection_Items, collect.ITEM_LIMIT)
			sm.effect_limit_set(&l, .Collection_Requests, collect.REQUEST_LIMIT)
			sm.effect_limit_set(&l, .Redirects_Max, 1)
		}
	case .Rest_Get, .Rest_Post, .Rest_Put, .Rest_Patch, .Rest_Delete:
		o := web.default_options()
		sm.effect_limit_set(&l, .Url_Bytes, web.MAX_URL)
		sm.effect_limit_set(&l, .Response_Default_Bytes, u32(o.max_bytes))
		sm.effect_limit_set(&l, .Response_Bytes, web.MAX_BYTES)
		sm.effect_limit_set(&l, .Timeout_Default_Seconds, u32(o.timeout / time.Second))
		sm.effect_limit_set(&l, .Timeout_Seconds, web.MAX_TIMEOUT_SECONDS)
		sm.effect_limit_set(&l, .Redirects_Max, 0)
		body := web.MAX_REQUEST_BODY if route == .Rest_Post || route == .Rest_Put || route == .Rest_Patch else 0
		sm.effect_limit_set(&l, .Body_Bytes, u32(body))
	case .Strategy_Show, .Strategy_Apply, .Strategy_Learn, .Strategy_Update, .Model_Apply, .Model_Learn, .Model_Update:
		if route != .Strategy_Show {
			web_read_limits(&l)
			// The strategy CLI has no per-request overrides.
			sm.effect_limit_set(&l, .Response_Bytes, u32(web.default_options().max_bytes))
			sm.effect_limit_set(&l, .Chars_Default, web.MAX_CHARS)
			sm.effect_limit_set(&l, .Timeout_Seconds, u32(web.default_options().timeout / time.Second))
		}
		sm.effect_limit_set(&l, .Url_Bytes, collect.STRATEGY_SOURCE_LIMIT)
		sm.effect_limit_set(&l, .Key_Bytes, collect.KEY_LIMIT)
		sm.effect_limit_set(&l, .Strategy_Bytes, collect.STRATEGY_LIMIT)
		sm.effect_limit_set(&l, .Strategy_Items, collect.STRATEGY_ITEMS)
		if route == .Model_Apply || route == .Model_Learn || route == .Model_Update {
			sm.effect_limit_set(&l, .Model_Input_Bytes, web.MAX_MODEL_INPUT)
			sm.effect_limit_set(&l, .Model_Answer_Bytes, web.MAX_MODEL_ANSWER)
		}
	case .None:
	}
	return l
}

@(private)
service_effects_web :: proc(storage: ^Service_Effects_Storage, n: ^int) -> bool {
	f, found := registry.find("web")
	if !found || !f.any_host || f.local || f.configured_host || len(f.hosts) != 0 ||
	   len(f.credential_hosts) != 0 || f.credential_header != "" || f.credential_prefix != "" ||
	   len(f.operations) != len(WEB_EFFECT_GROUPS) {return false}

	for op in f.operations {
		matches := 0
		for group in WEB_EFFECT_GROUPS {
			if op.id == group.operation && op.effect == group.effect && op.scope == group.scope {matches += 1}
		}
		if matches != 1 {return false}
	}
	for form, i in WEB_EFFECT_FORMS {
		// Bounded synthetic operands exercise the same parser as noko web.
		args: [10]string
		count := 0
		rest := form.args
		for word in strings.split_iterator(&rest, " ") {
			if count >= len(args) {return false}
			args[count] = word
			count += 1
		}
		storage.web_ops[i] = {
			id = form.id, cli = form.cli, input = form.input, output = form.output,
			effect = form.effect, grants = form.grants, persistence = form.persistence, requirements = form.requirements,
			platforms = {.Darwin}, linked = web.route_of(args[:count]) == form.route,
			condition = form.condition, limits = web_effect_limits(form.route),
		}
	}
	for group in WEB_EFFECT_GROUPS {
		if !service_effects_add(storage, n, {id = group.id, family = "web", version = 1,
			operations = storage.web_ops[group.first:group.first+group.count]}) {return false}
	}
	return true
}
