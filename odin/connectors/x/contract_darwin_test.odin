#+test
package x

import "base:runtime"
import "core:mem"
import "core:testing"
import "core:time"
import journal "../intentstore"
import sa "../socialauth"
import soc "../soceffects"
import "spec"

@(test)
x_input_parse_legacy_and_gate_rule_validation :: proc(t: ^testing.T) {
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
	testing.expect(t, !live_grant && !validate_grant)
	validation, validate_read := parse(legacy[:9], a)
	if !testing.expect(t, validate_read) {return}
	testing.expect_value(t, validation.id, spec.ID.update_stream_rules)
	testing.expect_value(t, validation.verb, Verb.Read)
	testing.expect_value(t, validation.primary, spec.Right{76, "rules.validate"})
	testing.expect_value(t, validation.approval, soc.Approval{})
	wire, built := operation_wire(&validation, spec.ORIGIN, "", a)
	testing.expect(t, built && wire.method == .POST)
	testing.expect_value(t, wire.target, "/2/tweets/search/stream/rules?dry_run=true")
	testing.expect_value(t, string(wire.body), `{"add":[{"value":"fixture"}]}`)

	account: sa.Env
	env := Environment{account = &account, origin = validation.origin, credential = validation.credential}
	out: [512]u8
	code, denied := execute(&env, validation, out[:], a)
	testing.expect(t, code == 2 && denied.category == .Denied && denied.written == 0)
	forged := validation
	forged.primary = spec.Right{41, "update_stream_rules"}
	invalid_code, invalid := execute(&env, forged, out[:], a)
	testing.expect(t, invalid_code == 2 && invalid.category == .Invalid && invalid.written == 0)

	legacy[6] = `{"addJSON":"[{\"value\":\"fixture\"}]","dryRun":false}`
	_, wrong_live_plan := parse(legacy, a)
	testing.expect(t, !wrong_live_plan)
	legacy[0] = "rules.validate"
	legacy[6] = `{"addJSON":"[{\"value\":\"fixture\"}]","dryRun":true}`
	_, right_as_op := parse(legacy[:9], a)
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

	testing.expect(t, cmd.origin == .Invalid && cmd.credential == .Invalid)
	env := Environment{}
	out: [512]u8
	code, denied := execute(&env, cmd, out[:], a)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, denied.category, soc.Category.Denied)
	testing.expect_value(t, denied.written, 0)
}

@(test)
x_input_digest_execute_requires_exact_local_grant_and_valid_payload :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	digest_test_dir(t, mem.dynamic_arena_allocator(&scratch), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		env := Environment{effects = {dir = root.root, deadline = time.tick_add(time.tick_now(), 30*time.Second),
			live = proc(_: rawptr) -> bool {return true}, wall_seconds = proc(_: rawptr) -> i64 {return 1000}}}
		argv := []string{"digest", "--account", "reader", "--grant", "digest", "--related-grant",
			"digest.no-digest-output@reader", "--select", "payload"}
		raw :: `{"operation":"no-digest-output","upstream":[{"output":{"payload":{"persisted":true,"maxFetchedPostId":"42"}}}]}`
		cmd, parsed := parse_input(argv, transmute([]u8)string(raw), a)
		if !testing.expect(t, parsed) {return}
		out: [4096]u8
		code, result := execute(&env, cmd, out[:], a)
		testing.expect(t, code == 2 && result.category == .Denied && result.written == 0)

		policy :: `{"version":"1","rights":["digest","digest.no-digest-output"],"inputBytes":4096,"outputBytes":4096,"seconds":30}`
		saved := journal.create_once(root.root, "x-local-reader.json", transmute([]u8)string(policy))
		if !testing.expect_value(t, saved, journal.Publication.Durable) {return}
		code, result = execute(&env, cmd, out[:], a)
		if !testing.expect(t, code == 0 && result.category == .Complete && result.written > 0) {return}
		doc, decoded := decode_input_json(string(out[:result.written]), a)
		if !testing.expect(t, decoded) {return}
		testing.expect_value(t, collect_str(doc, "status"), "no_digest")
		testing.expect_value(t, collect_str(doc, "maxFetchedPostId"), "42")
		persisted, has_persisted := member_kind(doc, "persisted", .Bool)
		send, has_send := member_kind(doc, "shouldSendTelegram", .Bool)
		testing.expect(t, has_persisted && persisted.flag && has_send && !send.flag)

		invalid_raw :: `{"operation":"no-digest-output","nowIso":"bad-date"}`
		invalid, accepted := parse_input(argv, transmute([]u8)string(invalid_raw), a)
		if !testing.expect(t, accepted) {return}
		code, result = execute(&env, invalid, out[:], a)
		testing.expect(t, code == 2 && result.category == .Invalid && result.written == 0)

		cmd.origin, cmd.credential = .X, .Bearer
		code, result = execute(&env, cmd, out[:], a)
		testing.expect(t, code == 2 && result.category == .Denied && result.written == 0)
	})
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
Input_Fault_Allocator :: struct {
	backing: mem.Allocator,
	calls, fail_at: int,
	failed_at: runtime.Source_Code_Location,
}

