#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:testing"

@(private)
Consume_Step :: enum u8 {
	Invalid, Measure, Encode, Decode, Compare, GrantRead, GrantMeasure, GrantWrite, Remeasure, Rewrite,
}

@(private)
Consume_Event :: struct { step: Consume_Step, size: int, err: dd.Error }

@(private)
Consume_Capture :: struct {
	events: [9]Consume_Event,
	count: int,
	wire, rendered: [318]u8,
	record: [256]u8,
	decoded: Approval_Call,
	grant: Engine_Grant,
	difference: Call_Difference,
}

@(private)
Consume_Fault :: struct { err: dd.Error, step: Consume_Step, field: string, offset: int }

@(private)
CONSUME_REQUEST :: dd.Digest{
	0x14,0xea,0x47,0x6e,0x65,0x5f,0x70,0xe9,0x0e,0xfe,0x62,0xbb,0xb7,0x9f,0x8e,0x08,
	0x6d,0x12,0x1c,0x1b,0xeb,0x3d,0x47,0xfc,0xe8,0xab,0x46,0xb5,0x3a,0x4f,0xd3,0x7e,
}

@(private)
CONSUME_POLICY :: dd.Digest{
	0xd3,0x74,0x3b,0xe5,0xc4,0xdc,0xaa,0xa2,0xe7,0xcd,0xb3,0xe4,0x94,0x1d,0x1f,0x6b,
	0x92,0x6f,0x59,0x09,0x4e,0x9a,0x54,0xcd,0x78,0x69,0x78,0xf2,0x14,0xab,0x59,0xe3,
}

@(private)
consume_offer :: proc() -> Approval_Call {
	return {
		opcode = .Consume, channel = {0 = 71}, child = {0 = 72}, nonce = {0 = 21},
		sequence = 2, effect = .Produce_Grant,
		grant = {
			operation = .Produce, namespace = .Release,
			caller = {0 = 1}, run = {0 = 2}, nonce = {0 = 21}, attempt = {0 = 3},
			request = CONSUME_REQUEST, policy = CONSUME_POLICY,
			workspace = {0x05060708, 10}, metadata_owner = {0x05060708, 11},
			parent = {0x05060708, 14},
			network = {.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG},
			deadline = 0x0100000000000001,
		},
	}
}

@(private)
consume_demand :: proc() -> (Exchange_Original, Approval_Call) {
	reference := link_reference()
	return {reference.channel, reference.child, reference.grant, reference.next, reference.step, .Consume}, {
		opcode = .Consume, channel = {0 = 71}, child = {0 = 72}, nonce = {0 = 21},
		sequence = 1, effect = .Produce_Grant,
		grant = {
			operation = .Produce, namespace = .Release,
			caller = {0 = 1}, run = {0 = 2}, nonce = {0 = 21}, attempt = {0 = 3},
			request = CONSUME_REQUEST, policy = CONSUME_POLICY,
			workspace = {0x05060708, 10}, metadata_owner = {0x05060708, 11},
			parent = {0x05060708, 14},
			network = {.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG},
			deadline = 0x0100000000000001,
		},
	}
}

@(private)
consume_poison :: proc(bytes: []u8) {
	for &b in bytes do b = 0xff
}

@(private)
consume_disjoint :: proc(a: rawptr, a_size: uintptr, b: rawptr, b_size: uintptr) -> bool {
	left, right := uintptr(a), uintptr(b)
	if left < right do return right - left >= a_size
	return left - right >= b_size
}

@(private)
consume_operands_valid :: proc(offer: ^Approval_Call, site: ^Exchange_Original,
                                demand: ^Approval_Call, dst: ^Consume_Capture) -> bool {
	return offer != nil && site != nil && demand != nil && dst != nil &&
	       consume_disjoint(offer, size_of(offer^), demand, size_of(demand^)) &&
	       consume_disjoint(offer, size_of(offer^), site, size_of(site^)) &&
	       consume_disjoint(demand, size_of(demand^), site, size_of(site^)) &&
	       consume_disjoint(dst, size_of(dst^), offer, size_of(offer^)) &&
	       consume_disjoint(dst, size_of(dst^), demand, size_of(demand^)) &&
	       consume_disjoint(dst, size_of(dst^), site, size_of(site^))
}

// The caller reserves all nine slots before making any call. Record results
// immediately, including errors. The bytes and views stay with the caller.
@(private)
consume_note :: proc(dst: ^Consume_Capture, step: Consume_Step,
                     size, width: int, err: dd.Error) -> dd.Error {
	dst.events[dst.count] = {step, size, err}
	dst.count += 1
	if err != .None do return err
	if size != width do return .Record
	return .None
}

