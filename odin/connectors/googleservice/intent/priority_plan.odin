package google_service_intent

import "../policy"
import "../spec"

Priority_Plan :: struct #packed {
	version: u8,
	op: spec.ID,
	id: ID,
	login: [16]u8,
	generation: u64be,
	issued, expires: u64be,
	fingerprint, confirmation: Digest,
	account_length, project_length, service_length: u16be,
	account: [64]u8,
	project, service: [spec.MAX_ID_BYTES]u8,
}

// The two priority mutations use only an explicit project and service. The
// durable record carries typed operands, never an arbitrary URL or payload.
priority_plan_record :: proc(plan: ^Plan, args: ^spec.Operands) -> (Priority_Plan, bool) {
	if plan == nil || !priority_op(plan.op) || plan.preview != {} || plan.workflow != {} ||
	   !spec.valid(plan.op, args) || !spec.project_operand_valid(plan.op, args.project) ||
	   !spec.account_name(plan.binding.account) || plan.issued < 0 || plan.expires <= plan.issued {
		return {}, false
	}
	saved := Priority_Plan{
		version = spec.VERSION, op = plan.op, id = plan.id, login = plan.binding.login,
		generation = u64be(plan.binding.generation), issued = u64be(plan.issued),
		expires = u64be(plan.expires), fingerprint = plan.fingerprint, confirmation = plan.confirmation,
		account_length = u16be(len(plan.binding.account)), project_length = u16be(len(args.project)),
		service_length = u16be(len(args.service)),
	}
	copy(saved.account[:], plan.binding.account)
	copy(saved.project[:], args.project)
	copy(saved.service[:], args.service)
	return saved, true
}

priority_op :: proc(op: spec.ID) -> bool {
	return op == .Services_Enable || op == .Keys_Create
}

// Views borrow the saved record until the caller finishes using the plan.
priority_view :: proc(saved: ^Priority_Plan) -> (Plan, spec.Operands, bool) {
	if saved == nil || saved.version != spec.VERSION || !priority_op(saved.op) ||
	   int(saved.account_length) > len(saved.account) || int(saved.project_length) > len(saved.project) ||
	   int(saved.service_length) > len(saved.service) || u64(saved.issued) > u64(max(i64)) ||
	   u64(saved.expires) > u64(max(i64)) {return {}, {}, false}
	account := string(saved.account[:int(saved.account_length)])
	operands := spec.Operands{
		fields = {.Project, .Service},
		project = string(saved.project[:int(saved.project_length)]),
		service = string(saved.service[:int(saved.service_length)]),
	}
	if !spec.account_name(account) || !spec.valid(saved.op, &operands) ||
	   !spec.project_operand_valid(saved.op, operands.project) {return {}, {}, false}
	plan := Plan{
		id = saved.id, op = saved.op,
		binding = policy.Binding{account, saved.login, .Writer, u64(saved.generation)},
		issued = i64(saved.issued), expires = i64(saved.expires),
		fingerprint = saved.fingerprint, confirmation = saved.confirmation,
	}
	return plan, operands, true
}

format_hex :: proc(data, output: []u8) -> (string, bool) {
	if len(data) > len(output)/2 {return "", false}
	hex := "0123456789abcdef"
	for byte, i in data {
		output[2*i], output[2*i + 1] = hex[byte >> 4], hex[byte & 15]
	}
	return string(output[:2*len(data)]), true
}

parse_hex :: proc(text: string, data: []u8) -> bool {
	if len(text)/2 != len(data) || len(text)%2 != 0 {return false}
	for i in 0..<len(data) {
		high, low := hex_digit(text[2*i]), hex_digit(text[2*i + 1])
		if high < 0 || low < 0 {return false}
		data[i] = u8(high)*16 + u8(low)
	}
	return true
}

@(private)
hex_digit :: proc(c: u8) -> int {
	if c >= '0' && c <= '9' {return int(c - '0')}
	if c >= 'a' && c <= 'f' {return int(c - 'a') + 10}
	return -1
}