@(private = "file")
input_fault_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                          old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	fault := (^Input_Fault_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		fault.calls += 1
		if fault.calls == fault.fail_at {
			fault.failed_at = loc
			return nil, .Out_Of_Memory
		}
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
x_input_does_not_publish_partial_carriers_on_allocation_failure :: proc(t: ^testing.T) {
	raw := `{"operation":"persist-state","stateFile":"state.json"}`
	argv := []string{"digest", "--account", "reader", "--grant", "digest", "--select", "payload", "--plan",
		"--related-grant", "digest.persist-state@reader", "--read-grant", "/fixture/state.json",
		"--create-grant", "/fixture/state.json"}

	allocations, scan_allocations, preflight_allocations := 0, 0, 0
	{
		scratch: mem.Dynamic_Arena
		mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&scratch)
		counter := Input_Fault_Allocator{backing = mem.dynamic_arena_allocator(&scratch)}
		bounds := soc.json_bounds(spec.MAX_LOCAL_INPUT)
		bounds.members, bounds.nodes = spec.MAX_LOCAL_INPUT, spec.MAX_LOCAL_INPUT
		if !testing.expect_value(t, soc.preflight_json(raw, bounds, {input_fault_alloc, &counter}), soc.JSON_Result.Valid) {return}
		scan_allocations = counter.calls
		counter.calls = 0
		if !testing.expect_value(t, preflight_input_json(raw, {input_fault_alloc, &counter}, true), soc.JSON_Result.Valid) {return}
		preflight_allocations = counter.calls
		counter.calls = 0
		command, valid := parse_input(argv, transmute([]u8)raw, {input_fault_alloc, &counter})
		if !testing.expect(t, valid && command.verb == .Plan && len(command.related) == 1 &&
			len(command.read_grants) == 1 && len(command.create_grants) == 1) {return}
		allocations = counter.calls
	}
	if !testing.expect(t, scan_allocations > 0 && preflight_allocations > scan_allocations &&
		allocations > preflight_allocations+3) {return}
	for at in 1..=allocations {
		stage := "digest envelope"
		switch {
		case at <= scan_allocations: stage = "structural JSON preflight"
		case at <= preflight_allocations: stage = "canonical key preflight"
		case at == allocations-2: stage = "related grants"
		case at == allocations-1: stage = "read grants"
		case at == allocations: stage = "create grants"
		}
		scratch: mem.Dynamic_Arena
		mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&scratch)
		// The test heap also checks that rollback frees earlier grant copies.
		for backing, i in ([?]mem.Allocator{mem.dynamic_arena_allocator(&scratch), context.allocator}) {
			fault := Input_Fault_Allocator{backing = backing, fail_at = at}
			command, valid := parse_input(argv, transmute([]u8)raw, {input_fault_alloc, &fault})
			testing.expectf(t, fault.calls >= at && !valid && command.id == .Invalid && command.related == nil &&
				command.read_grants == nil && command.create_grants == nil &&
				command.operands.local.source == nil && command.operands.local.mode == nil,
				"stdin allocation %d/%d (%s, backing %d, %v) published a command or was not reached",
				at, allocations, stage, i, fault.failed_at)
		}
	}
}

