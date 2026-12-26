#+test
package specialistcli

import "base:runtime"
import "core:strings"
import "core:testing"

// Refuses one allocation or growth, counted from one, or with all every one.
// Zero and no all refuse nothing. Frees always reach the backing allocator.
@(private)
Refusing :: struct {
	backing:        runtime.Allocator,
	calls, fail_at: int,
	all, refused:   bool,
}

@(private)
refusing_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.calls += 1
		if r.all || r.calls == r.fail_at {
			r.refused = true
			return nil, .Out_Of_Memory
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
identifier_position_and_value_forms_are_free :: proc(t: ^testing.T) {
	first, first_ok := parse({"status", "job", "--state-root", "dir"})
	second, second_ok := parse({"status", "--state-root=dir", "job"})
	testing.expect(t, first_ok && second_ok)
	testing.expect_value(t, first.id, "job")
	testing.expect_value(t, second.id, "job")
	testing.expect_value(t, first.values[.State_Root], second.values[.State_Root])
}

@(test)
malformed_arguments_are_usage_errors :: proc(t: ^testing.T) {
	cases := [][]string {
		{"status"},
		{"status", "a", "b"},
		{"smoke", "a"},
		{"status", "a", "--state-root"},
		{"status", "a", "--state-root="},
		{"status", "a", "--state-root", "--help"},
		{"status", "a", "--state-root", "x", "--state-root", "x"},
		{"status", "a", "--workflow", "w"},
		{"status", "a", "--help"},
		{"reconcile", "--event-id", "e"},
		{"reconcile", "--task-id", "t"},
	}
	for tail in cases {
		_, ok := parse(tail)
		testing.expectf(t, !ok, "accepted %v", tail)
	}
	help, ok := parse({"smoke", "-h"})
	testing.expect(t, ok && help.help)
}

@(test)
execute_and_serve_bare_flags_take_no_value :: proc(t: ^testing.T) {
	served, ok := parse({"serve", "--once", "--limit=2", "--cursor", "c"})
	testing.expect(t, ok && served.route == .None && .Once in served.present)
	testing.expect_value(t, served.values[.Limit], "2")
	for tail in ([][]string {
		{"execute"},
		{"serve", "extra"},
		{"serve", "--once=true"},
		{"serve", "--once", "true"},
		{"serve", "--once", "--event-id", "e"},
		{"execute", "a", "--once"},
		{"status", "a", "--once"},
		{"serve", "--once", "--mock-workflow", "w"},
		{"serve", "--once", "--workflow", "w"},
		{"serve", "--once", "--specialist-config", "s"},
		{"serve", "--once", "--mock-scenario", "m", "--variables", "{}"},
	}) {
		_, accepted := parse(tail)
		testing.expectf(t, !accepted, "accepted %v", tail)
	}
}

@(test)
launch_grants_are_complete_and_single_route :: proc(t: ^testing.T) {
	claude, claude_ok := parse({"execute", "a", "--authorize-launch", "--claude", "/c", "--home", "/h"})
	testing.expect(t, claude_ok && claude.route == .Claude)
	codex, codex_ok := parse({"execute", "a", "--authorize-launch", "--codex", "/c", "--trusted-profile", "--home", "/h", "--model", "m", "--node", "n"})
	testing.expect(t, codex_ok && codex.route == .Codex)
	agy, agy_ok := parse({"execute", "a", "--authorize-launch", "--antigravity", "/a", "--scratch-root", "/s", "--model", "m", "--node", "n"})
	testing.expect(t, agy_ok && agy.route == .Antigravity)
	protocol, protocol_ok := parse({"serve", "--once", "--authorize-launch", "--protocol", "p", "--grant-launcher", "p", "--executable", "/e", "--scratch-root", "/s", "--model", "m", "--grant-model", "m", "--node", "n"})
	testing.expect(t, protocol_ok && protocol.route == .Protocol)
	for tail in ([][]string {
		{"execute", "a", "--authorize-launch"},
		{"execute", "a", "--claude", "/c", "--home", "/h"},
		{"execute", "a", "--authorize-launch", "--claude", "/c"},
		{"execute", "a", "--authorize-launch", "--claude", "/c", "--home", "/h", "--node", "n"},
		{"execute", "a", "--authorize-launch", "--claude", "/c", "--home", "/h", "--codex", "/x"},
		{"execute", "a", "--authorize-launch", "--codex", "/c", "--home", "/h", "--model", "m", "--node", "n"},
		{"execute", "a", "--authorize-launch", "--claude", "--home", "/h"},
	}) {
		_, accepted := parse(tail)
		testing.expectf(t, !accepted, "accepted %v", tail)
	}
}

@(test)
deadline_stays_inside_the_runner_bound :: proc(t: ^testing.T) {
	for good in ([2]string{"1", "86399000"}) {
		_, ok := parse({"execute", "a", "--deadline-ms", good})
		testing.expectf(t, ok, "refused %q", good)
	}
	for bad in ([4]string{"0", "86399001", "x", "1.5"}) {
		_, ok := parse({"execute", "a", "--deadline-ms", bad})
		testing.expectf(t, !ok, "accepted %q", bad)
	}
	_, negative := parse({"execute", "a", "--deadline-ms=-1"})
	testing.expect(t, !negative)
}

@(test)
canonical_readers_return_exact_slices :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	document := `{"events":[{"id":"e1"},{"id":"e\n2"}],"n":1.50}`
	events, found := json_member(document, "events")
	testing.expect(t, found)
	items, listed := json_elements(events)
	testing.expect(t, listed && len(items) == 2)
	id, has_id := json_member(items[1], "id")
	text, decoded := json_text(id)
	testing.expect(t, has_id && decoded && text == "e\n2")
	number, _ := json_member(document, "n")
	testing.expect_value(t, number, "1.50")
	_, missing := json_member(document, "id")
	testing.expect(t, !missing)
	_, not_text := json_text(number)
	testing.expect(t, !not_text)

	// Lookups allocate nothing, so a refusal cannot look like an absent member.
	temporary := context.temp_allocator
	none := Refusing{backing = temporary, all = true}
	context.temp_allocator = {refusing_proc, &none}
	again, still_found := json_member(document, "events")
	_, still_missing := json_member(document, "id")
	escaped, has_escaped := json_member(`{"a\n":[{"b":"}]"}],"z":true}`, "z")
	context.temp_allocator = temporary
	testing.expect(t, still_found && again == events && !still_missing && !none.refused)
	testing.expect(t, has_escaped && escaped == "true")
	list_is_whole_or_absent(t)
}

