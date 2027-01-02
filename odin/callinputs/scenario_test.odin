#+test
package callinputs

import "base:runtime"
import "core:mem"
import "core:testing"

@(test)
scenario_decodes_all_responses_and_consumes_in_order :: proc(t: ^testing.T) {
	source :: `{"mode":"strict","turns":{"ignored":true},"nodes":{
		"ask":[{"output":{"z":0,"a":1}},{"delayMs":600000,"output":{"later":true}},{"error":"private"}],
		"legacy":{"provider":"fixture","model":"configured","when":"always","payload":{"n":3},"usage":{"inputTokens":42}}
	}}`
	bytes: [len(source)]u8
	copy(bytes[:],source)
	s,err := parse_scenario(bytes[:],256,context.allocator)
	defer release_scenario(&s)
	if !testing.expect(t,err == .None && s != nil) {return}
	mem.zero_slice(bytes[:])
	testing.expect(t,scenario_covers(s,"ask") && !scenario_covers(s,"absent"))
	one := next_response(s,"ask")
	two := next_response(s,"ask")
	three := next_response(s,"ask")
	four := next_response(s,"ask")
	legacy := next_response(s,"legacy")
	testing.expect(t,one.kind == .Output && one.delay_ms == 0 && string(one.output) == `{"a":1,"z":0}`)
	testing.expect(t,two.kind == .Output && two.delay_ms == 600000 && string(two.output) == `{"later":true}`)
	testing.expect(t,three.kind == .Error && len(three.output) == 0 && four.kind == .Absent)
	testing.expect(t,legacy.kind == .Output && string(legacy.output) == `{"payload":{"n":3},"when":"always"}`)
	testing.expect(t,next_response(s,"legacy").kind == .Absent)
}

@(test)
scenario_rejects_malformed_unused_queues :: proc(t: ^testing.T) {
	head :: `{"mode":"strict","nodes":{"ask":[{"output":{}}],`
	for extra in ([?]string{
		`"\u0061sk":[{"output":{}}]}}`, `"bad":[{"delayMs":-1,"output":{}}]}}`,
		`"bad":[{"delayMs":600001,"output":{}}]}}`, `"bad":[{"output":{},"usage":{"inputTokens":0.5}}]}}`,
		`"bad":[{"output":{"answer":"1234567890123456789012345678901234567890"}}]}}`,
		`"bad":[{"error":"private","output":{}}]}}`, `"bad":[{"output":{"s":"\u0000"}}]}}`,
		`"bad":[{"output":{}}]}} trailing`, `"bad":[]}}`,
	}) {
		buf: [512]u8
		n := copy(buf[:],head)
		n += copy(buf[n:],extra)
		s,err := parse_scenario(buf[:n],32,context.allocator)
		testing.expect(t,s == nil && err != .None)
		release_scenario(&s)
	}
}

@(private)
Allocations :: struct {calls, fail, live: int}

@(private)
fail_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, align: int, old: rawptr, old_size: int,
                      loc := #caller_location) -> ([]u8,mem.Allocator_Error) {
	state := (^Allocations)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		state.calls += 1
		if state.calls == state.fail {return nil,.Out_Of_Memory}
		state.live += 1
	case .Free:
		if old != nil {state.live -= 1}
	}
	return runtime.heap_allocator_proc(nil,mode,size,align,old,old_size,loc)
}

@(test)
scenario_constructor_cleans_up_partial_allocations :: proc(t: ^testing.T) {
	source :: `{"mode":"strict","nodes":{"ask":[{"output":{}}]}}`
	for fail in 1..=5 {
		state := Allocations{fail=fail}
		a := mem.Allocator{procedure=fail_allocate,data=&state}
		s,err := parse_scenario(transmute([]u8)string(source),128,a)
		if fail <= 4 {testing.expect(t,s == nil && err == .Out_Of_Memory)}
		else {testing.expect(t,s != nil && err == .None)}
		release_scenario(&s)
		testing.expect(t,state.live == 0)
	}
}