@(test)
x_input_refuses_inline_collect_after_any_allocation_failure :: proc(t: ^testing.T) {
	raw :: `{"opti\u006fns":{"mode":"look\u0075p","ids":[]},"context":{"e\u0301":null}}`
	argv := []string{"collect", "--account", "reader", "--grant", "collect", "--select", "payload",
		"--arguments", `{"inpu\u0074": ` + raw + `}`}
	allocations := 0
	for at := 0; at <= allocations; at += 1 {
		fault := Input_Fault_Allocator{backing = context.allocator, fail_at = at}
		command, valid := parse_input(argv, nil, {input_fault_alloc, &fault})
		if at == 0 {
			inline, ok := command.operands.local.source.(spec.Inline_Local_Input)
			mode, typed := command.operands.local.mode.(spec.Collect_Input_Mode)
			if !testing.expect(t, valid && command.id == .collect && command.verb == .Read &&
				ok && string(inline) == raw && typed && mode.mode == .Lookup && mode.empty_lookup && fault.calls > 0) {return}
			allocations = fault.calls
			continue
		}
		testing.expectf(t, fault.calls >= at && !valid && command.id == .Invalid &&
			command.operands.local.source == nil && command.operands.local.mode == nil,
			"inline collect allocation %d/%d (%v) published a command or was not reached", at, allocations, fault.failed_at)
	}
}

@(test)
x_input_refuses_file_carriers_after_any_allocation_failure :: proc(t: ^testing.T) {
	ref := spec.File_Ref{path = "/fixture/first.png", length = 42, sha256 = {0 = 1}}
	reference :: `{"pa\u0074h":"/fixture/first.png","length":42,"sha256":"0100000000000000000000000000000000000000000000000000000000000000"}`
	attachment :: `[{"kind":"image","filePath":"/fixture/first.png","altText":"Exampl\u0065"}]`
	for stage in ([?]string{"file reference", "attachments"}) {
		allocations := 0
		for at := 0; at <= allocations; at += 1 {
			scratch: mem.Dynamic_Arena
			mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
			defer mem.dynamic_arena_destroy(&scratch)
			fault := Input_Fault_Allocator{backing = mem.dynamic_arena_allocator(&scratch), fail_at = at}
			a := mem.Allocator{input_fault_alloc, &fault}
			if stage == "file reference" {
				decoded, valid := decode_file_reference(reference, a)
				if at == 0 {
					if !testing.expect(t, valid && decoded == ref) {return}
				} else {
					testing.expectf(t, fault.calls >= at && !valid && decoded == {},
						"%s allocation %d/%d (%v) published a carrier or was not reached", stage, at, allocations, fault.failed_at)
				}
			} else {
				decoded, valid := decode_attachments(attachment, {ref}, a)
				if at == 0 {
					if !testing.expect(t, valid && len(decoded) == 1) {return}
					testing.expect_value(t, decoded[0].ref, ref)
					testing.expect_value(t, decoded[0].alt, Maybe(string)("Example"))
				} else {
					testing.expectf(t, fault.calls >= at && !valid && decoded == nil,
						"%s allocation %d/%d (%v) published a carrier or was not reached", stage, at, allocations, fault.failed_at)
				}
			}
			if at == 0 {
				if !testing.expect(t, fault.calls > 0) {return}
				allocations = fault.calls
			}
		}
	}
}