// A list is returned whole or not at all. The caller frees the temporary memory.
@(private = "file")
list_is_whole_or_absent :: proc(t: ^testing.T) {
	// Twenty items need more than one growth of the list.
	array := `[0,1,2,3,4,5,6,7,8,9,"10",{"n":11},[12],13,14,15,16,17,18,19]`
	want := [20]string{"0", "1", "2", "3", "4", "5", "6", "7", "8", "9", `"10"`, `{"n":11}`, "[12]", "13", "14", "15", "16", "17", "18", "19"}
	temporary := context.temp_allocator
	refused_runs := 0
	for fail_at := 1; fail_at <= 100; fail_at += 1 {
		// One refusal only: every later growth is permitted.
		r := Refusing{backing = temporary, fail_at = fail_at}
		context.temp_allocator = {refusing_proc, &r}
		items, ok := json_elements(array)
		context.temp_allocator = temporary
		if r.refused {
			refused_runs += 1
			testing.expectf(t, !ok && items == nil && len(items) == 0, "allocation %d left %d items", fail_at, len(items))
			continue
		}
		if !testing.expect(t, ok && len(items) == len(want)) {return}
		for item, i in items {
			testing.expect_value(t, item, want[i])
			// Each item borrows the input.
			start := uintptr(raw_data(item)) - uintptr(raw_data(array))
			testing.expect(t, start < uintptr(len(array)))
		}
		break
	}
	testing.expect(t, refused_runs >= 2, "no growth after the first was refused")
	for bad in ([4]string{"[1,x]", "[1,2", "[1]x", "{}"}) {
		items, ok := json_elements(bad)
		testing.expectf(t, !ok && items == nil, "accepted %q", bad)
	}
	empty, empty_ok := json_elements("[]")
	testing.expect(t, empty_ok && len(empty) == 0)
	retry, retry_ok := json_elements(array)
	testing.expect(t, retry_ok && len(retry) == len(want))
}

@(test)
signed_numbers_never_wrap :: proc(t: ^testing.T) {
	high, high_ok := parse_i64("9223372036854775807")
	low, low_ok := parse_i64("-9223372036854775808")
	testing.expect(t, high_ok && high == max(i64))
	testing.expect(t, low_ok && low == min(i64))
	for bad in ([5]string{"9223372036854775808", "-9223372036854775809", "", "+", "1_0"}) {
		_, ok := parse_i64(bad)
		testing.expectf(t, !ok, "accepted %q", bad)
	}
}