@(private)
consume_capture :: proc(offer: ^Approval_Call, site: ^Exchange_Original,
                         demand: ^Approval_Call, dst: ^Consume_Capture) -> dd.Error {
	if !consume_operands_valid(offer, site, demand, dst) do return .Invalid
	if dst.count > len(dst.events) do return .Bounds
	if dst^ != {} do return .Invalid
	#assert(len(Consume_Capture{}.events) == 9)
	consume_poison(dst.wire[:])
	consume_poison(dst.rendered[:])
	consume_poison(dst.record[:])

	size, err := approval_profile2_encode(nil, offer^)
	if issue := consume_note(dst, .Measure, size, 317, err); issue != .None do return issue
	size, err = approval_profile2_encode(dst.wire[:], offer^)
	if issue := consume_note(dst, .Encode, size, 317, err); issue != .None do return issue

	// Freeze the actual encoder output while both decoders' views are live.
	wire_after_encode := dst.wire
	payload := string(dst.wire[:size])
	dst.decoded, err = approval_profile2_decode(Approval_Call, payload)
	if issue := consume_note(dst, .Decode, len(payload), 317, err); issue != .None do return issue
	dst.difference, err = compare_call2(payload, site, demand)
	if issue := consume_note(dst, .Compare, len(payload), 317, err); issue != .None do return issue
	if dst.wire != wire_after_encode do return .Record

	body := dst.wire[62:317]
	dst.grant, err = approval_decode(Engine_Grant, body)
	if issue := consume_note(dst, .GrantRead, len(body), 255, err); issue != .None do return issue
	size, err = approval_encode(nil, dst.grant)
	if issue := consume_note(dst, .GrantMeasure, size, 255, err); issue != .None do return issue
	size, err = approval_encode(dst.record[:], dst.grant)
	if issue := consume_note(dst, .GrantWrite, size, 255, err); issue != .None do return issue
	size, err = approval_profile2_encode(nil, dst.decoded)
	if issue := consume_note(dst, .Remeasure, size, 317, err); issue != .None do return issue
	size, err = approval_profile2_encode(dst.rendered[:], dst.decoded)
	if issue := consume_note(dst, .Rewrite, size, 317, err); issue != .None do return issue
	if dst.wire != wire_after_encode do return .Record
	return .None
}

@(private)
CONSUME_HEADER :: [62]u8{
	0 = 'N', 1 = 'O', 2 = 'K', 3 = 'O', 4 = 'I', 5 = 'M', 6 = 'A', 7 = '2',
	8 = 5, 9 = 71, 25 = 72, 41 = 21, 60 = 2, 61 = 1,
}

// Layout pins in grant-relative coordinates. The digest literals above are
// also checked against the separately frozen request and policy vectors.
@(private)
CONSUME_GRANT_MARKS :: [255]u8{
	0 = 1, 1 = 1, 2 = 1, 18 = 2, 34 = 21, 50 = 3,
	182 = 5, 183 = 6, 184 = 7, 185 = 8, 193 = 10,
	198 = 5, 199 = 6, 200 = 7, 201 = 8, 209 = 11,
	214 = 5, 215 = 6, 216 = 7, 217 = 8, 225 = 14,
	246 = 0x1f, 247 = 1, 254 = 1,
}

@(private)
consume_bytes_fault :: proc(got, want: []u8, step: Consume_Step, field: string,
                             base := 0) -> Consume_Fault {
	if len(got) != len(want) do return {.Record, step, field, base + min(len(got), len(want))}
	for b, i in got {
		if b != want[i] do return {.Record, step, field, base + i}
	}
	return {}
}

@(private)
consume_expected :: proc(dst: ^Link_Wire) -> Consume_Fault {
	want, err := link_input(.Gap)
	if err != .None do return {err, .Invalid, "link_input", -1}
	if want.size != 317 do return {.Record, .Invalid, "fixture.size", -1}
	header := CONSUME_HEADER
	if fault := consume_bytes_fault(want.bytes[:62], header[:], .Invalid, "fixture.header"); fault.err != .None {
		return fault
	}
	grant := CONSUME_GRANT_MARKS
	request, policy := CONSUME_REQUEST, CONSUME_POLICY
	copy(grant[82:114], request[:])
	copy(grant[114:146], policy[:])
	vector := transmute([]u8)string(approval_vector_grant)
	if fault := consume_bytes_fault(vector, grant[:], .Invalid, "grant.literal"); fault.err != .None {
		return fault
	}
	if fault := consume_bytes_fault(want.bytes[62:317], vector, .Invalid, "fixture.grant", 62); fault.err != .None {
		return fault
	}
	if dd.digest_bytes(transmute([]u8)string(approval_vector_request)) != request {
		return {.Record, .Invalid, "request.digest", -1}
	}
	if dd.digest_bytes(transmute([]u8)string(approval_vector_policy)) != policy {
		return {.Record, .Invalid, "policy.digest", -1}
	}
	dst^ = want
	return {}
}

