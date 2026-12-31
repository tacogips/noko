#+build darwin
package main

import "base:runtime"
import "core:fmt"
import "core:sys/posix"
import q "../../agentquota"
import operator "../../operator"
import local "../../quotaquery/local"
import args "subscriptionargs"

@(private = "file")
stage_subscription :: proc(table: ^local.Table, request: args.Request, attempt: local.Attempt, storage: []u8) -> ([]u8, q.Code) {
	poll, code := local.begin(table, request.selector, request.executable_assertion, attempt)
	if code != .Ok {return nil, code}
	published_ok := false
	defer if !published_ok {_ = local.cancel(table, poll)}
	outcome := local.supervise(table, poll, attempt, runtime.heap_allocator())
	if subscription_cleanup_failed(outcome.cleanup) {return nil, .Cleanup_Failed}
	candidate := local.prepare(table, poll, outcome)
	if code = subscription_result_code(candidate); code != .Ok {return nil, code}
	checked, valid := view(candidate)
	if !valid {return nil, .Malformed}
	value, fits := project(checked, storage)
	if !fits {return nil, .Oversize}
	published := local.publish(table, poll, outcome, attempt)
	if code = subscription_result_code(published); code != .Ok {return nil, code}
	if published != candidate {return nil, .Mismatched_Response}
	published_ok = true
	return value, .Ok
}

@(private = "file")
read_subscription :: proc(request: args.Request, reserved_fds: []i32, storage: []u8) -> ([]u8, q.Code) {
	table: local.Table
	attempt := local.Attempt{check = subscription_stop_code}
	code := local.open(&table, local.Open_Options{
		mode = .CLI, audience = "local", profile_dir = request.profile_dir,
		fd = request.fd, reserved_fds = reserved_fds, attempt = attempt,
	})
	if code != .Ok {return nil, code}
	value, result := stage_subscription(&table, request, attempt, storage)
	// supervise has joined before returning. The authorized bridge and all
	// local pins are released before either process stream receives bytes.
	local.stop(&table)
	if close_code := local.close(&table); close_code != .Ok {return nil, close_code}
	return value, result
}

// The process owns both output descriptors and runs this command once.
// The offline consumer supplies its own owned pipes to the same entry.
subscription_run :: proc(route: args.Route, tail: []string, out_fd, err_fd: posix.FD) -> int {
	request: args.Request
	action := args.Action.Usage
	if route == .Leaf {request, action = args.parse(tail)}

	signals: Subscription_Signals
	ready := subscription_signals_start(&signals)
	storage: [SUBSCRIPTION_VALUE_LIMIT + 1]u8
	text := ""
	diagnostic := ""
	status := 0
	switch {
	case !ready:
		status, diagnostic = 1, subscription_failure(.Temporary)
		if action == .Poll && posix.close(posix.FD(request.fd)) != .OK {
			diagnostic = subscription_failure(.Cleanup_Failed)
		}
	case route == .Listing || action == .Help:
		value: []u8
		ok: bool
		if route == .Listing {
			value, ok = operator.render_queries(storage[:SUBSCRIPTION_VALUE_LIMIT])
		} else {
			value, ok = operator.render_query(.Subscription_Usage, storage[:SUBSCRIPTION_VALUE_LIMIT])
		}
		if ok {text = string(value)} else {status, diagnostic = 1, subscription_failure(.Oversize)}
	case action == .Usage:
		status, diagnostic = 2, "usage"
	case action == .Unsupported:
		status, diagnostic = 1, subscription_failure(.Unsupported)
	case action == .Poll:
		reserved := [2]i32{i32(out_fd), i32(err_fd)}
		value, code := read_subscription(request, reserved[:], storage[:SUBSCRIPTION_VALUE_LIMIT])
		if code == .Ok {
			storage[len(value)] = '\n'
			text = string(storage[:len(value) + 1])
		} else {
			status, diagnostic = 1, subscription_failure(code)
		}
	}

	sink, sink_code := subscription_sink_start()
	if status == 0 && sink_code == .Ok {
		if code := subscription_write(&sink, out_fd, text, action == .Poll); code != .Ok {
			status, diagnostic = 1, subscription_failure(code)
		}
	}
	if posix.close(out_fd) != .OK && status == 0 {
		status, diagnostic = 1, subscription_failure(.Cleanup_Failed)
	}
	if sink_code != .Ok {status = 1}
	if status != 0 && sink_code == .Ok && signals.installed != 0 {
		line: [96]u8
		message := fmt.bprintf(line[:], "noko ai subscription-usage: %s\n", diagnostic)
		if subscription_write(&sink, err_fd, message, false) != .Ok && status == 2 {status = 1}
	}
	if posix.close(err_fd) != .OK {status = 1}
	if !subscription_signals_end(&signals) {status = 1}
	return status
}

subscription_main :: proc(route: args.Route, tail: []string) -> int {
	return subscription_run(route, tail, 1, 2)
}