@(test)
canonical_json_sorts_nested_keys :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	testing.expect(t, canonical(` {"z":{"b":1,"a":2},"a":0,"a":"\u00e9\n"} `, &b))
	testing.expect_value(t, strings.to_string(b), `{"a":"é\n","z":{"a":2,"b":1}}`)
	for bad in ([6]string{"", "{", "[1,]", "01", `"\ud800"`, "{} x"}) {
		strings.builder_reset(&b)
		testing.expectf(t, !canonical(bad, &b), "accepted %q", bad)
	}

	// Refuse one member insertion, string growth or output growth at a time. A
	// success must still hold exactly the expected bytes.
	source := `{"z":{"b":1.50,"a":"\u0041"},"dup":1,"a\n":[{"y":2,"x":1e+3}],"dup":{"long":"0123456789012345678901234567890123456789"}}`
	want := `{"a\n":[{"x":1e+3,"y":2}],"dup":{"long":"0123456789012345678901234567890123456789"},"z":{"a":"A","b":1.50}}`
	temporary := context.temp_allocator
	defer free_all(temporary)
	failures := 0
	for fail_at := 1; fail_at <= 1000; fail_at += 1 {
		r := Refusing{backing = temporary, fail_at = fail_at}
		out_refusing := Refusing{backing = context.allocator}
		context.temp_allocator = {refusing_proc, &r}
		out := strings.builder_make({refusing_proc, &out_refusing})
		ok := canonical(source, &out)
		context.temp_allocator = temporary
		if ok {testing.expectf(t, strings.to_string(out) == want, "scratch %d changed %q", fail_at, strings.to_string(out))}
		if !ok {failures += 1}
		strings.builder_destroy(&out)
		if !r.refused {
			testing.expect(t, ok)
			break
		}
	}
	testing.expect(t, failures > 4, "no scratch refusal was reported")
	failures = 0
	for fail_at := 1; fail_at <= 1000; fail_at += 1 {
		r := Refusing{backing = context.allocator, fail_at = fail_at}
		out := strings.builder_make({refusing_proc, &r})
		ok := canonical(source, &out)
		if ok {testing.expectf(t, strings.to_string(out) == want, "output %d changed %q", fail_at, strings.to_string(out))}
		if !ok {failures += 1}
		strings.builder_destroy(&out)
		if !r.refused {
			testing.expect(t, ok)
			break
		}
	}
	testing.expect(t, failures > 0, "no output refusal was reported")

	// The request payload, with escapes in the workflow and the configuration.
	// A success under any refused growth holds exactly the whole request.
	workflow := "w\"f"
	config := "line\n\"q\"\\\t\x01 0123456789012345678901234567890123456789012345678901234567890123456789"
	variables := `{"long":"0123456789012345678901234567890123456789012345678901234567890123456789"}`
	request := `{"specialistConfig":"line\n\"q\"\\\t\u0001 0123456789012345678901234567890123456789012345678901234567890123456789","variables":{"long":"0123456789012345678901234567890123456789012345678901234567890123456789"},"workflow":"w\"f"}`
	failures = 0
	for fail_at := 1; fail_at <= 1000; fail_at += 1 {
		r := Refusing{backing = context.allocator, fail_at = fail_at}
		out := strings.builder_make({refusing_proc, &r})
		ok := payload_checked(&out, workflow, config, variables)
		if ok {testing.expectf(t, strings.to_string(out) == request, "payload %d changed %q", fail_at, strings.to_string(out))}
		if !ok {failures += 1}
		strings.builder_destroy(&out)
		if !r.refused {
			testing.expect(t, ok)
			break
		}
	}
	testing.expect(t, failures > 2, "no payload refusal was reported")

	// The submission reply, for a long escaped id.
	id := "q\"\\\n0123456789012345678901234567890123456789012345678901234567890123456789"
	for created in ([2]bool{false, true}) {
		reply := `{"created":false,"state":"queued","taskId":"q\"\\\n0123456789012345678901234567890123456789012345678901234567890123456789"}` + "\n"
		if created {reply = `{"created":true,"state":"queued","taskId":"q\"\\\n0123456789012345678901234567890123456789012345678901234567890123456789"}` + "\n"}
		failures = 0
		for fail_at := 1; fail_at <= 1000; fail_at += 1 {
			r := Refusing{backing = context.allocator, fail_at = fail_at}
			out := strings.builder_make({refusing_proc, &r})
			ok := submit_reply(&out, id, created)
			if ok {testing.expectf(t, strings.to_string(out) == reply, "reply %d changed %q", fail_at, strings.to_string(out))}
			if !ok {failures += 1}
			strings.builder_destroy(&out)
			if !r.refused {
				testing.expect(t, ok)
				break
			}
		}
		testing.expect(t, failures > 2, "no reply refusal was reported")
	}
}