// Field order and byte positions are independent of the production traversal.
@(private)
CONSUME_GRANT_FIELDS :: [?]struct { field: string, offset: int }{
	{"grant.operation", 0}, {"grant.namespace", 1}, {"grant.caller", 2}, {"grant.run", 18},
	{"grant.nonce", 34}, {"grant.attempt", 50}, {"grant.review", 66}, {"grant.request", 82},
	{"grant.policy", 114}, {"grant.manifest", 146}, {"grant.workspace.device", 178},
	{"grant.workspace.inode", 186}, {"grant.metadata_owner.device", 194},
	{"grant.metadata_owner.inode", 202}, {"grant.parent.device", 210}, {"grant.parent.inode", 218},
	{"grant.destination.parent.device", 226}, {"grant.destination.parent.inode", 234},
	{"grant.destination.leaf", 242}, {"grant.network", 246}, {"grant.deadline", 247},
}

@(private)
consume_grant_fault :: proc(want, got: ^Engine_Grant, step: Consume_Step, base: int) -> Consume_Fault {
	field := link_grant_difference(want, got)
	if field == "" do return {}
	for pin in CONSUME_GRANT_FIELDS {
		if pin.field == field do return {.Record, step, field, base + pin.offset}
	}
	return {.Record, step, field, -1}
}

@(private)
consume_call_fault :: proc(want, got: ^Approval_Call, step: Consume_Step) -> Consume_Fault {
	if got.opcode != want.opcode do return {.Record, step, "opcode", 8}
	if got.channel != want.channel do return {.Record, step, "channel", 9}
	if got.child != want.child do return {.Record, step, "child", 25}
	if got.nonce != want.nonce do return {.Record, step, "nonce", 41}
	if got.sequence != want.sequence do return {.Record, step, "sequence", 57}
	if got.effect != want.effect do return {.Record, step, "effect", 61}
	if fault := consume_grant_fault(&want.grant, &got.grant, step, 62); fault.err != .None do return fault
	if got.produced != {} do return {.Record, step, "produced", -1}
	if got.verified != {} do return {.Record, step, "verified", -1}
	if got.approval != {} do return {.Record, step, "approval", -1}
	if got.dispatch != {} do return {.Record, step, "dispatch", -1}
	if got.accepted != {} do return {.Record, step, "accepted", -1}
	if got.result != {} do return {.Record, step, "result", -1}
	return {}
}

@(private)
consume_pinned_call :: proc(sequence: u32) -> Approval_Call {
	reference := link_reference()
	return {
		opcode = .Consume, channel = reference.channel, child = reference.child,
		nonce = reference.grant.nonce, sequence = sequence, effect = reference.step,
		grant = reference.grant,
	}
}

@(private)
consume_original_fault :: proc(site: ^Exchange_Original, demand: ^Approval_Call) -> Consume_Fault {
	want := consume_pinned_call(1)
	// Pin the originals even if the site and demand were altered together.
	if site.opcode != .Consume do return {.Record, .Compare, "site.opcode", 8}
	if site.channel != (dd.ID{0 = 71}) do return {.Record, .Compare, "site.channel", 9}
	if site.child != (dd.ID{0 = 72}) do return {.Record, .Compare, "site.child", 25}
	if site.sequence != 1 do return {.Record, .Compare, "site.sequence", 57}
	if site.effect != .Produce_Grant do return {.Record, .Compare, "site.effect", 61}
	if fault := consume_grant_fault(&want.grant, &site.grant, .Compare, 62); fault.err != .None do return fault
	if site.grant.deadline >= 0x0102030405060708 do return {.Record, .Compare, "strict deadline", -1}
	return consume_call_fault(&want, demand, .Compare)
}

@(private)
CONSUME_EVENTS :: [9]Consume_Event{
	{.Measure, 317, .None}, {.Encode, 317, .None}, {.Decode, 317, .None},
	{.Compare, 317, .None}, {.GrantRead, 255, .None}, {.GrantMeasure, 255, .None},
	{.GrantWrite, 255, .None}, {.Remeasure, 317, .None}, {.Rewrite, 317, .None},
}

