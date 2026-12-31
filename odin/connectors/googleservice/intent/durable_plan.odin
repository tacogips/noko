package google_service_intent

import "../policy"
import "../spec"

Plan_Text :: struct #packed {
	length: u16be,
	bytes: [spec.MAX_SEGMENT_BYTES]u8,
}

Durable_Plan :: struct #packed {
	version: u8,
	op: spec.ID,
	id: ID,
	login: [16]u8,
	generation, issued, expires: u64be,
	fingerprint, confirmation: Digest,
	account: Plan_Text,
	operands: [spec.Field]Plan_Text,
	value: i64be,
	preview: [5]Plan_Text,
}

@(private)
plan_text :: proc(out: ^Plan_Text, text: string) -> bool {
	if len(text) > len(out.bytes) {return false}
	out.length = u16be(copy(out.bytes[:], text))
	return true
}

@(private)
plan_string :: proc(text: ^Plan_Text) -> (string, bool) {
	if int(text.length) > len(text.bytes) {return "", false}
	return string(text.bytes[:int(text.length)]), true
}

durable_plan_record :: proc(plan: ^Plan, args: ^spec.Operands) -> (Durable_Plan, bool) {
	if plan == nil || !spec.get(plan.op).mutation || plan.workflow != {} ||
	   !spec.valid(plan.op, args) || !spec.project_operand_valid(plan.op, args.project) ||
	   !spec.account_name(plan.binding.account) || plan.issued < 0 || plan.expires <= plan.issued {
		return {}, false
	}
	saved := Durable_Plan{
		version = 2, op = plan.op, id = plan.id, login = plan.binding.login,
		generation = u64be(plan.binding.generation), issued = u64be(plan.issued),
		expires = u64be(plan.expires), fingerprint = plan.fingerprint,
		confirmation = plan.confirmation, value = i64be(args.value),
	}
	if !plan_text(&saved.account, plan.binding.account) ||
	   !plan_text(&saved.operands[.Project], args.project) ||
	   !plan_text(&saved.operands[.Service], args.service) ||
	   !plan_text(&saved.operands[.Key], args.key) ||
	   !plan_text(&saved.operands[.Metric], args.metric) ||
	   !plan_text(&saved.operands[.Limit], args.limit) ||
	   !plan_text(&saved.operands[.Override], args.override) ||
	   !plan_text(&saved.operands[.Billing_Account], args.billing_account) {return {}, false}
	for text, i in ([5]string{plan.preview.snapshot, plan.preview.source, plan.preview.instance, plan.preview.owner, plan.preview.step}) {
		if !plan_text(&saved.preview[i], text) {return {}, false}
	}
	return saved, true
}

// The views borrow only the caller-owned durable record. Verify the
// reconstructed request and confirmation before acting on any persisted field.
durable_plan_view :: proc(saved: ^Durable_Plan) -> (Plan, spec.Operands, bool) {
	if saved == nil || saved.version != 2 || u64(saved.issued) > u64(max(i64)) ||
	   u64(saved.expires) > u64(max(i64)) {return {}, {}, false}
	row := spec.get(saved.op)
	if !row.mutation {return {}, {}, false}
	account, valid := plan_string(&saved.account)
	if !valid || !spec.account_name(account) {return {}, {}, false}
	args: spec.Operands
	for field in spec.Field {
		text, ok := plan_string(&saved.operands[field])
		if !ok {return {}, {}, false}
		if field not_in row.fields {
			if text != "" {return {}, {}, false}
			continue
		}
		if field == .Value {
			if text != "" {return {}, {}, false}
			args.value = i64(saved.value)
			args.fields += {.Value}
		} else if !spec.set_field(&args, field, text) {return {}, {}, false}
	}
	if !spec.valid(saved.op, &args) || !spec.project_operand_valid(saved.op, args.project) {return {}, {}, false}
	p: [5]string
	for i in 0..<len(p) {
		ok: bool
		p[i], ok = plan_string(&saved.preview[i])
		if !ok {return {}, {}, false}
	}
	return {
		id = saved.id, op = saved.op, binding = policy.Binding{account, saved.login, row.role, u64(saved.generation)},
		issued = i64(saved.issued), expires = i64(saved.expires), fingerprint = saved.fingerprint,
		confirmation = saved.confirmation, preview = Preview_Context{p[0], p[1], p[2], p[3], p[4]},
	}, args, true
}
