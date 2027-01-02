// Fixture harness for the Gmail connector. It exists only in test builds. It
// builds the trusted context from fixed synthetic grants and a synthetic OAuth
// response, binds a numeric loopback listener and a private store root that
// the harness names, and then runs the same parser and executor as noko.
// Arguments before `--` configure the fixture and the rest is the gmail
// command. A build without -define:GMAIL_FIXTURE=true refuses to compile.
package main

import gm "../../../odin/connectors/gmail"
import "core:os"
import "core:strconv"

#assert(gm.FIXTURE, "the Gmail fixture driver needs -define:GMAIL_FIXTURE=true")

OPS := [?]gm.Operation{.Message_Get, .Messages_List, .Messages_Search, .Collect, .Resume, .Digest, .Profile, .Labels, .Thread_Get, .Threads_List, .Attachment_Get}

usage :: proc() -> int {
	os.write_string(os.stderr, "usage: driver --port N --store DIR [--now N] [--expires N] [--step N] [--stop-after N] [--deny OP] [--no-store-write] [--oauth NAME] -- ARGS\n")
	return 2
}

main :: proc() {
	os.exit(run_driver())
}

run_driver :: proc() -> int {
	args := os.args[1:]
	port, store := 0, ""
	now, expires, step, stop_after: i64 = 10, 1_000_000, 0, 0
	deny := ""
	no_write := false
	oauth := "good"
	i := 0
	for i < len(args) && args[i] != "--" {
		switch args[i] {
		case "--no-store-write":
			no_write = true
			i += 1
			continue
		}
		if i + 1 >= len(args) {return usage()}
		value := args[i + 1]
		n, nok := strconv.parse_i64(value)
		switch args[i] {
		case "--port":
			port = int(n)
		case "--store":
			store = value
		case "--now":
			now = n
		case "--expires":
			expires = n
		case "--step":
			step = n
		case "--stop-after":
			stop_after = n
		case "--deny":
			deny = value
		case "--oauth":
			oauth = value
		case:
			return usage()
		}
		if args[i] != "--store" && args[i] != "--deny" && args[i] != "--oauth" && !nok {return usage()}
		i += 2
	}
	if i >= len(args) || port <= 0 || len(store) == 0 {return usage()}
	gmail_args := args[i + 1:]

	body, found := gm.fixture_oauth_response(oauth)
	if !found {return usage()}
	token, token_expires, ost := gm.parse_oauth(body, now)
	if ost != .Ok {
		os.write_string(os.stdout, "{\"ok\":false,\"status\":\"oauth\"}\n")
		return gm.exit_code(ost)
	}
	grants := make([dynamic]gm.Grant, context.allocator)
	defer delete(grants)
	for op in OPS {
		if deny == "" || deny != op_name(op) {
			append(&grants, gm.Grant{account = "acct1", op = op, readonly = true, expires = min(expires, token_expires), store_read = true, store_write = !no_write})
		}
	}
	ctx := gm.Context{principal = "fixture-principal", grants = grants[:], now = now}
	env := gm.Env{ctx = &ctx, port = port, token = token, store_root = store, stop_after = int(stop_after), step = step}
	return gm.run(&env, gmail_args)
}

op_name :: proc(op: gm.Operation) -> string {
	#partial switch op {
	case .Message_Get:
		return "message_get"
	case .Messages_List:
		return "messages_list"
	case .Messages_Search:
		return "messages_search"
	case .Collect:
		return "collect"
	case .Resume:
		return "resume"
	case .Digest:
		return "digest"
	case .Profile:
		return "profile"
	case .Labels:
		return "labels"
	case .Thread_Get:
		return "thread_get"
	case .Threads_List:
		return "threads_list"
	case .Attachment_Get:
		return "attachment_get"
	}
	return "other"
}