@(private)
consume_check :: proc(offer: ^Approval_Call, site: ^Exchange_Original,
                       demand: ^Approval_Call, got: ^Consume_Capture) -> Consume_Fault {
	if !consume_operands_valid(offer, site, demand, got) do return {.Invalid, .Invalid, "operands", -1}
	if got.count > len(got.events) do return {.Bounds, .Invalid, "count", -1}
	if got.count < 0 do return {.Invalid, .Invalid, "count", -1}
	expected: Link_Wire
	if fault := consume_expected(&expected); fault.err != .None do return fault
	want := consume_pinned_call(2)
	expected.bytes[317] = 0xff
	for event, i in CONSUME_EVENTS {
		step := event.step
		if i >= got.count do return {.Record, step, "count", -1}
		actual := got.events[i]
		if actual.step != step do return {.Record, step, "event.step", -1}
		if actual.err != .None do return {actual.err, step, "event.error", -1}
		if actual.size != event.size do return {.Record, step, "event.size", -1}

		fault: Consume_Fault
		switch step {
		case .Measure:
			fault = consume_call_fault(&want, offer, step)
		case .Encode:
			fault = consume_bytes_fault(got.wire[:317], expected.bytes[:317], step, "wire")
			if fault.err == .None && got.wire[317] != 0xff do fault = {.Record, step, "wire.guard", 317}
		case .Decode:
			fault = consume_call_fault(&want, &got.decoded, step)
		case .Compare:
			fault = consume_original_fault(site, demand)
			if fault.err != .None do return fault
			if !got.difference.number do return {.Record, step, "difference.number", -1}
			if got.difference.other do return {.Record, step, "difference.other", -1}
		case .GrantRead:
			fault = consume_grant_fault(&want.grant, &got.grant, step, 0)
			if fault.err == .None do fault = consume_grant_fault(&got.decoded.grant, &got.grant, step, 0)
		case .GrantWrite:
			fault = consume_bytes_fault(got.record[:255], transmute([]u8)string(approval_vector_grant), step, "record")
			if fault.err != .None do return fault
			fault = consume_bytes_fault(got.record[:255], got.wire[62:317], step, "record/body")
			if fault.err == .None && got.record[255] != 0xff do fault = {.Record, step, "record.guard", 255}
		case .Rewrite:
			fault = consume_bytes_fault(got.rendered[:317], expected.bytes[:317], step, "rendered")
			if fault.err != .None do return fault
			fault = consume_bytes_fault(got.rendered[:317], got.wire[:317], step, "rendered/wire")
			if fault.err == .None && got.rendered[317] != 0xff do fault = {.Record, step, "rendered.guard", 317}
		case .Invalid, .GrantMeasure, .Remeasure:
		}
		if fault.err != .None do return fault
	}
	return consume_bytes_fault(got.wire[:], expected.bytes[:], .Rewrite, "frozen wire")
}

@(private)
consume_expect_fault :: proc(t: ^testing.T, got, want: Consume_Fault) -> bool {
	return testing.expectf(t, got == want, "want %v at %v/%s[%d], got %v at %v/%s[%d]",
		want.err, want.step, want.field, want.offset, got.err, got.step, got.field, got.offset)
}

@(test)
approval_link_exchange_0012_gap :: proc(t: ^testing.T) {
	// L Address: journey 0012, ordinals 1..9, Directed 11, row 10, Codec.
	// This measurement leaves 0x1fff sites missing, accepted=false, zero replay rows.
	offer := consume_offer()
	site, demand := consume_demand()
	expected: Link_Wire
	if !consume_expect_fault(t, consume_expected(&expected), {}) do return
	if !consume_expect_fault(t, consume_original_fault(&site, &demand), {}) do return
	pinned := consume_pinned_call(2)
	if !consume_expect_fault(t, consume_call_fault(&pinned, &offer, .Measure), {}) do return
	capture: Consume_Capture
	err := consume_capture(&offer, &site, &demand, &capture)
	fault := consume_check(&offer, &site, &demand, &capture)
	consume_expect_fault(t, fault, {})
	testing.expect_value(t, err, .None)
}

@(private)
consume_expect_flags :: proc(t: ^testing.T, payload: string, site: ^Exchange_Original,
                              demand: ^Approval_Call, want: Call_Difference, err: dd.Error) {
	got, observed := compare_call2(payload, site, demand)
	testing.expect_value(t, observed, err)
	testing.expect_value(t, got, want)
}

@(test)
approval_link_exchange_value_controls :: proc(t: ^testing.T) {
	site, demand := consume_demand()
	cases := [?]struct { sequence: u32, channel: u8, flags: Call_Difference }{
		{1, 71, {false, false}}, {2, 71, {true, false}},
		{1, 73, {false, true}}, {2, 73, {true, true}},
		{65535, 71, {true, false}}, {65536, 71, {true, false}},
	}
	expected: Link_Wire
	if !consume_expect_fault(t, consume_expected(&expected), {}) do return
	for item in cases {
		offer := consume_offer()
		offer.sequence, offer.channel[0] = item.sequence, item.channel
		wire: [318]u8
		consume_poison(wire[:])
		size, err := approval_profile2_encode(wire[:], offer)
		if !testing.expectf(t, size == 317 && err == .None, "sequence %d/channel %d: %d, %v",
			item.sequence, item.channel, size, err) {
			continue
		}
		want := expected.bytes
		want[9] = item.channel
		want[57], want[58] = 0, u8(item.sequence >> 16)
		want[59], want[60] = u8((item.sequence >> 8) & 0xff), u8(item.sequence & 0xff)
		want[317] = 0xff
		testing.expect_value(t, wire, want)
		consume_expect_flags(t, string(wire[:size]), &site, &demand, item.flags, .None)
		testing.expect_value(t, wire, want)
	}
	consume_expect_fault(t, consume_original_fault(&site, &demand), {})
}

