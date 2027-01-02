#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:testing"

@(private)
Exchange_Vector :: struct {
	grant, body: string,
	opcode: Approval_Opcode,
	effect: di.Effect,
	nonce: u8,
}

@(private)
exchange_vector_pending :: proc(t: ^testing.T, vector: Exchange_Vector) -> (Exchange_Original, Approval_Call, bool) {
	grant, ge := approval_decode(Engine_Grant, transmute([]u8)vector.grant)
	if !testing.expect_value(t, ge, .None) do return {}, {}, false
	site := Exchange_Original{{0 = 71}, {0 = 72}, grant, 1, vector.effect, vector.opcode}
	call := Approval_Call{
		opcode = vector.opcode, channel = {0 = 71}, child = {0 = 72},
		nonce = {0 = vector.nonce}, sequence = 1, effect = vector.effect,
	}
	body := transmute([]u8)vector.body
	err: dd.Error
	#partial switch vector.opcode {
	case .Validate_Produced: call.produced, err = approval_decode(Approval_Produced, body)
	case .Validate_Verified: call.verified, err = approval_decode(Approval_Verified, body)
	case .Validate_Approval: call.approval, err = approval_decode(Engine_Approval, body)
	case .Consume: call.grant = grant
	case .Dispatch: call.dispatch, err = approval_decode(Engine_Submission_Dispatch, body)
	case .Accepted: call.accepted, err = approval_decode(Approval_Accepted, body)
	}
	return site, call, testing.expect_value(t, err, .None)
}

@(private)
exchange_vector_header :: proc(frame: []u8, tag, nonce: u8, sequence: u32, effect: di.Effect,
                              channel := u8(71), child := u8(72)) {
	copy(frame[:8], "NOKOIMA2")
	frame[8], frame[9], frame[25], frame[41], frame[61] = tag, channel, child, nonce, u8(effect)
	for &b, i in frame[57:61] do b = u8(sequence >> uint(8 * (3-i)))
}

@(private)
exchange_expect_call :: proc(t: ^testing.T, payload: string, site: ^Exchange_Original,
                             body: ^Approval_Call, err: dd.Error, difference := Call_Difference{},
                             loc := #caller_location) {
	got, actual := compare_call2(payload, site, body)
	testing.expect_value(t, actual, err, loc = loc)
	testing.expect_value(t, got, difference, loc = loc)
}

@(private)
exchange_expect_bad_reply :: proc(t: ^testing.T, payload: string, site: ^Exchange_Original,
                                  sent: ^Approval_Call, err: dd.Error, loc := #caller_location) {
	got, actual := compare_reply2(payload, site, sent)
	testing.expect_value(t, actual, err, loc = loc)
	testing.expect_value(t, got, Approval_Reply{}, loc = loc)
}

@(private)
EXCHANGE_GRANTS :: [3]string{approval_vector_grant, approval_vector_verify_grant, approval_vector_handoff_grant}

@(private)
EXCHANGE_VECTORS :: [?]Exchange_Vector{
	{EXCHANGE_GRANTS[1], approval_vector_produced,  .Validate_Produced, .None, 22},
	{EXCHANGE_GRANTS[2], approval_vector_produced,  .Validate_Produced, .None, 23},
	{EXCHANGE_GRANTS[2], approval_vector_verified,  .Validate_Verified, .None, 23},
	{EXCHANGE_GRANTS[2], approval_vector_approval,  .Validate_Approval, .None, 23},
	{EXCHANGE_GRANTS[0], EXCHANGE_GRANTS[0], .Consume, .Produce_Grant, 21},
	{EXCHANGE_GRANTS[1], EXCHANGE_GRANTS[1], .Consume, .Verify_Grant, 22},
	{EXCHANGE_GRANTS[2], EXCHANGE_GRANTS[2], .Consume, .Handoff_Grant, 23},
	{EXCHANGE_GRANTS[0], approval_vector_dispatch, .Dispatch, .App_Accept, 21},
	{EXCHANGE_GRANTS[0], approval_vector_dmg_accepted[:57], .Dispatch, .Dmg_Accept, 21},
	{EXCHANGE_GRANTS[0], approval_vector_accepted, .Accepted, .App_Accept, 21},
	{EXCHANGE_GRANTS[0], approval_vector_dmg_accepted, .Accepted, .Dmg_Accept, 21},
	{EXCHANGE_GRANTS[0], "", .Current, .Private_Copy, 21},
}

