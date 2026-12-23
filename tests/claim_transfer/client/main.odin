package main

// A synthetic host for the process cases. It imports only the public claim API,
// runs one operation against one private store and prints one line.
//
//   client ROOT INSTANCE AUTHORITY OP ARGS...
//
// AUTHORITY is 32 hex digits, or "-" for store-init.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import es "../../../odin/eventstore"

usage :: proc() -> int {
	fmt.eprintln("usage: client ROOT INSTANCE AUTHORITY OP ARGS...")
	return 2
}

number :: proc(text: string, bad: ^bool) -> i64 {
	value, ok := strconv.parse_i64_of_base(text, 10)
	if !ok {
		bad^ = true
	}
	return value
}

route :: proc(text: string, bad: ^bool) -> es.Claim_Route {
	switch text {
	case "local":
		return .Local
	case "remote":
		return .Remote_Only
	}
	bad^ = true
	return .Remote_Only
}

// OWNER EXEC REV GEN DEADLINE ROUTE
binding :: proc(args: []string, bad: ^bool) -> es.Claim_Binding {
	return es.Claim_Binding{args[0], args[1], args[2], number(args[3], bad), number(args[4], bad), route(args[5], bad)}
}

nibble :: proc(c: u8, bad: ^bool) -> u8 {
	switch c {
	case '0' ..= '9':
		return c - '0'
	case 'a' ..= 'f':
		return c - 'a' + 10
	}
	bad^ = true
	return 0
}

fail :: proc(e: es.Claim_Error) -> int {
	fmt.println("error", es.claim_error_slug(e))
	return 1
}

binding_text :: proc(b: es.Claim_Binding) -> string {
	return fmt.tprintf("%s/%s/%s/%d", b.owner, b.execution, b.revision, b.generation)
}

show :: proc(receipt: ^es.Claim_Receipt, err: es.Claim_Error) -> int {
	defer es.claim_receipt_destroy(receipt)
	if err != .None {
		return fail(err)
	}
	winner := binding_text(receipt.winner) if receipt.has_winner else "-"
	fmt.printfln(
		"ok outcome=%v reason=%v candidate=%d replay=%d binding=%s winner=%s",
		receipt.outcome,
		receipt.reason,
		receipt.candidate,
		1 if receipt.replayed else 0,
		binding_text(receipt.binding),
		winner,
	)
	return 0
}

run :: proc(args: []string) -> int {
	if len(args) < 4 {
		return usage()
	}
	root, instance, hex, op := args[0], args[1], args[2], args[3]
	rest := args[4:]
	if op == "store-init" {
		authority, err := es.claim_store_init(root, instance)
		if err != .None {
			return fail(err)
		}
		fmt.print("authority ")
		for b in authority {
			fmt.printf("%02x", b)
		}
		fmt.println()
		return 0
	}
	bad := false
	scope := es.Claim_Scope{instance = instance}
	if len(hex) != 32 {
		return usage()
	}
	for i in 0 ..< 16 {
		scope.authority[i] = nibble(hex[2 * i], &bad) << 4 | nibble(hex[2 * i + 1], &bad)
	}
	switch op {
	case "init":
		// REQ ROUTINE OWNER EXEC REV DEADLINE ROUTE NOW
		if len(rest) != 8 {
			return usage()
		}
		req := es.Claim_Initialize_Request{rest[0], rest[1], rest[2], rest[3], rest[4], number(rest[5], &bad), route(rest[6], &bad), number(rest[7], &bad)}
		if bad {
			return usage()
		}
		receipt, err := es.claim_initialize(root, scope, req)
		return show(&receipt, err)
	case "enqueue":
		// REQ ROUTINE OCC BINDING NOW
		if len(rest) != 10 {
			return usage()
		}
		req := es.Claim_Enqueue_Request{rest[0], rest[1], rest[2], binding(rest[3:9], &bad), number(rest[9], &bad)}
		if bad {
			return usage()
		}
		receipt, err := es.claim_enqueue(root, scope, req)
		return show(&receipt, err)
	case "transfer":
		// REQ ROUTINE BINDING OWNER EXEC REV DEADLINE ROUTE AUTH NOW
		if len(rest) != 15 {
			return usage()
		}
		req := es.Claim_Transfer_Request {
			request = rest[0],
			routine = rest[1],
			expected = binding(rest[2:8], &bad),
			owner = rest[8],
			execution = rest[9],
			revision = rest[10],
			deadline = number(rest[11], &bad),
			route = route(rest[12], &bad),
			authorized = rest[13] == "1",
			now = number(rest[14], &bad),
		}
		if bad {
			return usage()
		}
		receipt, err := es.claim_transfer(root, scope, req)
		return show(&receipt, err)
	case "claim":
		// REQ ROUTINE OCC CANDIDATE BINDING GRANT NOW
		if len(rest) != 12 {
			return usage()
		}
		req := es.Claim_Dispatch_Request{rest[0], rest[1], rest[2], number(rest[3], &bad), binding(rest[4:10], &bad), rest[10] == "1", number(rest[11], &bad)}
		if bad {
			return usage()
		}
		receipt, err := es.claim_dispatch(root, scope, req)
		return show(&receipt, err)
	case "inspect":
		// ROUTINE OCC [REQ]
		if len(rest) != 2 && len(rest) != 3 {
			return usage()
		}
		request := rest[2] if len(rest) == 3 else ""
		view, err := es.claim_inspect(root, scope, rest[0], rest[1], request)
		defer es.claim_view_destroy(&view)
		if err != .None {
			return fail(err)
		}
		winner := binding_text(view.winner) if view.has_winner else "-"
		record := fmt.tprintf("%v/%v/%d", view.record_outcome, view.record_reason, view.record_candidate) if view.has_record else "-"
		fmt.printfln("ok current=%s queued=%d winner=%s record=%s", binding_text(view.current), view.queued, winner, record)
		return 0
	}
	return usage()
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	code := run(os.args[1:])
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		fmt.eprintln("memory ownership failure")
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	free_all(context.temp_allocator)
	os.exit(code)
}