@(test)
approval_link_exchange_production_write_errors :: proc(t: ^testing.T) {
	fields := [?]string{"zero sequence", "over sequence", "split nonce", "reserved network"}
	canary: [318]u8
	consume_poison(canary[:])
	inactive_fields := LINK_INACTIVE_FIELDS
	for i in 0..<(len(fields) + len(inactive_fields)) {
		offer := consume_offer()
		label: string
		if i < len(fields) {
			label = fields[i]
			switch label {
			case "zero sequence": offer.sequence = 0
			case "over sequence": offer.sequence = 65537
			case "split nonce": offer.nonce[0] = 22
			case "reserved network": offer.grant.network = transmute(Network_Permissions)u8(0x9f)
			}
		} else {
			label = inactive_fields[i-len(fields)]
			link_mutate_inactive(&offer, label)
		}
		output := canary
		size, err := approval_profile2_encode(nil, offer)
		testing.expectf(t, size == 0 && err == .Record, "%s measure: %d, %v", label, size, err)
		size, err = approval_profile2_encode(output[:], offer)
		testing.expectf(t, size == 0 && err == .Record, "%s write: %d, %v", label, size, err)
		testing.expect_value(t, output, canary)

		site, demand := consume_demand()
		observed: Consume_Capture
		testing.expect_value(t, consume_capture(&offer, &site, &demand, &observed), .Record)
		testing.expect_value(t, observed.count, 1)
		testing.expect_value(t, observed.events[0], Consume_Event{.Measure, 0, .Record})
		testing.expect_value(t, observed.wire, canary)
	}
	offer := consume_offer()
	output := canary
	size, err := approval_profile2_encode(output[:316], offer)
	testing.expect_value(t, size, 0)
	testing.expect_value(t, err, .Bounds)
	testing.expect_value(t, output, canary)
	record_canary: [256]u8
	consume_poison(record_canary[:])
	record := record_canary
	size, err = approval_encode(record[:254], offer.grant)
	testing.expect_value(t, size, 0)
	testing.expect_value(t, err, .Bounds)
	testing.expect_value(t, record, record_canary)
}

@(private)
consume_expect_bad_payload :: proc(t: ^testing.T, payload: string, label: string,
                                    site: ^Exchange_Original, demand: ^Approval_Call) {
	value, err := approval_profile2_decode(Approval_Call, payload)
	testing.expectf(t, value == {} && err == .Record, "%s (%d bytes): decode %v", label, len(payload), err)
	flags, compare_error := compare_call2(payload, site, demand)
	testing.expectf(t, flags == {} && compare_error == .Record, "%s (%d bytes): compare %v %v",
		label, len(payload), flags, compare_error)
}

@(private)
consume_expect_bad_grant :: proc(t: ^testing.T, body: []u8) {
	value, err := approval_decode(Engine_Grant, body)
	testing.expectf(t, value == {} && err == .Record, "%d bytes: grant read %v", len(body), err)
}

@(test)
approval_link_exchange_production_read_errors :: proc(t: ^testing.T) {
	site, demand := consume_demand()
	expected: Link_Wire
	if !consume_expect_fault(t, consume_expected(&expected), {}) do return
	for end in 0..<317 {
		consume_expect_bad_payload(t, string(expected.bytes[:end]), "prefix", &site, &demand)
	}
	suffix := expected.bytes
	suffix[317] = 0xa5
	consume_expect_bad_payload(t, string(suffix[:]), "suffix", &site, &demand)
	for at in 0..<8 {
		bad := expected.bytes
		bad[at] ~= 1
		consume_expect_bad_payload(t, string(bad[:317]), "magic", &site, &demand)
	}
	for variant in ([?]struct { label: string, offset: int, value: u8 }{
		{"profile 1", 7, '1'}, {"reply direction", 8, 133}, {"split nonce", 41, 22},
		{"zero sequence", 60, 0}, {"reserved network bit", 308, 0x9f},
	}) {
		bad := expected.bytes
		bad[variant.offset] = variant.value
		consume_expect_bad_payload(t, string(bad[:317]), variant.label, &site, &demand)
	}
	bad := expected.bytes
	bad[58], bad[60] = 1, 1
	consume_expect_bad_payload(t, string(bad[:317]), "sequence 65537", &site, &demand)

	for end in 62..<317 do consume_expect_bad_grant(t, expected.bytes[62:end])
	consume_expect_bad_grant(t, suffix[62:])
	consume_expect_fault(t, consume_original_fault(&site, &demand), {})
}