@(test)
approval_exchange_admitted_calls_and_replies :: proc(t: ^testing.T) {
	for vector in EXCHANGE_VECTORS {
		site, pending, ok := exchange_vector_pending(t, vector)
		if !ok do continue
		frame: [4096]u8
		exchange_vector_header(frame[:], u8(vector.opcode), vector.nonce, 1, vector.effect)
		copy(frame[62:], vector.body)
		payload := string(frame[:62+len(vector.body)])
		exchange_expect_call(t, payload, &site, &pending, .None)

		// Every inactive arm is tested individually against an otherwise valid Call.
		for arm in ([?]Approval_Opcode{
			.Validate_Produced, .Validate_Verified, .Validate_Approval, .Consume, .Dispatch, .Accepted, .Terminal,
		}) {
			if arm == vector.opcode do continue
			bad := pending
			#partial switch arm {
			case .Validate_Produced: bad.produced.stamps[0].tag = 1
			case .Validate_Verified: bad.verified.produced_stamps[0].tag = 1
			case .Validate_Approval: bad.approval.decision[0] = 1
			case .Consume: bad.grant.deadline = 1
			case .Dispatch: bad.dispatch.invocation[0] = 1
			case .Accepted: bad.accepted.submission_id[0] = 1
			case .Terminal: bad.result.tool = .None
			}
			exchange_expect_call(t, payload, &site, &bad, .Record)
		}
		exchange_expect_call(t, string(frame[:len(payload)+1]), &site, &pending, .Record)
		exchange_expect_bad_reply(t, payload, &site, &pending, .Record)

		reply: [512]u8
		exchange_vector_header(reply[:], 128+u8(vector.opcode), vector.nonce, 1, vector.effect)
		reply[62], reply[72] = 1, 38
		copy(reply[73:], vector.grant)
		response := string(reply[:73+len(vector.grant)])
		got, err := compare_reply2(response, &site, &pending)
		testing.expect_value(t, err, .None)
		testing.expect_value(t, got, Approval_Reply{
			vector.opcode, {0 = 71}, {0 = 72}, {0 = vector.nonce}, 1, vector.effect,
			{.Complete, .None, .None}, 38, site.grant,
		})
		exchange_expect_call(t, response, &site, &pending, .Record)
	}
}

@(test)
approval_exchange_scope_matrix :: proc(t: ^testing.T) {
	// Spell the admitted scope numerically to catch changes to effect boundaries.
	intervals := [3][2]u8{{1, 39}, {40, 46}, {48, 59}}
	for grant, i in EXCHANGE_GRANTS {
		for effect in u8(0)..=u8(62) {
			vector := Exchange_Vector{grant, "", .Current, di.Effect(effect), 21+u8(i)}
			site, pending, ok := exchange_vector_pending(t, vector)
			if !ok do continue
			frame: [62]u8
			exchange_vector_header(frame[:], 6, vector.nonce, 1, vector.effect)
			admitted := intervals[i][0] <= effect && effect <= intervals[i][1]
			exchange_expect_call(t, string(frame[:]), &site, &pending, .None if admitted else .Authority)
		}

		for base in EXCHANGE_VECTORS {
			if base.opcode == .Current do continue
			vector := base
			vector.grant, vector.nonce = grant, 21+u8(i)
			if base.opcode == .Consume do vector.body = grant
			site, pending, ok := exchange_vector_pending(t, vector)
			if !ok do continue
			frame: [4096]u8
			exchange_vector_header(frame[:], u8(vector.opcode), vector.nonce, 1, vector.effect)
			copy(frame[62:], vector.body)
			payload := string(frame[:62+len(vector.body)])
			admitted: bool
			#partial switch vector.opcode {
			case .Validate_Produced: admitted = i >= 1
			case .Validate_Verified, .Validate_Approval: admitted = i == 2
			case .Consume: admitted = u8(vector.effect) == intervals[i][0]
			case .Dispatch, .Accepted: admitted = i == 0
			}
			exchange_expect_call(t, payload, &site, &pending, .None if admitted else .Authority)
			if !admitted do continue
			// The codec admits a changed effect on 2..5. Both originals agree
			// on the changed header, which still falls outside the site scope.
			if vector.opcode <= .Consume {
				site.effect = .Build_Argv
			} else {
				site.effect = .Dmg_Accept if vector.effect == .App_Accept else .App_Accept
			}
			pending.effect = site.effect
			want := dd.Error.Authority if vector.opcode <= .Consume else .Record
			exchange_expect_call(t, payload, &site, &pending, want)
		}
	}
}

