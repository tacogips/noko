#+test

#+build darwin
package imagenative

import dd "../../desktopdelivery"
import di ".."
import "core:testing"

@(private = "file")
terminal2_test_reject :: proc(t: ^testing.T, bytes: []u8, want := dd.Error.Record) {
	value, err := decode_terminal2(bytes)
	testing.expect_value(t, err, want)
	testing.expect_value(t, value, Approval_Terminal2{})
}

@(private = "file")
terminal2_test_no_write :: proc(t: ^testing.T, value: ^Approval_Terminal2, want := dd.Error.Record, capacity := 21687) {
	buffer: [21687]u8
	for &b in buffer do b = 0xa5
	size, err := encode_terminal2(buffer[:capacity], value)
	testing.expect_value(t, err, want)
	testing.expect_value(t, size, 0)
	for b in buffer {
		if b != 0xa5 {
			testing.expect(t, false, "invalid encode changed output")
			break
		}
	}
}

@(private = "file")
terminal2_test_round_trip :: proc(t: ^testing.T, bytes: []u8, completion: di.Image_Command_Completion) {
	value, err := decode_terminal2(bytes)
	testing.expect_value(t, err, dd.Error.None)
	if err != .None do return
	testing.expect_value(t, value.call.result.completion, completion)
	measure, measure_err := encode_terminal2(nil, &value)
	testing.expect_value(t, measure_err, dd.Error.None)
	testing.expect_value(t, measure, len(bytes))
	buffer: [21688]u8
	buffer[len(bytes)] = 0xa5
	n, write_err := encode_terminal2(buffer[:], &value)
	testing.expect_value(t, write_err, dd.Error.None)
	testing.expect_value(t, n, len(bytes))
	testing.expect_value(t, string(buffer[:len(bytes)]), string(bytes))
	testing.expect_value(t, buffer[len(bytes)], u8(0xa5))
	terminal2_test_no_write(t, &value, .Bounds, len(bytes)-1)
	terminal2_test_reject(t, buffer[:len(bytes)+1], .Bounds if len(bytes) == 21687 else .Record)
}

@(test)
approval_terminal2_independent_vectors_and_truncations :: proc(t: ^testing.T) {
	completions := [4]di.Image_Command_Completion{.Incomplete, .Candidate_Closed, .Observations_Complete, .Handoff_Complete}
	sizes := [4]int{117, 13961, 2886, 12 + (2356+31+2) + 2673 + 2*7737}
	for completion, i in completions {
		wire, n, inner := terminal2_vector(u8(i), destination = "A")
		testing.expect_value(t, n, sizes[i])
		terminal2_test_round_trip(t, wire[:n], completion)
		_, v1_err := approval_decode(Approval_Call, wire[:n])
		testing.expect_value(t, v1_err, dd.Error.Record)
		_, embedded_err := approval_decode(Approval_Call, wire[12:12+inner])
		testing.expect_value(t, embedded_err, dd.Error.None)
		terminal2_test_reject(t, wire[12:12+inner])
		for length in 0..<n {
			_, err := decode_terminal2(wire[:length])
			if err == .None {
				testing.expectf(t, false, "accepted %v truncated to %d of %d bytes", completion, length, n)
				break
			}
		}
	}

	wire, n, inner := terminal2_vector(3, Terminal2_Test_Long_Version, Terminal2_Test_Long_Destination, copied_image_tag = 2)
	testing.expect_value(t, inner, 3020)
	testing.expect_value(t, n, 21687)
	terminal2_test_round_trip(t, wire[:n], .Handoff_Complete)
	terminal2_test_reject(t, wire[:n+1], .Bounds)
	wire, n, _ = terminal2_vector(1, inplace = true)
	terminal2_test_round_trip(t, wire[:n], .Candidate_Closed)
}

@(test)
approval_terminal2_incomplete_preserves_valid_submission_prefixes :: proc(t: ^testing.T) {
	for app in 0..=2 {
		for dmg in 0..=(2 if app == 2 else 0) {
			wire, n, inner := terminal2_vector(0, app_flags = u8(app), dmg_flags = u8(dmg))
			increases := [3]int{0, 57, 131}
			testing.expect_value(t, inner, 105+increases[app]+increases[dmg])
			terminal2_test_round_trip(t, wire[:n], .Incomplete)
		}
	}
	wire, n, _ := terminal2_vector(0, app_flags = 2, dmg_flags = 2)
	testing.expect_value(t, n, 379)
	// A diagnostic ID need not have been retained even if Accepted was.
	wire[12+69+58] = 0
	terminal2_test_round_trip(t, wire[:n], .Incomplete)
	wire, n, _ = terminal2_vector(0, app_flags = 1, dmg_flags = 1)
	terminal2_test_reject(t, wire[:n])
}