@(test)
approval_link_exchange_comparison_controls :: proc(t: ^testing.T) {
	offer := consume_offer()
	site, demand := consume_demand()
	// The empty payload would be Record if decoded before operand validation.
	consume_expect_flags(t, "", nil, &demand, {}, .Invalid)
	consume_expect_flags(t, "", &site, nil, {}, .Invalid)
	for err in ([?]dd.Error{.Authority, .Pin}) {
		bad := demand
		if err == .Authority do bad.sequence = 2
		if err == .Pin do bad.grant.deadline += 1
		consume_expect_flags(t, "", &site, &bad, {}, err)
		observed: Consume_Capture
		testing.expect_value(t, consume_capture(&offer, &site, &bad, &observed), err)
		testing.expect_value(t, observed.count, 4)
		testing.expect_value(t, observed.events[3], Consume_Event{.Compare, 317, err})
		testing.expect_value(t, observed.difference, Call_Difference{})
		consume_expect_fault(t, consume_check(&offer, &site, &bad, &observed), {err, .Compare, "event.error", -1})
	}

	expected: Link_Wire
	if !consume_expect_fault(t, consume_expected(&expected), {}) do return
	for field in ([?]string{"network", "effect", "both nonces"}) {
		changed := offer
		want := expected.bytes
		switch field {
		case "network":
			changed.grant.network += {.Validate}
			want[308] = 0x3f
		case "effect":
			changed.effect = di.Effect(2)
			want[61] = 2
		case "both nonces":
			changed.nonce[0], changed.grant.nonce[0] = 22, 22
			want[41], want[96] = 22, 22
		}
		want[317] = 0xff
		observed: Consume_Capture
		if !testing.expect_value(t, consume_capture(&changed, &site, &demand, &observed), .None) do continue
		testing.expect_value(t, observed.difference, Call_Difference{true, true})
		testing.expect_value(t, observed.wire, want)
		testing.expect_value(t, observed.rendered, want)
		testing.expect_value(t, observed.decoded, changed)
	}

	// Identical changes to site, demand and the rendered offer preserve the
	// expected Gap flags. Even exact agreement at sequence 1 supplies no pin.
	site.grant.network += {.Validate}
	demand.grant.network += {.Validate}
	offer.grant.network += {.Validate}
	for sequence in ([?]u32{2, 1}) {
		offer.sequence = sequence
		observed: Consume_Capture
		if !testing.expect_value(t, consume_capture(&offer, &site, &demand, &observed), .None) do continue
		testing.expect_value(t, observed.difference, Call_Difference{sequence == 2, false})
		want := expected.bytes
		want[60], want[308], want[317] = u8(sequence), 0x3f, 0xff
		testing.expect_value(t, observed.wire, want)
		consume_expect_fault(t, consume_original_fault(&site, &demand), {.Record, .Compare, "grant.network", 308})
		fault := Consume_Fault{.Record, .Measure, "grant.network", 308}
		if sequence == 1 do fault = {.Record, .Measure, "sequence", 57}
		consume_expect_fault(t, consume_check(&offer, &site, &demand, &observed), fault)
	}
}

@(private)
consume_check_framed_fixture :: proc(frame, want: []u8) -> Consume_Fault {
	// Fixture split only. The prefix never enters the payload codec.
	if len(frame) != 321 do return {.Record, .Invalid, "frame.size", -1}
	prefix := [4]u8{0x00, 0x00, 0x01, 0x3d}
	if fault := consume_bytes_fault(frame[:4], prefix[:], .Invalid, "frame.prefix"); fault.err != .None {
		return fault
	}
	return consume_bytes_fault(frame[4:], want, .Invalid, "frame.payload", 4)
}

@(test)
approval_link_exchange_literal_frame :: proc(t: ^testing.T) {
	expected: Link_Wire
	if !consume_expect_fault(t, consume_expected(&expected), {}) do return
	fixture := [322]u8{2 = 1, 3 = 0x3d, 321 = 0xff}
	copy(fixture[4:321], expected.bytes[:317])
	consume_expect_fault(t, consume_check_framed_fixture(fixture[:321], expected.bytes[:317]), {})
	for at in 0..<4 {
		fixture[at] ~= 1
		consume_expect_fault(t, consume_check_framed_fixture(fixture[:321], expected.bytes[:317]),
			{.Record, .Invalid, "frame.prefix", at})
		fixture[at] ~= 1
	}
	fixture[4+60] = 1
	consume_expect_fault(t, consume_check_framed_fixture(fixture[:321], expected.bytes[:317]),
		{.Record, .Invalid, "frame.payload", 64})
	fixture[4+60] = 2
	for size in ([?]int{320, 322}) {
		consume_expect_fault(t, consume_check_framed_fixture(fixture[:size], expected.bytes[:317]),
			{.Record, .Invalid, "frame.size", -1})
	}
}

