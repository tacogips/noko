package main

import "core:reflect"
import lw "noko:localweb"

PORT :: 4100
LOCAL_ORIGIN :: "http://localhost:4100"
NUMERIC_ORIGIN :: "http://127.0.0.1:4100"

Input :: struct {
	op, arg, host: string,
}

operand :: proc($T: typeid, name: string) -> (T, bool) {
	return reflect.enum_from_name(T, name)
}

parse :: proc(g: ^lw.Account_Guard, arg: string) -> (lw.Account_Result, bool) {
	port, origin := "4100", LOCAL_ORIGIN
	switch arg {
	case "valid":
	case "port_zero": port, origin = "0", "http://localhost:0"
	case "port_eighty": port, origin = "80", "http://localhost:80"
	case "port_leading_zero": port, origin = "04100", "http://localhost:04100"
	case "port_nondigit": port, origin = "410x", "http://localhost:410x"
	case "port_out_of_range": port, origin = "65536", "http://localhost:65536"
	case "numeric_origin": origin = NUMERIC_ORIGIN
	case "origin_case": origin = "http://LOCALHOST:4100"
	case "origin_scheme": origin = "https://localhost:4100"
	case "origin_missing_port": origin = "http://localhost"
	case "origin_wrong_port": origin = "http://localhost:4101"
	case "origin_extra": origin = "http://localhost:4100/"
	case "help", "ordinary", "client", "quota", "nonleading":
		entry, ok := operand(lw.Account_Entry, arg)
		if !ok {return .disabled, false}
		return lw.account_parse(g, entry), true
	case "before_snapshot", "client_mix", "quota_mix", "duplicate", "attached",
	     "unknown", "partial", "alias", "wildcard", "help_mix", "future_bracket",
	     "old_mount_flag", "implicit_environment":
		// The CLI classifies grammar and precedence before invoking the guard.
		return lw.account_parse(g, .refused), true
	case: return .disabled, false
	}
	return lw.account_parse(g, .candidate, port, origin), true
}

preflight :: proc(g: ^lw.Account_Guard, arg: string) -> (lw.Account_Result, bool) {
	outcome: lw.Account_Preflight
	switch arg {
	case "existing": outcome = .existing
	case "absent": outcome = .absent
	case "home_initially_absent": outcome = .home_initially_absent
	case "relative_root", "missing_root", "linked_path", "wrong_owner", "directory_mode",
	     "file_type", "file_mode", "file_links", "acl_present", "acl_error",
	     "equal_home", "inside_home", "contains_home", "intended_home_overlap",
	     "bad_credentials", "incompatible_store", "root_pin_before", "root_pin_after",
	     "origin_round_trip":
		outcome = .refused
	case: return .disabled, false
	}
	return lw.account_preflight(g, outcome), true
}

route :: proc(g: ^lw.Account_Guard, arg, host: string) -> (lw.Account_Result, bool) {
	headers: [5]lw.Header
	headers[0] = {"Host", "127.0.0.1:4100"}
	switch host {
	case "numeric":
	case "localhost": headers[0].value = "localhost:4100"
	case: return .disabled, false
	}
	count := 1
	mounted := true
	head := lw.Account_Head{status = .parsed, method = "GET", target = "/healthz", peer_loopback = true}
	switch arg {
	case "health":
	case "invalid_head": head.status = .invalid_head
	case "too_many_headers": head.status = .too_many_headers
	case "invalid_host":
		headers[1] = {"hOsT", headers[0].value}
		count = 2
	case "invalid_path": head.target = "/%2f"
	case "invalid_origin":
		headers[1], headers[2] = {"Origin", NUMERIC_ORIGIN}, {"origin", "null"}
		count = 3
	case "invalid_csrf":
		headers[1], headers[2] = {"X-Noko-CSRF", "fixture"}, {"X-Riela-CSRF", "fixture"}
		count = 3
	case "invalid_profile":
		headers[1], headers[2] = {"X-Noko-Profile", "default"}, {"X-Riela-Profile", "default"}
		count = 3
	case "invalid_bearer":
		headers[1] = {"Authorization", "Basic fixture"}
		count = 2
	case "media_type":
		headers[1], headers[2] = {"Content-Type", "application/json"}, {"content-type", "text/plain"}
		count = 3
	case "body_too_large": head.announced = 1
	case "method_not_allowed": head.method = "HEAD"
	case "overview": head.target = "/overview"
	case "bootstrap": head.target = "/api/v1/bootstrap"
	case "anonymous_reads": head.target = "/api/v1/instances/fixture/environment"
	case "writes": head.method, head.target = "POST", "/api/v1/instances/fixture/actions"
	case "graphql": head.method, head.target = "POST", "/graphql"
	case "auth_lifecycle": head.method, head.target = "POST", "/api/v1/auth/login/options"
	case "device": head.method, head.target = "POST", "/api/v1/auth/device/info"
	case "account_instances": head.method, head.target = "POST", "/api/v1/account/instances"
	case "account_environment": head.method, head.target = "POST", "/api/v1/account/environment"
	case "account_other": head.target = "/api/v1/account/unknown"
	case "settings": head.target = "/api/v1/settings/api-keys"
	case "workers": head.target = "/api/v1/settings/workers"
	case "editor": head.target = "/api/v1/workflow-editor/generations/1"
	case "unknown": head.target = "/unknown"
	case "reserved": head.target = "/api/v1/pairing/redeem"
	case "root_absent_origin", "root_matching_origin", "root_wrong_origin", "root_query",
	     "root_alias", "root_wrong_method", "root_missing_fetch", "root_duplicate_fetch",
	     "root_wrong_mode", "root_wrong_destination", "root_cross_site", "root_unmounted":
		head.target = "/"
		headers[1] = {"Sec-Fetch-Mode", "navigate"}
		headers[2] = {"Sec-Fetch-Dest", "document"}
		headers[3] = {"Sec-Fetch-Site", "none"}
		count = 4
		switch arg {
		case "root_absent_origin":
		case "root_matching_origin":
			// Match the numeric document's Origin on either candidate Host.
			headers[4] = {"Origin", NUMERIC_ORIGIN}
			count = 5
		case "root_wrong_origin":
			headers[4] = {"Origin", "http://127.0.0.1:4101"}
			count = 5
		case "root_query": head.target = "/?extra=1"
		case "root_alias": head.target = "/%3f"
		case "root_wrong_method": head.method = "HEAD"
		case "root_missing_fetch": count = 3
		case "root_duplicate_fetch":
			headers[4] = {"sec-fetch-mode", "navigate"}
			count = 5
		case "root_wrong_mode": headers[1].value = "cors"
		case "root_wrong_destination": headers[2].value = "iframe"
		case "root_cross_site": headers[3].value = "cross-site"
		case "root_unmounted": mounted = false
		}
	case: return .disabled, false
	}

	scratch: [256]u8
	head.headers = headers[:count]
	return lw.account_route(g, head, mounted, scratch[:]), true
}