@(test)
approval_exchange_call_differences_and_sequence_limits :: proc(t: ^testing.T) {
	vector := EXCHANGE_VECTORS[4]
	site, pending, ok := exchange_vector_pending(t, vector)
	if !ok do return
	frame: [62+len(approval_vector_grant)]u8
	exchange_vector_header(frame[:], 5, 21, 1, .Produce_Grant)
	copy(frame[62:], vector.body)
	for seq in ([?]u32{0, 1, 2, 65535, 65536, 65537}) {
		for other in ([?]bool{false, true}) {
			exchange_vector_header(frame[:], 5, 21, seq, .Produce_Grant)
			frame[len(frame)-1] = 2 if other else 1 // same nonce, changed deadline
			if seq == 0 || seq == 65537 {
				exchange_expect_call(t, string(frame[:]), &site, &pending, .Record)
			} else {
				exchange_expect_call(t, string(frame[:]), &site, &pending, .None, {seq != 1, other})
			}
		}
		// The same bound applies to both independent inputs.
		original, expected := site, pending
		original.sequence, expected.sequence = seq, seq
		frame[len(frame)-1] = 1
		exchange_expect_call(t, string(frame[:]), &original, &expected,
		                     .Record if seq == 0 || seq == 65537 else .None)
	}
	exchange_vector_header(frame[:], 5, 21, 1, .Produce_Grant)
	frame[len(frame)-1] = 2
	changed := pending
	changed.grant.deadline += 1
	exchange_expect_call(t, string(frame[:]), &site, &changed, .Pin)
	frame[len(frame)-1] = 1
	for pos in ([?]int{9, 25, 61}) {
		frame[pos] += 1
		exchange_expect_call(t, string(frame[:]), &site, &pending, .None, {other = true})
		frame[pos] -= 1
	}
	frame[41], frame[96] = 22, 22
	exchange_expect_call(t, string(frame[:]), &site, &pending, .None, {other = true})
	frame[41], frame[96] = 21, 21
	frame[8] = 6
	exchange_expect_call(t, string(frame[:62]), &site, &pending, .None, {other = true})
	frame[8] = 5
	// Move the channel ID into the child's position and vice versa.
	frame[9], frame[25] = 72, 71
	exchange_expect_call(t, string(frame[:]), &site, &pending, .None, {other = true})

	for pos in ([?]int{9, 25, 41}) {
		exchange_vector_header(frame[:], 5, 21, 1, .Produce_Grant)
		frame[pos] = 0
		exchange_expect_call(t, string(frame[:]), &site, &pending, .Record)
	}
}

@(test)
approval_exchange_call_active_record_substitutions :: proc(t: ^testing.T) {
	// Each replacement is at a field which can vary without changing the
	// record's codec validity. The original comes from the unmodified fixture.
	for vector, i in EXCHANGE_VECTORS {
		site, pending, ok := exchange_vector_pending(t, vector)
		if !ok do continue
		frame: [4096]u8
		exchange_vector_header(frame[:], u8(vector.opcode), vector.nonce, 1, vector.effect)
		copy(frame[62:], vector.body)
		#partial switch vector.opcode {
		case .Validate_Produced:
			frame[62+len(vector.body)-1] ~= 1 // retained stamp digest
		case .Validate_Verified:
			frame[62+len(approval_vector_verify_grant)+len(approval_vector_produced)-1] ~= 1
		case .Validate_Approval:
			frame[62+len(vector.body)-1] ~= 1 // verification nonce
		case .Dispatch, .Accepted:
			frame[62+15] = 1 // invocation tail
		case .Consume, .Current:
			continue
		}
		got, err := compare_call2(string(frame[:62+len(vector.body)]), &site, &pending)
		testing.expectf(t, err == .None && got == (Call_Difference{other = true}), "fixture %d", i)
	}
}