@(private)
CONSUME_HEADERS :: [?]struct { field: string, offset: int }{
	{"opcode", 8}, {"channel", 9}, {"child", 25},
	{"nonce", 41}, {"sequence", 57}, {"effect", 61},
}

@(private)
consume_mutate_header :: proc(call: ^Approval_Call, field: string) {
	switch field {
	case "opcode": call.opcode = .Current
	case "channel": call.channel[15] = 1
	case "child": call.child[15] = 1
	case "nonce": call.nonce[15] = 1
	case "sequence": call.sequence += 1
	case "effect": call.effect = di.Effect(2)
	}
}

@(private)
consume_probe_call :: proc(t: ^testing.T, offer: ^Approval_Call, site: ^Exchange_Original,
                            demand: ^Approval_Call, probe: ^Consume_Capture, changed: ^Approval_Call,
                            field: string, offset: int, side: Consume_Step) {
	switch side {
	case .Measure:
		consume_expect_fault(t, consume_check(changed, site, demand, probe), {.Record, side, field, offset})
	case .Decode:
		saved := probe.decoded
		probe.decoded = changed^
		consume_expect_fault(t, consume_check(offer, site, demand, probe), {.Record, side, field, offset})
		probe.decoded = saved
	case .Compare:
		consume_expect_fault(t, consume_check(offer, site, changed, probe), {.Record, side, field, offset})
	case .Invalid, .Encode, .GrantRead, .GrantMeasure, .GrantWrite, .Remeasure, .Rewrite:
		testing.expectf(t, false, "unexpected side %v", side)
	}
}

@(test)
approval_link_exchange_capture_value_mutations :: proc(t: ^testing.T) {
	offer := consume_offer()
	site, demand := consume_demand()
	measured: Consume_Capture
	if !testing.expect_value(t, consume_capture(&offer, &site, &demand, &measured), .None) do return
	if !consume_expect_fault(t, consume_check(&offer, &site, &demand, &measured), {}) do return

	// The measured values continue borrowing measured.wire. Probe arrays
	// are independent copies and have never been used as decoder inputs.
	probe := Consume_Capture{
		events = measured.events, count = measured.count,
		wire = measured.wire, rendered = measured.rendered, record = measured.record,
		decoded = measured.decoded, grant = measured.grant, difference = measured.difference,
	}
	for side in ([?]Consume_Step{.Measure, .Decode, .Compare}) {
		original := offer
		if side == .Decode do original = measured.decoded
		if side == .Compare do original = demand
		for pin in CONSUME_HEADERS {
			bad := original
			consume_mutate_header(&bad, pin.field)
			consume_probe_call(t, &offer, &site, &demand, &probe, &bad, pin.field, pin.offset, side)
		}
		for pin in CONSUME_GRANT_FIELDS {
			bad := original
			link_mutate_grant(&bad.grant, pin.field)
			consume_probe_call(t, &offer, &site, &demand, &probe, &bad, pin.field, 62+pin.offset, side)
		}
		for field in LINK_INACTIVE_FIELDS {
			bad := original
			link_mutate_inactive(&bad, field)
			consume_probe_call(t, &offer, &site, &demand, &probe, &bad, field, -1, side)
		}
	}
	for pin in CONSUME_HEADERS {
		// Exchange_Original has no separate header nonce. Its grant nonce
		// is covered below.
		bad := site
		field: string
		switch pin.field {
		case "opcode": bad.opcode, field = .Current, "site.opcode"
		case "channel": bad.channel[15], field = 1, "site.channel"
		case "child": bad.child[15], field = 1, "site.child"
		case "sequence": bad.sequence, field = 2, "site.sequence"
		case "effect": bad.effect, field = di.Effect(2), "site.effect"
		case "nonce": continue
		}
		consume_expect_fault(t, consume_check(&offer, &bad, &demand, &probe),
			{.Record, .Compare, field, pin.offset})
	}
	for pin in CONSUME_GRANT_FIELDS {
		bad := site
		link_mutate_grant(&bad.grant, pin.field)
		consume_expect_fault(t, consume_check(&offer, &bad, &demand, &probe),
			{.Record, .Compare, pin.field, 62+pin.offset})

		probe.grant = measured.grant
		link_mutate_grant(&probe.grant, pin.field)
		consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe),
			{.Record, .GrantRead, pin.field, pin.offset})
	}
	probe.grant = measured.grant
	consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe), {})
}