@(test)
approval_terminal2_rejects_wrong_framing_completion_and_inactive_values :: proc(t: ^testing.T) {
	wire, n, inner := terminal2_vector(1)
	for i in 0..<8 {
		wire[i] ~= 1
		terminal2_test_reject(t, wire[:n])
		wire[i] ~= 1
	}
	lengths := [6][4]u8{{}, {0, 0, 0, 104}, {0, 0, 0, 105}, {0, 0, 4, 149}, {0, 0, 11, 205}, {255, 255, 255, 255}}
	for &length in lengths {
		copy(wire[8:12], length[:])
		terminal2_test_reject(t, wire[:n])
	}
	// A real Dispatch is longer than the global inner minimum and passes v1.
	copy(wire[12:], transmute([]u8)string(approval_vector_terminal[:62]))
	wire[10], wire[11], wire[20], wire[73] = 0, 119, 7, 18
	copy(wire[74:], transmute([]u8)string(approval_vector_dispatch))
	_, v1_err := approval_decode(Approval_Call, wire[12:131])
	testing.expect_value(t, v1_err, dd.Error.None)
	terminal2_test_reject(t, wire[:131])
	reply_len := len(approval_vector_reply)
	wire[10], wire[11] = u8(reply_len >> 8), u8(reply_len & 255)
	copy(wire[12:], transmute([]u8)string(approval_vector_reply))
	terminal2_test_reject(t, wire[:12+reply_len])
	wire, n, inner = terminal2_vector(1)
	for tag in ([4]u8{0, 2, 3, 255}) {
		wire[80] = tag
		terminal2_test_reject(t, wire[:n])
	}
	wire[80] = 1
	wire[12+7] = '2'
	terminal2_test_reject(t, wire[:n])
	wire[12+7] = '1'
	copy(wire[:8], "NOKOIMA2")
	terminal2_test_reject(t, wire[:n])
	copy(wire[:8], "NOKOIMT2")
	_, header_err := approval_profile2_decode(Approval_Call, string(wire[:n]))
	testing.expect_value(t, header_err, dd.Error.Record)

	value, err := decode_terminal2(wire[:n])
	testing.expect_value(t, err, dd.Error.None)
	if err != .None do return
	arm := value.evidence.(Approval_Terminal2_Production)
	arm.parents.deltas[3].effect = .Move
	value.evidence = arm
	terminal2_test_no_write(t, &value)
	arm.parents.deltas[3] = {}
	arm.candidate.evidence.image.creation.stamp.tag = 1
	value.evidence = arm
	terminal2_test_no_write(t, &value)
	value.evidence = {}
	terminal2_test_no_write(t, &value)
	value.evidence = Approval_Terminal2_Incomplete{}
	terminal2_test_no_write(t, &value)
	value.call.result.completion = .Help_Written
	terminal2_test_no_write(t, &value)
	terminal2_test_no_write(t, nil)

	wire, n, inner = terminal2_vector(0)
	value, err = decode_terminal2(wire[:n])
	testing.expect_value(t, err, dd.Error.None)
	if err != .None do return
	value.evidence = Approval_Terminal2_Verification{}
	terminal2_test_no_write(t, &value)
	terminal2_test_reject(t, wire[:12+inner+1])
}

@(test)
approval_terminal2_production_links_and_all_invocation_collisions :: proc(t: ^testing.T) {
	wire, n, inner := terminal2_vector(1)
	parents := 12+inner
	snapshot := parents+2054
	revisions := snapshot+7736
	invocations := [5]int{12+70, 12+219, revisions+1, revisions+996, revisions+1991}
	for first, i in invocations {
		for second in invocations[:i] {
			original := wire[first]
			wire[first] = wire[second]
			// Keep the slot dispatch, Accepted and Produced in
			// agreement, so the cross-record collision reaches its guard.
			if i == 1 do wire[first+74], wire[12+968] = wire[second], wire[second]
			terminal2_test_reject(t, wire[:n])
			wire[first] = original
			if i == 1 do wire[first+74], wire[12+968] = original, original
		}
	}

	// Each mutation below leaves the v1 payload identical.
	for offset in ([?]int{
		parents+98, parents+99, parents+99+2+389, // count, order, creation stamp
		snapshot+2, snapshot+1004+65, snapshot+2599, snapshot+5818, // origin, P, inactive rows
		revisions, revisions+995+17+39, // effect and signed length
		revisions+1990+17+494+65, // stapled stat drifts while content stays the same
	}) {
		wire[offset] ~= 1
		terminal2_test_reject(t, wire[:n])
		wire[offset] ~= 1
	}
	wire[revisions+17+40] = 42
	terminal2_test_reject(t, wire[:n])
	wire[revisions+17+40] = 41
	// Change a signed measurement's length and stat together.
	for offset in ([2]int{revisions+995+17+39, revisions+995+17+494+33}) do wire[offset] = 17
	terminal2_test_reject(t, wire[:n])
	wire, n, inner = terminal2_vector(1, inplace = true)
	wire[12+inner+2054+7736+17+494+97] = 66
	terminal2_test_reject(t, wire[:n])
}

