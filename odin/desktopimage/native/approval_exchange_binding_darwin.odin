#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"

@(private)
Exchange_Original :: struct {
	channel, child: dd.ID,
	grant: Engine_Grant,
	sequence: u32,
	effect: di.Effect,
	opcode: Approval_Opcode,
}

@(private)
Call_Difference :: struct { number, other: bool }

// Validate the independently supplied operand before inspecting the received
// payload. The codec's measure pass checks active records and inactive arms.
@(private)
approval_exchange_operand :: proc(site: ^Exchange_Original, call: ^Approval_Call, pending: bool) -> dd.Error {
	if site == nil || call == nil do return .Invalid
	if _, err := approval_encode(nil, site.grant); err != .None do return err

	measure_error: dd.Error
	if pending && site.opcode == .Terminal {
		// The pending value is the inner Call of Terminal2.
		_, measure_error = approval_encode(nil, call^)
	} else {
		_, measure_error = approval_profile2_encode(nil, call^)
	}
	if measure_error != .None do return measure_error
	if call.channel != site.channel || call.child != site.child || call.nonce != site.grant.nonce ||
	   call.sequence != site.sequence || call.effect != site.effect || call.opcode != site.opcode {
		return .Authority
	}

	op := site.grant.operation
	effect := site.effect
	switch site.opcode {
	case .Validate_Produced:
		if effect != .None || (op != .Verify && op != .Handoff) do return .Authority
	case .Validate_Verified, .Validate_Approval:
		if effect != .None || op != .Handoff do return .Authority
	case .Consume:
		if !((op == .Produce && effect == .Produce_Grant) ||
		     (op == .Verify && effect == .Verify_Grant) ||
		     (op == .Handoff && effect == .Handoff_Grant)) {
			return .Authority
		}
		if call.grant != site.grant do return .Pin
	case .Current:
		if !((op == .Produce && .Produce_Grant <= effect && effect <= .Candidate_Close) ||
		     (op == .Verify && .Verify_Grant <= effect && effect <= .Candidate_Reopen) ||
		     (op == .Handoff && .Handoff_Grant <= effect && effect <= .Durable_Reopen)) {
			return .Authority
		}
	case .Dispatch, .Accepted:
		// The measured body already binds App_Zip to App_Accept and DMG to Dmg_Accept.
		if op != .Produce do return .Authority
	case .Terminal:
		// The Terminal evidence and its independent Result comparison belong to Terminal2.
	case .Open:
		return .Authority
	}
	return .None
}

// Only canonical Calls have comparison flags. Keep simultaneous differences.
@(private)
compare_call2 :: proc(payload: string, site: ^Exchange_Original, body: ^Approval_Call) -> (Call_Difference, dd.Error) {
	if err := approval_exchange_operand(site, body, false); err != .None do return {}, err
	got, err := approval_profile2_decode(Approval_Call, payload)
	if err != .None do return {}, err
	number := got.sequence != body.sequence
	got.sequence = body.sequence
	return {number = number, other = got != body^}, .None
}

// The complete matching Reply borrows immutable payload bytes. Status, errors
// and time remain observations to compare against the independent owner.
@(private)
compare_reply2 :: proc(payload: string, site: ^Exchange_Original, sent: ^Approval_Call) -> (Approval_Reply, dd.Error) {
	if err := approval_exchange_operand(site, sent, true); err != .None do return {}, err
	got, err := approval_profile2_decode(Approval_Reply, payload)
	if err != .None do return {}, err
	if got.channel != sent.channel || got.child != sent.child || got.nonce != sent.nonce ||
	   got.sequence != sent.sequence || got.effect != sent.effect || got.opcode != sent.opcode {
		return {}, .Authority
	}
	if got.grant != site.grant do return {}, .Pin
	return got, .None
}
