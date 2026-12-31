package x

import "core:mem"
import "core:testing"
import sa "../socialauth"
import soc "../soceffects"
import "spec"

@(test)
x_input_parse_legacy_and_refuse_unwired_rules :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	legacy := []string{"update_stream_rules", "--account", "writer", "--grant", "update_stream_rules",
		"--arguments", `{"addJSON":"[{\"value\":\"fixture\"}]","dryRun":false}`, "--select", "summary", "--plan"}
	command, ok := parse(legacy, a)
	testing.expect(t, ok)
	testing.expect_value(t, command.verb, Verb.Plan)
	testing.expect_value(t, command.primary, spec.Right{41, "update_stream_rules"})

	legacy[6] = `{"addJSON":"[{\"value\":\"fixture\"}]","dryRun":true}`
	_, live_grant := parse(legacy, a)
	legacy[4] = "rules.validate"
	_, validate_grant := parse(legacy, a)
	_, validate_read := parse(legacy[:9], a)
	testing.expect(t, !live_grant && !validate_grant && !validate_read)
	legacy[0] = "rules.validate"
	_, right_as_op := parse(legacy, a)
	testing.expect(t, !right_as_op)
}

@(test)
x_input_refuses_nested_equivalent_keys_before_lowering :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	for raw in ([?]string{
		`{"list":[{"a":1,"\u0061":2}]}`,
		`{"list":[{"é":1,"e\u0301":2}]}`,
		`{"list":[{"K":1,"\u212a":2}]}`,
	}) {
		testing.expect_value(t, preflight_input_json(raw, a), soc.JSON_Result.Duplicate)
	}
	root, valid := decode_input_json(`{"é":1,"e":2,"ê":3}`, a)
	testing.expect(t, valid)
	if !valid {return}
	testing.expect_value(t, root.keys[0], "é")
	testing.expect_value(t, root.keys[1], "e")
	testing.expect_value(t, root.keys[2], "ê")
	_, embedded := parse({"update_stream_rules", "--account", "writer", "--grant", "update_stream_rules",
		"--arguments", `{"addJSON":"[{\"value\":\"a\",\"valu\\u0065\":\"b\"}]"}`, "--select", "summary", "--plan"}, a)
	testing.expect(t, !embedded)

	// The records are all distinct. Long common prefixes must hit the
	// comparison budget rather than being reported as duplicate keys.
	buffer, err := make([]u8, 400_000, a)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return}
	n := 0
	buffer[n] = '{'
	n += 1
	for i in 0..<480 {
		if i != 0 {buffer[n] = ','; n += 1}
		buffer[n] = '"'
		n += 1
		for _ in 0..<700 {buffer[n] = 'a'; n += 1}
		buffer[n+0], buffer[n+1], buffer[n+2] = u8('0'+i/100), u8('0'+i/10%10), u8('0'+i%10)
		n += 3
		n += copy(buffer[n:], "\":0")
	}
	buffer[n] = '}'
	testing.expect_value(t, preflight_input_json(string(buffer[:n+1]), a, true), soc.JSON_Result.Limit)
}

@(test)
x_input_parses_local_bytes_and_pins_the_digest_discriminator :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	raw := `{"operation":"no-digest-output","upstream":[{"output":{"payload":{"maxFetchedPostId":"42"}}}]}`
	argv := []string{"digest", "--account", "reader", "--grant", "digest", "--related-grant",
		"digest.no-digest-output@reader", "--select", "payload"}
	cmd, ok := parse_input(argv, transmute([]u8)raw, a)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, cmd.verb, Verb.Read)
	testing.expect_value(t, cmd.primary, spec.Right{75, "digest"})
	input := cmd.operands.local
	testing.expect(t, local_input_matches(.digest, input, raw, a))
	testing.expect(t, !local_input_matches(.digest, input, `{"operation":"persist-state"}`, a))
	_, swapped := parse_input(argv, transmute([]u8)string(`{"operation":"persist-state"}`), a)
	argv[6] = "digest.no-digest-output@another"
	_, wrong_alias := parse_input(argv, transmute([]u8)raw, a)
	argv[6] = "digest.no-digest-output@reader"
	_, activated := parse(argv, a)
	inline, inline_ok := decode_local_arguments(.digest, `{"input":  {"operation":"no-digest-output"} }`, nil, a)
	testing.expect(t, inline_ok && local_input_matches(.digest, inline, `{"operation":"no-digest-output"}`, a))
	_, competing := decode_local_arguments(.digest, `{"input":{"operation":"no-digest-output"}}`, transmute([]u8)raw, a)
	testing.expect(t, !swapped && !wrong_alias && !activated && !competing)

	account: sa.Env
	env := Environment{account = &account, origin = .X, credential = .Bearer}
	cmd.origin, cmd.credential = env.origin, env.credential
	out: [512]u8
	code, denied := execute(&env, cmd, out[:], a)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, denied.category, soc.Category.Invalid)
	testing.expect_value(t, denied.written, 0)
}