@(test)
approval_exchange_reply_correspondence_and_refusals :: proc(t: ^testing.T) {
	vector := EXCHANGE_VECTORS[11]
	site, pending, ok := exchange_vector_pending(t, vector)
	if !ok do return
	frame: [73+len(approval_vector_grant)+1]u8
	exchange_vector_header(frame[:], 134, 21, 1, .Private_Copy)
	frame[62], frame[63], frame[64], frame[72] = 2, u8(dd.Error.Authority), u8(dd.Error.IO), 38
	copy(frame[73:], vector.grant)
	payload := string(frame[:len(frame)-1])
	owner := Approval_Reply{.Current, {0 = 71}, {0 = 72}, {0 = 21}, 1, .Private_Copy,
	                       {.Refused, .Authority, .IO}, 38, site.grant}
	got, err := compare_reply2(payload, &site, &pending)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, got, owner)

	// Compare independently observed outcome and time as the launcher would.
	// Changing any one field preserves correspondence and changes that observation.
	for pos in ([?]int{62, 63, 64, 72}) {
		frame[pos] += 1
		actual, read_error := compare_reply2(payload, &site, &pending)
		testing.expect_value(t, read_error, .None)
		want := owner
		switch pos {
		case 62: want.outcome.status = .Failed
		case 63: want.outcome.primary = .Recovery_Required
		case 64: want.outcome.cleanup = .Cancelled
		case 72: want.now = 39
		}
		testing.expect_value(t, actual, want)
		testing.expect(t, actual != owner)
		frame[pos] -= 1
	}
	frame[62] = 4
	got, err = compare_reply2(payload, &site, &pending)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, got.outcome, Engine_Outcome{.Unknown, .Authority, .IO})
	frame[62] = 2

	for pos in ([?]int{8, 9, 25, 41, 60, 61}) {
		frame[pos] += 1
		if pos == 41 do frame[73+34] += 1 // keep nonce echo within Reply canonical
		exchange_expect_bad_reply(t, payload, &site, &pending, .Authority)
		if pos == 41 do frame[73+34] -= 1
		frame[pos] -= 1
	}
	// Effects 8 and 9 are distinct despite using the same Current opcode.
	testing.expect_value(t, u8(site.effect), u8(8))
	frame[61] = 9
	exchange_expect_bad_reply(t, payload, &site, &pending, .Authority)
	frame[61] = 8
	frame[9], frame[25] = 72, 71
	exchange_expect_bad_reply(t, payload, &site, &pending, .Authority)
	frame[9], frame[25] = 71, 72

	for size in ([?]int{0, 1, 8, 61, len(payload)-1, len(frame)}) {
		exchange_expect_bad_reply(t, string(frame[:size]), &site, &pending, .Record)
	}
	frame[7] = '1'
	exchange_expect_bad_reply(t, payload, &site, &pending, .Record)
	frame[7] = '2'
	frame[72] = 0
	exchange_expect_bad_reply(t, payload, &site, &pending, .Record)
	frame[72] = 38

	exchange_expect_bad_reply(t, payload, nil, &pending, .Invalid)
	exchange_expect_bad_reply(t, payload, &site, nil, .Invalid)
	exchange_expect_call(t, "", nil, &pending, .Invalid)
	exchange_expect_call(t, "", &site, nil, .Invalid)
	exchange_expect_bad_reply(t, payload, &site, &Approval_Call{}, .Record)
	exchange_expect_call(t, "", &site, &Approval_Call{}, .Record)

	// Independently corrupt the supplied pending echo while the delivered
	// Reply remains valid. No fallback using the Reply's header is possible.
	for pos in ([?]int{8, 9, 25, 41, 60, 61}) {
		bad := pending
		switch pos {
		case 8:
			bad.opcode = .Validate_Produced
			bad.produced, err = approval_decode(Approval_Produced, transmute([]u8)string(approval_vector_produced))
			if !testing.expect_value(t, err, .None) do return
		case 9: bad.channel[15] = 1
		case 25: bad.child[15] = 1
		case 41: bad.nonce[15] = 1
		case 60: bad.sequence = 2
		case 61: bad.effect = .Sign_Storage
		}
		exchange_expect_bad_reply(t, payload, &site, &bad, .Authority)
	}
	bad := pending
	bad.result.tool = .None
	exchange_expect_bad_reply(t, payload, &site, &bad, .Record)
	exchange_expect_bad_reply(t, "", &site, &bad, .Record)
	original := site
	original.grant.deadline = 0
	exchange_expect_bad_reply(t, payload, &original, &pending, .Record)
	exchange_expect_bad_reply(t, payload, &Exchange_Original{}, &pending, .Record)
	exchange_expect_call(t, "", &Exchange_Original{}, &pending, .Record)
}

