package x

import "core:mem"
import soc "../soceffects"
import "spec"

@(private)
operation_wire :: proc(cmd: ^Command, host, actor: string, a: mem.Allocator) -> (soc.Wire, bool) {
	if cmd.primary == spec.secondary_right(.Rules_Validate) {
		return rule_validation_wire(cmd.operands, cmd.primary, host, a)
	}
	if cmd.id == .send_encrypted_chat_message {return protected_chat_wire(cmd.operands, host, a)}
	if spec.get(cmd.id).effect == .Write {
		return publish_wire(cmd.operands, host, actor, nil, a)
	}
	return build_wire(cmd.operands, host, actor, a)
}

@(private)
command_operands :: proc(o: spec.Operands) -> (spec.Operands, bool) {
	if spec.get(o.id).effect == .Upload {
		if !media_operands_valid(o) {return {}, false}
		return write_policy_operands(o)
	}
	if spec.get(o.id).effect == .Write {return write_policy_operands(o)}
	return o, true
}
