package main

// An external consumer of the flowapi library (design.md A6). It imports only
// the public API: service_create, service_execute, service_destroy and the
// response destructor of the pinned engine. It never sees the Impl, the
// snapshot or the principal.
//
// Checks: the handle stays valid after the constructor's inputs are
// overwritten and the stack and heap are churned; nested lists are correct
// across repeated requests; each response is destroyed once with its own
// allocator, independent of the service lifetime; allocation failure at every
// point of construction and execution leaks nothing and never publishes a
// partial handle; a credential failure never reaches the engine. Exit 0 and one
// line on success; any failure prints a fixed line and exits 1. No socket.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"
import flowapi ".."

TOKEN :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

FIXTURE :: `{"id":"w","nodes":[{"id":"A"},{"id":"B"},{"id":"C"}],` +
	`"steps":[{"id":"x","nodeId":"B"},{"id":"y","nodeId":"A"},{"id":"z","nodeId":"B"}],"entryStepId":"y",` +
	`"transitions":[` +
	`{"fromStepId":"y","target":{"kind":"local","toStepId":"x"}},` +
	`{"fromStepId":"y","target":{"kind":"local","toStepId":"x"}},` +
	`{"fromStepId":"x","target":{"kind":"local","toStepId":"x"}},` +
	`{"fromStepId":"z","target":{"kind":"local","toStepId":"z"}}]}`

QUERY :: `{"query":"query Page($o:Int!,$l:Int!){m:metadata{dependencyCount} links:dependencies(offset:$o,limit:$l){src:fromStep toStep}}","operationName":"Page","variables":{"o":0,"l":2}}`
EXPECT :: `{"data":{"m":{"dependencyCount":4},"links":[{"src":1,"toStep":0},{"src":1,"toStep":0}]}}`

Tracker :: struct {
	backing: mem.Allocator,
	fail_at: int, // fail every request from the Nth on; 0 never fails
	count:   int,
	live:    int,
}

tracker_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	s := cast(^Tracker)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.count += 1
		if s.fail_at > 0 && s.count >= s.fail_at { return nil, .Out_Of_Memory }
	}
	b, err := s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err == nil {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed: s.live += 1
		case .Free: s.live -= 1
		}
	}
	return b, err
}

tracker :: proc(s: ^Tracker) -> mem.Allocator {
	return mem.Allocator{procedure = tracker_proc, data = s}
}

die :: proc(what: string) -> ! {
	fmt.eprintln("flowapi consumer failed:", what)
	os.exit(1)
}

headers_for :: proc(value: string) -> []transport.Header {
	hs := make([]transport.Header, 1, context.temp_allocator)
	hs[0] = transport.Header{"Authorization", value}
	return hs
}

main :: proc() {
	good := strings.concatenate({"Bearer ", TOKEN}, context.temp_allocator)

	// 1. Constructor inputs are borrowed only for the call.
	input := make([]u8, len(FIXTURE))
	token := make([]u8, len(TOKEN))
	copy(input, FIXTURE)
	copy(token, TOKEN)
	tr := Tracker{backing = context.allocator}
	a := tracker(&tr)
	svc, err, _ := flowapi.service_create(input, token, a)
	if err != .None || svc == nil { die("create") }
	for i in 0 ..< len(input) { input[i] = 'Z' }
	for i in 0 ..< len(token) { token[i] = 'Z' }
	delete(input)
	delete(token)

	// 2. Churn the stack and heap, then query repeatedly.
	churn: [8192]u64
	for i in 0 ..< len(churn) { churn[i] = u64(i) * 0x9E3779B97F4A7C15 }
	junk := make([][]u8, 64)
	for i in 0 ..< len(junk) { junk[i] = make([]u8, 1024 + i * 17) }
	for rep in 0 ..< 8 {
		resp, st := flowapi.service_execute(svc, headers_for(good), transmute([]u8)string(QUERY), a)
		if st != .Ok { die("execute") }
		if string(resp.body) != EXPECT { die("response bytes") }
		// 3. A response is destroyed once and may outlive the service.
		if rep == 7 {
			flowapi.service_destroy(&svc)
			if svc != nil { die("slot not cleared") }
			if string(resp.body) != EXPECT { die("response after destroy") }
		}
		gql.destroy_response(&resp, a)
	}
	flowapi.service_destroy(&svc) // idempotent on a cleared slot
	for i in 0 ..< len(junk) { delete(junk[i]) }
	delete(junk)
	if tr.live != 0 { die("leak after destroy") }
	if churn[3] == 0 { die("churn") }

	// 4. A credential failure never reaches the engine.
	svc2, err2, _ := flowapi.service_create(transmute([]u8)string(FIXTURE), transmute([]u8)string(TOKEN), a)
	if err2 != .None { die("create 2") }
	longer := strings.concatenate({good, "0"}, context.temp_allocator)
	bad := [?]string{"", "Bearer", "Bearer x", longer, "bearer " + TOKEN}
	for b in bad {
		_, st := flowapi.service_execute(svc2, headers_for(b), transmute([]u8)string(QUERY), a)
		if st != .Unauthenticated { die("credential accepted") }
	}
	if flowapi.service_resolver_calls(svc2) != 0 { die("resolver ran on denial") }
	flowapi.service_destroy(&svc2)
	if tr.live != 0 { die("leak after second destroy") }

	// 5. Allocation failure at every construction point.
	done := false
	for at in 1 ..= 400 {
		inj := Tracker{backing = context.allocator, fail_at = at}
		s, e, _ := flowapi.service_create(transmute([]u8)string(FIXTURE), transmute([]u8)string(TOKEN), tracker(&inj))
		if e == .None {
			flowapi.service_destroy(&s)
			if inj.live != 0 { die("leak on success path") }
			done = true
			break
		}
		if e != .Out_Of_Memory || s != nil { die("partial handle") }
		if inj.live != 0 { die("leak on construction failure") }
	}
	if !done { die("construction never succeeded") }

	// 6. Allocation failure at every execution point.
	svc3, err3, _ := flowapi.service_create(transmute([]u8)string(FIXTURE), transmute([]u8)string(TOKEN), context.allocator)
	if err3 != .None { die("create 3") }
	exec_done, saw_oom := false, false
	for at in 1 ..= 600 {
		inj := Tracker{backing = context.allocator, fail_at = at}
		resp, st := flowapi.service_execute(svc3, headers_for(good), transmute([]u8)string(QUERY), tracker(&inj))
		if st == .Ok { gql.destroy_response(&resp, tracker(&inj)) }
		if inj.live != 0 { die("leak on execution failure") }
		if st == .Ok {
			exec_done = true // past every allocation point: the non-failing path ran
			break
		}
		if st != .Out_Of_Memory { die("injected failure not reported as out of memory") }
		saw_oom = true
	}
	if !exec_done { die("execution never succeeded") }
	if !saw_oom { die("no execution failure was injected") }
	flowapi.service_destroy(&svc3)

	fmt.println("flowapi consumer ok")
}