@(test)
approval_link_exchange_capture_event_mutations :: proc(t: ^testing.T) {
	offer := consume_offer()
	site, demand := consume_demand()
	measured: Consume_Capture
	if !testing.expect_value(t, consume_capture(&offer, &site, &demand, &measured), .None) do return
	if !consume_expect_fault(t, consume_check(&offer, &site, &demand, &measured), {}) do return
	probe := Consume_Capture{
		events = measured.events, count = measured.count,
		wire = measured.wire, rendered = measured.rendered, record = measured.record,
		decoded = measured.decoded, grant = measured.grant, difference = measured.difference,
	}
	for event, i in CONSUME_EVENTS {
		probe.events[i].size += 1
		consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe),
			{.Record, event.step, "event.size", -1})
		probe.events[i] = event
		probe.events[i].err = .Pin
		consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe),
			{.Pin, event.step, "event.error", -1})
		probe.events[i] = event

		probe.count -= 1
		for j in i..<probe.count do probe.events[j] = measured.events[j+1]
		field := "event.step" if i < probe.count else "count"
		consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe), {.Record, event.step, field, -1})
		probe.events, probe.count = measured.events, measured.count

		if i > 0 {
			probe.events[i] = measured.events[i-1]
			consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe),
				{.Record, event.step, "event.step", -1})
			probe.events[i] = event
		}
		for j in (i+1)..<len(probe.events) {
			probe.events[i], probe.events[j] = measured.events[j], event
			consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe),
				{.Record, event.step, "event.step", -1})
			probe.events[i], probe.events[j] = event, measured.events[j]
		}
	}
	probe.difference.number = false
	consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe),
		{.Record, .Compare, "difference.number", -1})
	probe.difference.number, probe.difference.other = true, true
	consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe),
		{.Record, .Compare, "difference.other", -1})
	probe.difference = measured.difference

	for output in ([?]struct { bytes: []u8, step: Consume_Step, field, guard: string }{
		{probe.wire[:], .Encode, "wire", "wire.guard"},
		{probe.record[:], .GrantWrite, "record", "record.guard"},
		{probe.rendered[:], .Rewrite, "rendered", "rendered.guard"},
	}) {
		for &b, i in output.bytes {
			b ~= 1
			field := output.field if i < len(output.bytes)-1 else output.guard
			consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe),
				{.Record, output.step, field, i})
			b ~= 1
		}
	}
	// Retain both faults while reporting the earliest measured position.
	probe.wire[60] ~= 1
	probe.record[246] ~= 1
	consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe), {.Record, .Encode, "wire", 60})
	probe.wire[60] ~= 1
	consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe), {.Record, .GrantWrite, "record", 246})
	probe.record[246] ~= 1
	consume_expect_fault(t, consume_check(&offer, &site, &demand, &probe), {})
}

@(test)
approval_link_exchange_capture_storage_controls :: proc(t: ^testing.T) {
	offer := consume_offer()
	site, demand := consume_demand()
	scratch: Consume_Capture
	consume_expect_fault(t, consume_check(&offer, &site, &demand, &scratch), {.Record, .Measure, "count", -1})
	testing.expect_value(t, consume_capture(nil, &site, &demand, &scratch), .Invalid)
	testing.expect_value(t, consume_capture(&offer, nil, &demand, &scratch), .Invalid)
	testing.expect_value(t, consume_capture(&offer, &site, nil, &scratch), .Invalid)
	testing.expect_value(t, consume_capture(&offer, &site, &demand, nil), .Invalid)
	testing.expect_value(t, consume_capture(&offer, &site, &offer, &scratch), .Invalid)
	testing.expect_value(t, consume_capture(&scratch.decoded, &site, &demand, &scratch), .Invalid)
	testing.expect_value(t, scratch, Consume_Capture{})

	scratch.count = -1
	testing.expect_value(t, consume_capture(&offer, &site, &demand, &scratch), .Invalid)
	consume_expect_fault(t, consume_check(&offer, &site, &demand, &scratch), {.Invalid, .Invalid, "count", -1})
	scratch.count = 10
	testing.expect_value(t, consume_capture(&offer, &site, &demand, &scratch), .Bounds)
	consume_expect_fault(t, consume_check(&offer, &site, &demand, &scratch), {.Bounds, .Invalid, "count", -1})
	scratch.count = 0
	scratch.wire[317] = 1
	testing.expect_value(t, consume_capture(&offer, &site, &demand, &scratch), .Invalid)
	testing.expect_value(t, scratch.wire[317], u8(1))
}
