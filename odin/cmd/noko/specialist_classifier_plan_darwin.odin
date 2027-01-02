package main

import "../../agentaccess"
import flowrun "../../flowrun"
import cli "../../specialistcli"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

@(private)
Classifier_Shape :: struct {
	agent: u32,
	access: agentaccess.Access,
}

@(private = "file")
classifier_shape :: proc(plan: ^flowrun.Plan) -> (Classifier_Shape, bool) {
	if plan == nil || !plan.admitted || plan.n_nodes != 2 || plan.n_steps != 2 || plan.agents != 1 || plan.entry >= 2 {return {}, false}
	entry := &plan.steps[plan.entry]
	if entry.role != .Ordinary || entry.succ != .Local || entry.a >= 2 || entry.a == plan.entry ||
	   entry.node >= 2 || entry.has_q || entry.dynamic_source || entry.dynamic_worker {return {}, false}
	agent := &plan.steps[entry.a]
	if agent.role != .Ordinary || agent.succ != .Finish || agent.node >= 2 || agent.node == entry.node ||
	   agent.has_q || agent.dynamic_source || agent.dynamic_worker {return {}, false}
	if plan.nodes[entry.node].kind != .Literal || plan.nodes[agent.node].kind != .Agent {return {}, false}
	return {entry.a, plan.nodes[agent.node].access}, true
}

@(private = "file")
classifier_source_access :: proc(access: agentaccess.Access) -> bool {
	switch access.source {
	case .Default: return access.level == .Danger_Full_Access
	case .Stated: return access.level == .Read_Only || access.level == .Workspace_Write || access.level == .Danger_Full_Access
	case .None, .Legacy: return false
	}
	return false
}

@(private = "file")
classifier_identifier_byte :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
	       (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.'
}

@(private = "file")
classifier_mentions :: proc(text, id: string) -> bool {
	start := 0
	for start < len(text) {
		for start < len(text) && !classifier_identifier_byte(text[start]) {start += 1}
		end := start
		for end < len(text) && classifier_identifier_byte(text[end]) {end += 1}
		if end > start && text[start:end] == id {return true}
		// A period after an identifier can also end a sentence.
		if end > start + 1 && text[end - 1] == '.' && text[start:end - 1] == id {return true}
		start = end
	}
	return false
}

@(private)
classifier_fill_plan :: proc(plan: ^^flowrun.Plan, source: []u8, message: ^Job_Message, plans: mem.Allocator) -> flowrun.Code {
	original := plan^
	shape, suitable := classifier_shape(original)
	if !suitable || !classifier_source_access(shape.access) {
		message.refused = true
		return .None
	}
	literal := flowrun.plan_literal(original, original.entry)
	ending :: "\n" + cli.MESSAGE_PLACEHOLDER
	if !strings.has_suffix(literal, ending) {
		message.refused = true
		return .None
	}
	prefix := literal[:len(literal) - len(ending)]
	if strings.trim_space(prefix) == "" || strings.contains(prefix, "{{") || strings.contains(prefix, "}}") ||
	   len(message.text) > flowrun.MAX_TEXT_BYTES || !utf8.valid_string(message.text) || strings.index_byte(message.text, 0) >= 0 {
		message.refused = true
		return .None
	}
	for id in message.classifier_ids {
		if !classifier_mentions(prefix, id) {
			message.refused = true
			return .None
		}
	}
	quoted := cli.quoted_len(message.text)
	if len(prefix) + 1 + quoted > flowrun.MAX_TEXT_BYTES {
		message.refused = true
		return .None
	}
	latch: Typed_Latch
	context.temp_allocator = typed_latch(&latch, context.temp_allocator, strict = true)
	prompt := strings.builder_make(context.temp_allocator)
	strings.write_string(&prompt, prefix)
	strings.write_byte(&prompt, '\n')
	cli.write_string(&prompt, message.text)
	if latch.failed {return .Out_Of_Memory}
	expected := strings.to_string(prompt)
	out := strings.builder_make(context.temp_allocator)
	filled, encoded := cli.classifier_fill(string(source), literal, expected, &out)
	if latch.failed {return .Out_Of_Memory}
	if !encoded || !filled {
		message.refused = true
		return .None
	}
	recompiled, code := flowrun.plan_compile(transmute([]u8)strings.to_string(out), plans)
	defer flowrun.plan_release(&recompiled)
	if code != .None {return code}
	now, valid := classifier_shape(recompiled)
	if !valid || now != shape || recompiled.entry != original.entry || flowrun.plan_literal(recompiled, recompiled.entry) != expected {
		message.refused = true
		return .None
	}
	for step in 0..<u32(original.n_steps) {
		if flowrun.plan_step_id(original, step) != flowrun.plan_step_id(recompiled, step) ||
		   flowrun.plan_node_id(original, step) != flowrun.plan_node_id(recompiled, step) ||
		   original.steps[step].node != recompiled.steps[step].node {
			message.refused = true
			return .None
		}
	}
	message.classifier^ = shape
	flowrun.plan_release(plan)
	plan^, recompiled = recompiled, nil
	return .None
}

// Checks the actual agent step and effective grant at both launch boundaries.
@(private)
classifier_locked :: proc(prepared: ^Spec_Prepared, expresses := flowrun.route_expresses) -> bool {
	shape, valid := classifier_shape(prepared.plan)
	return valid && prepared.has_grant && flowrun.grant_valid(&prepared.grant) &&
	       flowrun.plan_step_access(prepared.plan, shape.agent) == .Locked &&
	       expresses(prepared.grant.route, .Locked) &&
	       !flowrun.grant_access_check(prepared.plan, &prepared.grant).refused &&
	       (!prepared.grant.standalone.active || flowrun.standalone_admit(&prepared.grant, {flowrun.plan_node_id(prepared.plan, shape.agent)}))
}