@(test)
approval_exchange_reply_full_grant_and_borrow :: proc(t: ^testing.T) {
	grants := EXCHANGE_GRANTS
	effects := [3]di.Effect{.Produce_Grant, .Verify_Grant, .Handoff_Grant}
	for grant, i in grants {
		nonce := 21+u8(i)
		vector := Exchange_Vector{grant, "", .Current, effects[i], nonce}
		site, pending, ok := exchange_vector_pending(t, vector)
		if !ok do continue
		frame: [512]u8
		exchange_vector_header(frame[:], 134, nonce, 1, vector.effect)
		frame[62], frame[72] = 1, 38
		copy(frame[73:], grant)
		payload := string(frame[:73+len(grant)])
		got, err := compare_reply2(payload, &site, &pending)
		if !testing.expect_value(t, err, .None) do continue
		if i == 2 {
			testing.expect_value(t, got.grant.destination.leaf, "approved")
			testing.expect(t, raw_data(got.grant.destination.leaf) == raw_data(frame[73+246:]))
		}

		// Run/caller/attempt/request/policy, the parent identity and
		// the deadline are independently mutable within a canonical grant.
		for offset in ([?]int{17, 33, 65, 113, 145, 217, 225, len(grant)-1}) {
			frame[73+offset] ~= 1
			if i == 2 && (offset == 217 || offset == 225) {
				// Handoff's destination parent must equal the grant parent.
				frame[73+offset+16] ~= 1
			}
			exchange_expect_bad_reply(t, payload, &site, &pending, .Pin)
			frame[73+offset] ~= 1
			if i == 2 && (offset == 217 || offset == 225) do frame[73+offset+16] ~= 1
		}
		if i == 0 {
			for offset in ([?]int{185, 193, 201, 209, 246}) {
				frame[73+offset] ~= (32 if offset == 246 else 64)
				exchange_expect_bad_reply(t, payload, &site, &pending, .Pin)
				frame[73+offset] ~= (32 if offset == 246 else 64)
			}
		}
		if i != 0 {
			frame[73+177] ~= 1
			exchange_expect_bad_reply(t, payload, &site, &pending, .Pin)
			frame[73+177] ~= 1
			network := 73+len(grant)-9
			frame[network] ~= 32
			exchange_expect_bad_reply(t, payload, &site, &pending, .Pin)
			frame[network] ~= 32
		}
		if i == 2 {
			for offset in ([?]int{81, 246}) {
				frame[73+offset] ~= 1
				exchange_expect_bad_reply(t, payload, &site, &pending, .Pin)
				frame[73+offset] ~= 1
			}
		}

		// A different valid operation grant, retaining the expected nonce.
		// The receive-side codec accepts it, but the full G comparison must not.
		other := grants[(i+1)%len(grants)]
		copy(frame[73:], other)
		frame[73+34] = nonce
		exchange_expect_bad_reply(t, string(frame[:73+len(other)]), &site, &pending, .Pin)
		frame[73+1] = 0 // noncanonical namespace
		exchange_expect_bad_reply(t, string(frame[:73+len(other)]), &site, &pending, .Record)
	}
}