@(test)
approval_terminal2_transfer_links_and_verify_parent_order :: proc(t: ^testing.T) {
	wire, n, inner := terminal2_vector(2)
	parents := 12+inner
	first, second := parents+99, parents+718
	row: [619]u8
	copy(row[:], wire[first:second])
	copy(wire[first:second], wire[second:second+619])
	copy(wire[second:second+619], row[:])
	terminal2_test_reject(t, wire[:n])
	wire, n, inner = terminal2_vector(2)
	wire[12+inner+718] = 42
	terminal2_test_reject(t, wire[:n])

	wire, n, inner = terminal2_vector(3, destination = "A")
	parents = 12+inner
	sealed := parents+2673
	durable := sealed+7737
	// Preserve v1 bytes while altering each of the cross-links.
	for offset in ([?]int{
		parents+1956, sealed+2, durable+34, // Move pair and full origins
		sealed+1+1004+65, durable+1+1004+65, // P at the two cuts
		durable+1+1102+57, durable+1+1621+494+65, // root mtime, descendant ctime
		sealed+1+256+73, durable+1+256+205, // version and destination
	}) {
		wire[offset] ~= 1
		terminal2_test_reject(t, wire[:n])
		wire[offset] ~= 1
	}
	// Copy the whole valid durable shape over the sealed shape.
	copy(wire[sealed:durable], wire[durable:n])
	terminal2_test_reject(t, wire[:n])
}

@(test)
approval_terminal2_independent_projections :: proc(t: ^testing.T) {
	producer, np, _ := terminal2_vector(1)
	verifier, nv, _ := terminal2_vector(2)
	transfer, nt, _ := terminal2_vector(3)
	p, ep := decode_terminal2(producer[:np])
	v, ev := decode_terminal2(verifier[:nv])
	h, eh := decode_terminal2(transfer[:nt])
	testing.expect_value(t, ep, dd.Error.None)
	testing.expect_value(t, ev, dd.Error.None)
	testing.expect_value(t, eh, dd.Error.None)
	if ep != .None || ev != .None || eh != .None do return

	prior := p.evidence.(Approval_Terminal2_Production).parents.final
	vg := v.call.result.verified.record.grant
	hg := h.call.result.moved.record.grant
	issue := Approval_Terminal2_Expected{
		grant = &vg, producer_grant = &p.call.result.produced.record.grant,
		produced = &p.call.result.produced, issue_parent = &prior,
	}
	testing.expect(t, approval_terminal2_matches(&v, &issue))
	issue.grant = &hg
	issue.verifier_grant = &vg
	issue.verified = &v.call.result.verified
	prior = v.evidence.(Approval_Terminal2_Verification).parents.final
	testing.expect(t, approval_terminal2_matches(&h, &issue))
	prior.changed.tv_sec += 1
	testing.expect(t, !approval_terminal2_matches(&h, &issue))
	prior.changed.tv_sec -= 1
	vg.deadline += 1
	testing.expect(t, !approval_terminal2_matches(&h, &issue))
	vg.deadline -= 1
	hg.caller[0] ~= 1
	testing.expect(t, !approval_terminal2_matches(&h, &issue))

	slot := p.call.result.submissions[1]
	issue = {submissions = {1 = &slot}}
	testing.expect(t, approval_terminal2_matches(&p, &issue))
	slot.dispatch.input.length += 1
	testing.expect(t, !approval_terminal2_matches(&p, &issue))
	slot.dispatch.input.length -= 1
	slot.accepted.submission_id[0] ~= 1
	testing.expect(t, !approval_terminal2_matches(&p, &issue))

	wire, n, _ := terminal2_vector(0)
	incomplete, err := decode_terminal2(wire[:n])
	testing.expect_value(t, err, dd.Error.None)
	testing.expect(t, approval_terminal2_matches(&incomplete, &issue))
	issue.grant = &vg
	testing.expect(t, !approval_terminal2_matches(&incomplete, &issue))
}