// These calls feed concrete observations into the public guard. Only the
// initializer assigns a guard. A recognized operand can still be disabled by
// production, which the replay reports separately from the stored result.
apply :: proc(g: ^lw.Account_Guard, input: Input) -> (lw.Account_Result, bool) {
	op, arg := input.op, input.arg
	if op != "route" && input.host != "none" {return .disabled, false}
	switch op {
	case "parse": return parse(g, arg)
	case "mount":
		conflicts: lw.Account_Mounts
		if arg != "isolated" {
			mount, ok := operand(lw.Account_Mount, arg)
			if !ok {return .disabled, false}
			conflicts = {mount}
		}
		return lw.account_mount(g, conflicts), true
	case "preflight": return preflight(g, arg)
	case "bind":
		listener, ok := operand(lw.Account_Listener, arg)
		if !ok || listener == .none {return .disabled, false}
		observed_port: u16 = PORT
		if listener == .wrong_port {
			listener, observed_port = .exact, PORT + 1
		}
		return lw.account_bind(g, listener, observed_port), true
	case "elect":
		switch arg {
		case "acquired": return lw.account_elect(g, .acquired), true
		case "scope_error", "home_recheck", "control_busy", "stale_socket", "control_error", "incarnation_error":
			return lw.account_elect(g, .refused), true
		}
	case "publish":
		outcome, ok := operand(lw.Account_Publish, arg)
		if ok {return lw.account_publish(g, outcome), true}
	case "announce":
		outcome, ok := operand(lw.Account_Announce, arg)
		if ok {return lw.account_announce(g, outcome), true}
	case "compete":
		if arg == "file" {return lw.account_record_observed(g, .other), true}
	case "withdraw":
		if arg == "file" {return lw.account_record_observed(g, .missing), true}
	case "replace":
		if arg == "replaced" {return lw.account_record_observed(g, .other), true}
		if arg == "removed" {return lw.account_record_observed(g, .missing), true}
	case "restore":
		if arg == "record" {return lw.account_record_observed(g, .exact), true}
	case "pins":
		failures: lw.Account_Pin_Failures
		if arg != "match" {
			pin, ok := operand(lw.Account_Pin, arg)
			if !ok {return .disabled, false}
			failures = {pin}
		}
		return lw.account_pins(g, failures), true
	case "poll", "control", "route_lock", "frame_lock", "send_lock":
		observer, mapped := operand(lw.Account_Observer, op)
		lock, ok := operand(lw.Account_Lock, arg)
		if mapped && ok {return lw.account_observe(g, observer, lock), true}
	case "route": return route(g, arg, input.host)
	case "frame":
		outcome, ok := operand(lw.Account_Frame, arg)
		if ok {return lw.account_frame(g, outcome), true}
	case "send":
		outcome, ok := operand(lw.Account_Send, arg)
		if ok {return lw.account_send(g, outcome), true}
	case "stop":
		if arg == "requested" {return lw.account_stop(g), true}
	case "drain":
		if arg == "all" {return lw.account_drain(g), true}
	case "close_control":
		if arg == "owned_only" {return lw.account_close_control(g), true}
	case "unpublish":
		outcome, ok := operand(lw.Account_Unpublish, arg)
		if ok {return lw.account_unpublish(g, outcome), true}
	case "release":
		if arg == "listener" {return lw.account_release(g), true}
	case "terminal":
		if arg == "none" {return lw.account_terminal(g), true}
	}
	return .disabled, false
}
