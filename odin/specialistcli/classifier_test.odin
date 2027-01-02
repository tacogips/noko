#+test
package specialistcli

import sp "../specialist"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
POLICY :: `{"account":"desk","room":"!r:x","classifier":"route","eligible":[{"id":"help","workflow":"support"}],"priority":["help"]}`
@(private = "file")
VOTE :: `[{"specialistId":"help","kind":"claim","reason":"invoice\n\u00e9"}]`

@(private = "file")
test_id :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > 128 {return false}
	for c in text {
		if c < 'a' || c > 'z' {return false}
	}
	return true
}

@(test)
classifier_strict_policy_and_votes :: proc(t: ^testing.T) {
	policy, valid := classifier_policy(POLICY, len(POLICY), test_id)
	if !testing.expect(t, valid) {return}
	testing.expect_value(t, policy.count, 1)
	testing.expect_value(t, policy.eligible[0], sp.Classifier_Candidate{"help", "support"})
	for wire in ([]string{
		POLICY + "null",
		`{"account":"desk","room":"!r:x","classifier":"route","eligible":[],"priority":[]}`,
		`{"account":"desk","room":"!r:x","classifier":"route","eligible":[{"id":"help","workflow":"route"}],"priority":[]}`,
		`{"account":"desk","room":"!r:x","classifier":"route","eligible":[{"id":"help","workflow":"support"}],"priority":["foreign"]}`,
		`{"account":"desk","room":"!r:x","classifier":"route","eligible":[{"id":"help","workflow":"support"}],"priority":["help","help"]}`,
		`{"account":"desk","\u0061ccount":"desk","room":"!r:x","classifier":"route","eligible":[{"id":"help","workflow":"support"}],"priority":[]}`,
		`{"account":"desk","room":"!r:x","classifier":"route","eligible":[{"id":"help","workflow":"support","extra":""}],"priority":[]}`,
	}) {
		_, accepted := classifier_policy(wire, 1 << 20, test_id)
		testing.expect(t, !accepted, wire)
	}
	votes, accepted := classifier_votes(VOTE, len(VOTE), policy.eligible[:policy.count])
	testing.expect(t, accepted)
	testing.expect_value(t, votes.items[0], sp.Classifier_Vote{"help", .Claim})
	eligible := []sp.Classifier_Candidate{{"help", "support"}, {"billing", "invoice"}}
	for wire in ([]string{
		VOTE + "[]", VOTE[:len(VOTE)-1], VOTE + "\x00", "{}",
		`[{"specialistId":"foreign","kind":"claim","reason":"help"}]`,
		`[{"specialistId":"help","kind":"cancel","reason":"help"}]`,
		`[{"specialistId":"help","kind":"claim","reason":"\u0000"}]`,
		`[{"specialistId":"help","kind":"claim","reason":"\ud800"}]`,
		`[{"specialistId":"help","kind":"claim","reason":"help","\u0072eason":"extra"}]`,
		`[{"specialistId":"help","kind":"claim","reason":"help","workflow":"invoice"}]`,
		`[{"specialistId":"help","kind":"claim","reason":"help"},{"specialistId":"help","kind":"claim","reason":"second"}]`,
		`[{"specialistId":"help","kind":"claim","reason":"` + "\xff" + `"}]`,
	}) {
		_, ok := classifier_votes(wire, 65536, eligible)
		testing.expect(t, !ok)
	}
	_, oversized := classifier_votes(VOTE, len(VOTE) - 1, eligible)
	testing.expect(t, !oversized)
	empty, allowed := classifier_votes("[]", 2, eligible)
	testing.expect(t, allowed && empty.count == 0)
}

@(private = "file")
Classifier_Test_Memory :: struct {
	backing: mem.Allocator,
	allocations, fail_at: int,
}

@(private = "file")
classifier_test_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	memory := (^Classifier_Test_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		memory.allocations += 1
		if memory.fail_at != 0 && memory.allocations >= memory.fail_at {return nil, .Out_Of_Memory}
	}
	return memory.backing.procedure(memory.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
classifier_decoder_allocation_refusal :: proc(t: ^testing.T) {
	scratch := context.temp_allocator
	measure := Classifier_Test_Memory{backing = scratch}
	context.temp_allocator = {classifier_test_allocator, &measure}
	_, parsed := classifier_policy(POLICY, len(POLICY), test_id)
	context.temp_allocator = scratch
	if !testing.expect(t, parsed && measure.allocations > 0) {return}
	for fail_at in 1..=measure.allocations {
		memory := Classifier_Test_Memory{backing = scratch, fail_at = fail_at}
		context.temp_allocator = {classifier_test_allocator, &memory}
		policy, ok := classifier_policy(POLICY, len(POLICY), test_id)
		context.temp_allocator = scratch
		testing.expect(t, !ok && policy.count == 0)
	}
	context.temp_allocator = mem.nil_allocator()
	_, votes := classifier_votes(VOTE, len(VOTE), {{"help", "support"}})
	context.temp_allocator = scratch
	testing.expect(t, !votes)
}

@(test)
classifier_cli_scope :: proc(t: ^testing.T) {
	full := []string{"serve", "--transport-config", "matrix.json", "--classifier", "policy.json", "--authorize-launch", "--claude", "/private/claude", "--home", "/private/agent"}
	command, parsed := parse(full)
	testing.expect(t, parsed && .Classifier in command.present)
	for tail in ([]string{"--mock-scenario", "--workflow", "--specialist-config", "--variables"}) {
		extra := make([dynamic]string, context.temp_allocator)
		append(&extra, ..full)
		append(&extra, tail, "value")
		_, ok := parse(extra[:])
		testing.expect(t, !ok)
	}
	_, missing_grant := parse(full[:5])
	testing.expect(t, !missing_grant)
	_, wrong_leaf := parse({"execute", "id", "--classifier", "policy.json"})
	testing.expect(t, !wrong_leaf)
	testing.expect(t, classifier_matrix_only(`{"matrix":{}}`))
	testing.expect(t, !classifier_matrix_only(`{"matrix":{},"tracker":{}}`))
	testing.expect(t, !classifier_matrix_only(`{"matrix":{},"matrix":{}}`))
	b := strings.builder_make(context.temp_allocator)
	usage(.Serve, &b)
	testing.expect(t, strings.contains(strings.to_string(b), "--classifier FILE"))
}