@(test)
approval_exchange_terminal_replies_use_inner_v1 :: proc(t: ^testing.T) {
	terminals := [?]string{approval_vector_terminal, approval_vector_refusal}
	effects := [2]di.Effect{.Candidate_Close, .None}
	// The retained v1 fixtures encode the same big-endian sequence 0x00000102.
	sequence :: u32(258)
	for vector, i in terminals {
		pending, err := approval_decode(Approval_Call, transmute([]u8)vector)
		if !testing.expect_value(t, err, .None) do continue
		grant, ge := approval_decode(Engine_Grant, transmute([]u8)string(approval_vector_grant))
		if !testing.expect_value(t, ge, .None) do continue
		effect := effects[i]
		site := Exchange_Original{{0 = 71}, {0 = 72}, grant, sequence, effect, .Terminal}
		reply: [73+len(approval_vector_grant)]u8
		exchange_vector_header(reply[:], 137, 21, sequence, effect)
		reply[62], reply[72] = 1, 38
		copy(reply[73:], approval_vector_grant)
		response := string(reply[:])
		got, re := compare_reply2(response, &site, &pending)
		testing.expect_value(t, re, .None)
		testing.expect_value(t, got, Approval_Reply{
			.Terminal, {0 = 71}, {0 = 72}, {0 = 21}, sequence, effect,
			{.Complete, .None, .None}, 38, grant,
		})
		exchange_expect_call(t, vector, &site, &pending, .Record)
		bad := pending
		bad.result.completion = .Help_Written
		exchange_expect_bad_reply(t, response, &site, &bad, .Record)
		bad = pending
		bad.accepted.submission_id[0] = 1
		exchange_expect_bad_reply(t, response, &site, &bad, .Record)
		bad = pending
		bad.sequence += 1
		exchange_expect_bad_reply(t, response, &site, &bad, .Authority)
	}
}

@(test)
approval_exchange_incomplete_terminal_reply_checks_pending_and_echo :: proc(t: ^testing.T) {
	// Incomplete Terminal2 has no evidence after its 105-byte inner v1 Call.
	terminal: [12+len(approval_vector_refusal)]u8
	copy(terminal[:12], "NOKOIMT2\x00\x00\x00\x69")
	copy(terminal[12:], approval_vector_refusal)
	sent, err := decode_terminal2(terminal[:])
	if !testing.expect_value(t, err, .None) do return
	grant, ge := approval_decode(Engine_Grant, transmute([]u8)string(approval_vector_grant))
	if !testing.expect_value(t, ge, .None) do return
	site := Exchange_Original{{0 = 71}, {0 = 72}, grant, 258, .None, .Terminal}
	owner := Approval_Reply{
		.Terminal, {0 = 71}, {0 = 72}, {0 = 21}, 258, .None,
		{.Refused, .Authority, .None}, 38, grant,
	}
	reply: [73+len(approval_vector_grant)]u8
	exchange_vector_header(reply[:], 137, 21, 258, .None)
	reply[62], reply[63], reply[72] = 2, u8(dd.Error.Authority), 38
	copy(reply[73:], approval_vector_grant)
	payload := string(reply[:])

	// A valid reply matching the site cannot repair a different pending Call.
	bad := sent.call
	bad.sequence = 1
	exchange_expect_bad_reply(t, payload, &site, &bad, .Authority)
	bad = sent.call
	bad.effect = .Build_Argv
	exchange_expect_bad_reply(t, payload, &site, &bad, .Authority)

	// A valid pending Call cannot repair a different reply echo.
	exchange_vector_header(reply[:], 137, 21, 1, .None)
	exchange_expect_bad_reply(t, payload, &site, &sent.call, .Authority)
	exchange_vector_header(reply[:], 137, 21, 258, .Build_Argv)
	exchange_expect_bad_reply(t, payload, &site, &sent.call, .Authority)
	exchange_vector_header(reply[:], 137, 21, 258, .None)
	reply[len(reply)-1] = 2 // Same nonce and changed grant deadline.
	exchange_expect_bad_reply(t, payload, &site, &sent.call, .Pin)
	reply[61] = u8(di.Effect.Build_Argv)
	exchange_expect_bad_reply(t, payload, &site, &sent.call, .Authority)
	reply[61], reply[len(reply)-1] = 0, 1

	reply[7] = '1'
	legacy, legacy_error := approval_decode(Approval_Reply, reply[:])
	testing.expect_value(t, legacy_error, .None)
	testing.expect_value(t, legacy, owner)
	exchange_expect_bad_reply(t, payload, &site, &sent.call, .Record)
	reply[7] = '2'
	exchange_expect_bad_reply(t, "", &site, &sent.call, .Record)
	got, re := compare_reply2(payload, &site, &sent.call)
	testing.expect_value(t, re, .None)
	testing.expect_value(t, got, owner)
}