@(test)
x_input_accepts_bounded_local_stdin_without_widening_raw_json :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	raw, err := make([]u8, spec.MAX_LOCAL_INPUT+1, a)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return}
	for &c in raw {c = ' '}
	n := copy(raw, `{"options":{"mode":"lookup","ids":[]},"context":null}`)
	testing.expect(t, n > 0)
	argv := []string{"collect", "--account", "reader", "--grant", "collect", "--select", "payload"}
	cmd, valid := parse_input(argv, raw[:spec.MAX_LOCAL_INPUT], a)
	testing.expect(t, valid && cmd.verb == .Read)
	_, over := parse_input(argv, raw, a)
	_, wrong_mode := parse_input(argv, transmute([]u8)string(`{"options":{"mode":"lookup","ids":[ "42" ]}}`), a)
	_, cache_write := parse_input(argv, transmute([]u8)string(`{"options":{"mode":"lookup","ids":[]},"userCache":true}`), a)
	testing.expect(t, !over && !wrong_mode && !cache_write)
	testing.expect_value(t, preflight_input_json(string(raw[:spec.MAX_DOCUMENT+1]), a), soc.JSON_Result.Limit)
}

@(test)
x_input_orders_attachments_and_keeps_legacy_wire_closed :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	refs := [?]spec.File_Ref{{path = "/fixture/first.png", length = 5_000_000, sha256 = {0 = 1}},
		{path = "/fixture/second.jpg", length = 97, sha256 = {0 = 2}}}
	raw := `[{"kind":"image","filePath":"/fixture/first.png","altText":"Example"},{"kind":"image","filePath":"/fixture/second.jpg"}]`
	attachments, ok := decode_attachments(raw, refs[:], a)
	if !testing.expect(t, ok) {return}
	args: [spec.MAX_ARGS]spec.Value
	args[spec.parameter_index(.create_post, "text")] = string("fixture")
	o := spec.Operands{id = .create_post, args = spec.arguments(.create_post, args), attachments = attachments,
		select_fields = {fields = {0 = "id"}, count = 1}, timeout_ms = 30000}
	mode, allowed := spec.effective(&o)
	testing.expect(t, allowed && mode == .Upload)
	needs, valid := spec.rights_for(&o)
	testing.expect(t, valid && needs.count == 6 && needs.related[5] == spec.operation_right(.create_media_metadata))
	_, wire := build_wire(o, spec.ORIGIN, "", a)
	testing.expect(t, !wire)
	account: sa.Env
	env := Environment{account = &account, origin = .X, credential = .Bearer}
	cmd := Command{verb = .Plan, id = o.id, account = "writer", operands = o, origin = .X, credential = .Bearer}
	out: [512]u8
	code, result := execute(&env, cmd, out[:], a)
	testing.expect(t, code == 2 && result.category == .Invalid && result.written == 0)
	refs[0], refs[1] = refs[1], refs[0]
	_, reversed := decode_attachments(raw, refs[:], a)
	testing.expect(t, !reversed)
	attachments[0].ref.length += 1
	testing.expect_value(t, spec.validate(o.id, o), spec.Diagnostic.Argument)
}

@(test)
x_input_preflights_the_full_lookup_id_capacity :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	raw, err := make([]u8, 36_000, a)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return}
	n := copy(raw, `{"options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":[`)
	for i in 0..<5000 {
		if i != 0 {raw[n] = ','; n += 1}
		raw[n+0], raw[n+5] = '"', '"'
		raw[n+1], raw[n+2] = u8('0'+i/1000), u8('0'+i/100%10)
		raw[n+3], raw[n+4] = u8('0'+i/10%10), u8('0'+i%10)
		n += 6
	}
	n += copy(raw[n:], "]}}")
	argv := []string{"collect", "--account", "reader", "--grant", "collect", "--select", "payload",
		"--related-grant", "account_me@reader", "--related-grant", "posts@reader"}
	cmd, valid := parse_input(argv, raw[:n], a)
	testing.expect(t, valid && cmd.verb == .Read && len(cmd.related) == 2)
}

@(private = "file")
Input_Fault_Allocator :: struct {backing: mem.Allocator, calls, fail_at: int}

@(private = "file")
input_fault_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                          old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	fault := (^Input_Fault_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		fault.calls += 1
		if fault.calls == fault.fail_at {return nil, .Out_Of_Memory}
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
x_input_does_not_publish_partial_carriers_on_allocation_failure :: proc(t: ^testing.T) {
	raw := `{"operation":"persist-state","stateFile":"state.json"}`
	argv := []string{"digest", "--account", "reader", "--grant", "digest", "--select", "payload", "--plan",
		"--related-grant", "digest.persist-state@reader", "--read-grant", "/fixture/state.json",
		"--create-grant", "/fixture/state.json"}

	allocations := 0
	{
		scratch: mem.Dynamic_Arena
		mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&scratch)
		counter := Input_Fault_Allocator{backing = mem.dynamic_arena_allocator(&scratch)}
		command, valid := parse_input(argv, transmute([]u8)raw, {input_fault_alloc, &counter})
		if !testing.expect(t, valid && command.verb == .Plan) {return}
		allocations = counter.calls
	}
	for at in 1..=allocations {
		scratch: mem.Dynamic_Arena
		mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&scratch)
		fault := Input_Fault_Allocator{backing = mem.dynamic_arena_allocator(&scratch), fail_at = at}
		command, valid := parse_input(argv, transmute([]u8)raw, {input_fault_alloc, &fault})
		testing.expect(t, !valid && command.id == .Invalid && command.related == nil &&
			command.read_grants == nil && command.create_grants == nil)
	}
}
