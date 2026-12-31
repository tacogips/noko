package x_spec

@(private)
operand_effect :: proc(o: ^Operands, fixed: Effect) -> Effect {
	#partial switch o.id {
	case .collect:
		mode, known := o.local.mode.(Collect_Input_Mode)
		if !known {return .Unavailable}
		return .Local_Write if mode.user_cache || mode.usage_cache else .Local_Read
	case .digest:
		action, known := o.local.mode.(Digest_Action)
		if !known {return .Unavailable}
		return .Local_Write if action == .Persist_State else .Local_Read
	case .update_stream_rules:
		dry, _ := value(o, "dryRun").(bool)
		return .Read if dry else .Write
	case .create_post, .reply_to_post, .quote_post, .create_direct_message,
	     .create_direct_message_in_conversation, .create_direct_message_conversation:
		return .Upload if o.attachments != nil else .Write
	}
	return fixed
}

effective :: proc(o: ^Operands) -> (Effect, bool) {
	if o == nil {return .Unavailable, false}
	checked := validate(o.id, o^)
	if checked != .Valid && checked != .Extended {return .Unavailable, false}
	return operand_effect(o, get(o.id).effect), true
}

@(private)
approval_effect :: proc(mode: Effect) -> bool {
	return mode == .Write || mode == .Upload || mode == .Local_Write
}

needs_approval :: proc(o: ^Operands) -> bool {
	mode, valid := effective(o)
	return valid && approval_effect(mode)
}

// An operand-free live status uses operation_right. Validation has its own
// grant and does not turn the command ID into a different operation.
primary_right :: proc(o: ^Operands) -> Right {
	mode, valid := effective(o)
	if !valid {return {}}
	if o.id == .update_stream_rules && mode == .Read {return secondary_right(.Rules_Validate)}
	return operation_right(o.id)
}

// Guard for the current CLI, workflow and runtime entrances. Extended
// schemas remain available to implementers while their execution paths are
// gated independently. Legacy seals do not include the new fields.
v1_operands :: proc(o: ^Operands) -> bool {
	mode, valid := effective(o)
	return valid && routable(o.id) && mode == get(o.id).effect && o.projection.fields == nil
}