@(test)
approval_exchange_terminal_verify_and_handoff_replies :: proc(t: ^testing.T) {
	grants := EXCHANGE_GRANTS
	for record, i in ([?]string{approval_vector_verified, approval_vector_moved}) {
		effect := .Candidate_Reopen if i == 0 else di.Effect.Durable_Reopen
		nonce := 22+u8(i)
		grant_vector := grants[i+1]
		grant, ge := approval_decode(Engine_Grant, transmute([]u8)grant_vector)
		if !testing.expect_value(t, ge, .None) do continue
		site := Exchange_Original{{0 = 71}, {0 = 72}, grant, 1, effect, .Terminal}

		inner: [4096]u8
		exchange_vector_header(inner[:], 9, nonce, 1, effect)
		inner[7], inner[62], inner[66], inner[68] = '1', 1, 2, 2+u8(i)
		if i == 1 do inner[67] = 2
		copy(inner[105:], record)
		pending, err := approval_decode(Approval_Call, inner[:105+len(record)])
		if !testing.expect_value(t, err, .None) do continue

		reply: [512]u8
		exchange_vector_header(reply[:], 137, nonce, 1, effect)
		reply[62], reply[72] = 1, 38
		copy(reply[73:], grant_vector)
		got, re := compare_reply2(string(reply[:73+len(grant_vector)]), &site, &pending)
		testing.expect_value(t, re, .None)
		testing.expect_value(t, got, Approval_Reply{
			.Terminal, {0 = 71}, {0 = 72}, {0 = nonce}, 1, effect,
			{.Complete, .None, .None}, 38, grant,
		})
	}
}

@(test)
approval_exchange_reply_sequence_and_payload_limits :: proc(t: ^testing.T) {
	vector := EXCHANGE_VECTORS[11]
	site, pending, ok := exchange_vector_pending(t, vector)
	if !ok do return
	frame: [73+len(approval_vector_grant)]u8
	frame[62], frame[72] = 1, 38
	copy(frame[73:], vector.grant)
	for seq in ([?]u32{0, 1, 65535, 65536, 65537}) {
		exchange_vector_header(frame[:], 134, 21, seq, .Private_Copy)
		payload := string(frame[:])
		if seq == 0 || seq == 65537 {
			exchange_expect_bad_reply(t, payload, &site, &pending, .Record)
			continue
		}
		if seq != 1 do exchange_expect_bad_reply(t, payload, &site, &pending, .Authority)
		original, sent := site, pending
		original.sequence, sent.sequence = seq, seq
		got, err := compare_reply2(payload, &original, &sent)
		testing.expect_value(t, err, .None)
		testing.expect_value(t, got.sequence, seq)
	}

	large, alloc := make([]u8, IMAGE_APPROVAL_PAYLOAD_MAX+1, context.allocator)
	if !testing.expect(t, alloc == nil) do return
	defer delete(large, context.allocator)
	exchange_vector_header(frame[:], 134, 21, 1, .Private_Copy)
	copy(large, frame[:])
	exchange_expect_bad_reply(t, string(large[:IMAGE_APPROVAL_PAYLOAD_MAX]), &site, &pending, .Record)
	exchange_expect_bad_reply(t, string(large), &site, &pending, .Bounds)
	exchange_vector_header(large, 6, 21, 1, .Private_Copy)
	exchange_expect_call(t, string(large[:IMAGE_APPROVAL_PAYLOAD_MAX]), &site, &pending, .Record)
	exchange_expect_call(t, string(large), &site, &pending, .Bounds)
}

@(test)
approval_exchange_buffered_and_fresh_call_differences :: proc(t: ^testing.T) {
	vector := EXCHANGE_VECTORS[11]
	site, pending, ok := exchange_vector_pending(t, vector)
	if !ok do return
	buffered, fresh: [62]u8
	exchange_vector_header(buffered[:], 6, 21, 2, .Private_Copy)
	exchange_vector_header(fresh[:], 6, 21, 1, .Sign_Storage)
	buffered_difference, buffered_error := compare_call2(string(buffered[:]), &site, &pending)
	fresh_difference, fresh_error := compare_call2(string(fresh[:]), &site, &pending)
	testing.expect_value(t, buffered_error, .None)
	testing.expect_value(t, fresh_error, .None)
	testing.expect_value(t, buffered_difference, Call_Difference{number = true})
	testing.expect_value(t, fresh_difference, Call_Difference{other = true})
}
