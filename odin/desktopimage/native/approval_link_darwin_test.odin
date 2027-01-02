#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:testing"

@(private)
Link_Case :: enum u8 { Invalid, First, Gap, Other, Both, Zero, Last, Over }
@(private)
Link_Site :: enum u8 {
	Invalid, Init, IssueOffer, IssueWrite, IssueConfirm, BindOffer, BindWrite,
	BindConfirm, Ask, Answer, Open, Send, Service, NegativeDelivery,
}
@(private)
Link_Q_Cursor :: struct { pc, lane, number, carry, scope: u32 }
@(private)
Link_Q_Edge :: struct { offer, sample, disposition, output, effect, next: u32 }
@(private)
Link_Target :: struct {
	index: u8,
	site: Link_Site,
	audit, cursor: Link_Q_Cursor,
	edge: Link_Q_Edge,
}
@(private)
Link_Reference :: struct {
	channel, child: dd.ID,
	grant: Engine_Grant,
	next: u32,
	step: di.Effect,
}
@(private)
Link_Wire :: struct { bytes: [318]u8, size: int }
@(private)
Link_Read :: struct {
	value: Approval_Call,
	err: dd.Error,
	measured, written: int,
	measure_error, write_error: dd.Error,
	encoded: Link_Wire,
	attempted_encode: bool,
}
@(private)
Link_Finding :: enum u8 { Invalid, Exact, Number, Other, Both, Malformed }
@(private)
Link_Report :: struct { finding: Link_Finding, codec_fields: bool, missing_sites: u16, accepted: bool }

@(private)
LINK_SIZE :: 317
@(private)
LINK_GUARD :: u8(0xff)
@(private)
LINK_ALL_SITES_MISSING :: u16(0x1fff)
@(private)
LINK_OVERALL :: u64(0x0102030405060708)

// Static review data for iap_control_ordinary_skipsequence_twin_0012_run.
// Q source: 70305988e3c4d45fa1c2d9d22dbab5410f2100b8,
// SHA-256 ee03d7c4c1a7827beb266ac384b6be58180f797d04f1ac42ccea50bb317724f3.
// alinkproof77.log records the independent comparison of all 13 rows and
// prior-cursor audit links with retained trace SHA-256
// d966cf2ae915f672446f4370b74dc7302f8ca24ebb5175ec9ec20688171f7fb6.
// Static comparison supplies no replay or formal acceptance.
//
// Row 10 proposes a fresh P with strict deadline, omitted optional bits,
// effect 1, occurrence 1 and burn purpose. The first-call number is 1;
// due/gap offers 2 and Q buffers correlation 2. Row 11 offers gapService
// with clean input at pc 11; refusal refers to reference and revokes
// oldToken. Next is 11 + 318 * 36. Row 12 uses presented and oldPending.
// There is no Burn write, W pair, start or receipt in this inventory.
//
// The retained skipSequence refutation (apsum75.log) records input (112,1)
// at first difference 11, cursor (12,0,1,0,1) and edge (112,1,1,31,23,12)
// after the same audit (11,0,1,2,1). This is pending service, with zero burns.
// The due/gap input at 10, the clean site offer at 11, and the separate
// iap_combined_skipsequence_mixed_witness input selectedInput(due,mixed,
// gapService) at 11 are distinct. Neither comparison case Both nor the
// clean-letter service fallthrough substitutes for an audit.
@(private)
LINK_TARGETS :: [13]Link_Target{
	{0,  .Init,             {1,0,0,0,0},  {1,0,0,0,0},   {0,0,0,0,0,1}},
	{1,  .IssueOffer,       {1,0,0,0,0},  {2,0,0,5,0},   {1,1,1,14,14,2}},
	{2,  .IssueWrite,       {2,0,0,5,0},  {3,0,0,0,1},   {1,1,2,0,26,3}},
	{3,  .IssueConfirm,     {3,0,0,0,1},  {4,0,0,0,1},   {1,1,3,0,39,4}},
	{4,  .BindOffer,        {4,0,0,0,1},  {5,0,0,0,1},   {1,1,1,14,14,5}},
	{5,  .BindWrite,        {5,0,0,0,1},  {6,0,0,0,1},   {1,1,2,0,26,6}},
	{6,  .BindConfirm,      {6,0,0,0,1},  {7,0,0,0,1},   {1,1,3,0,39,7}},
	{7,  .Ask,              {7,0,0,0,1},  {8,0,0,0,1},   {1,1,1,14,14,8}},
	{8,  .Answer,           {8,0,0,0,1},  {9,0,0,0,1},   {1,1,3,63,47,9}},
	{9,  .Open,             {9,0,0,0,1},  {10,0,1,0,1},  {1,1,3,62,48,10}},
	{10, .Send,             {10,0,1,0,1}, {11,0,1,2,1},  {1,5,1,14,14,11}},
	{11, .Service,          {11,0,1,2,1}, {11,36,1,0,0}, {112,1,4,39,147,11459}},
	{12, .NegativeDelivery, {11,36,1,0,0}, {313,0,0,0,0}, {1,1,7,54,42,313}},
}

@(private)
link_reference :: proc() -> Link_Reference {
	return {
		channel = dd.ID{0 = 71},
		child = dd.ID{0 = 72},
		grant = {
			operation = .Produce,
			namespace = .Release,
			caller = dd.ID{0 = 1},
			run = dd.ID{0 = 2},
			nonce = dd.ID{0 = 21},
			attempt = dd.ID{0 = 3},
			request = dd.digest_bytes(transmute([]u8)string(approval_vector_request)),
			policy = dd.digest_bytes(transmute([]u8)string(approval_vector_policy)),
			workspace = {0x05060708, 10},
			metadata_owner = {0x05060708, 11},
			parent = {0x05060708, 14},
			network = {.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG},
			deadline = 0x0100000000000001,
		},
		next = 1,
		step = .Produce_Grant,
	}
}

@(private)
link_input :: proc(kind: Link_Case) -> (Link_Wire, dd.Error) {
	if kind < .First || kind > .Over do return {}, .Invalid
	wire: Link_Wire
	#assert(len(approval_vector_grant) == 255)
	copy(wire.bytes[:8], transmute([]u8)string("NOKOIMA2"))
	wire.bytes[8] = 5
	wire.bytes[9], wire.bytes[25], wire.bytes[41] = 71, 72, 21
	switch kind {
	case .First, .Other:
		wire.bytes[60] = 1
	case .Gap, .Both:
		wire.bytes[60] = 2
	case .Zero:
	case .Last, .Over:
		wire.bytes[58] = 1
		if kind == .Over do wire.bytes[60] = 1
	case .Invalid:
		return {}, .Invalid
	}
	if kind == .Other || kind == .Both do wire.bytes[9] = 73
	wire.bytes[61] = 1
	copy(wire.bytes[62:LINK_SIZE], transmute([]u8)string(approval_vector_grant))
	wire.size = LINK_SIZE
	return wire, .None
}

@(private)
link_read :: proc(input: string) -> Link_Read {
	read: Link_Read
	read.value, read.err = approval_profile2_decode(Approval_Call, input)
	if read.err != .None do return read

	read.attempted_encode = true
	read.measured, read.measure_error = approval_profile2_encode(nil, read.value)
	read.encoded.bytes[317] = LINK_GUARD
	read.written, read.write_error = approval_profile2_encode(read.encoded.bytes[:], read.value)
	read.encoded.size = read.written
	return read
}

@(private)
link_grant_difference :: proc(want, got: ^Engine_Grant) -> string {
	if got.operation != want.operation do return "grant.operation"
	if got.namespace != want.namespace do return "grant.namespace"
	if got.caller != want.caller do return "grant.caller"
	if got.run != want.run do return "grant.run"
	if got.nonce != want.nonce do return "grant.nonce"
	if got.attempt != want.attempt do return "grant.attempt"
	if got.review != want.review do return "grant.review"
	if got.request != want.request do return "grant.request"
	if got.policy != want.policy do return "grant.policy"
	if got.manifest != want.manifest do return "grant.manifest"
	if got.workspace.device != want.workspace.device do return "grant.workspace.device"
	if got.workspace.inode != want.workspace.inode do return "grant.workspace.inode"
	if got.metadata_owner.device != want.metadata_owner.device do return "grant.metadata_owner.device"
	if got.metadata_owner.inode != want.metadata_owner.inode do return "grant.metadata_owner.inode"
	if got.parent.device != want.parent.device do return "grant.parent.device"
	if got.parent.inode != want.parent.inode do return "grant.parent.inode"
	if got.destination.parent.device != want.destination.parent.device do return "grant.destination.parent.device"
	if got.destination.parent.inode != want.destination.parent.inode do return "grant.destination.parent.inode"
	if got.destination.leaf != want.destination.leaf do return "grant.destination.leaf"
	if got.network != want.network do return "grant.network"
	if got.deadline != want.deadline do return "grant.deadline"
	return ""
}

@(private)
link_call_difference :: proc(reference: ^Link_Reference, call: ^Approval_Call) -> string {
	if call.opcode != .Consume do return "opcode"
	if call.channel != reference.channel do return "channel"
	if call.child != reference.child do return "child"
	if call.nonce != reference.grant.nonce do return "nonce"
	if call.effect != reference.step do return "effect"
	if field := link_grant_difference(&reference.grant, &call.grant); field != "" do return field
	if call.produced != {} do return "produced"
	if call.verified != {} do return "verified"
	if call.approval != {} do return "approval"
	if call.dispatch != {} do return "dispatch"
	if call.accepted != {} do return "accepted"
	if call.result != {} do return "result"
	return ""
}

@(private)
link_compare :: proc(reference: ^Link_Reference, read: ^Link_Read) -> Link_Finding {
	if read.err != .None do return .Malformed
	number := read.value.sequence != reference.next
	other := link_call_difference(reference, &read.value) != ""
	if number && other do return .Both
	if number do return .Number
	if other do return .Other
	return .Exact
}

@(private)
link_targets_difference :: proc(targets: []Link_Target) -> (int, string) {
	if len(targets) != len(LINK_TARGETS) do return min(len(targets), len(LINK_TARGETS)), "count"
	expected := LINK_TARGETS
	for got, i in targets {
		want := expected[i]
		if got.index != want.index do return i, "index"
		if got.site != want.site do return i, "site"
		if got.audit.pc != want.audit.pc do return i, "audit.pc"
		if got.audit.lane != want.audit.lane do return i, "audit.lane"
		if got.audit.number != want.audit.number do return i, "audit.number"
		if got.audit.carry != want.audit.carry do return i, "audit.carry"
		if got.audit.scope != want.audit.scope do return i, "audit.scope"
		if got.cursor.pc != want.cursor.pc do return i, "cursor.pc"
		if got.cursor.lane != want.cursor.lane do return i, "cursor.lane"
		if got.cursor.number != want.cursor.number do return i, "cursor.number"
		if got.cursor.carry != want.cursor.carry do return i, "cursor.carry"
		if got.cursor.scope != want.cursor.scope do return i, "cursor.scope"
		if got.edge.offer != want.edge.offer do return i, "edge.offer"
		if got.edge.sample != want.edge.sample do return i, "edge.sample"
		if got.edge.disposition != want.edge.disposition do return i, "edge.disposition"
		if got.edge.output != want.edge.output do return i, "edge.output"
		if got.edge.effect != want.edge.effect do return i, "edge.effect"
		if got.edge.next != want.edge.next do return i, "edge.next"
	}
	return -1, ""
}

// Called only for well-shaped inputs. The expected decoded fields are
// prescribed separately from the wire builder and the real decoder.
@(private)
link_fixture_difference :: proc(kind: Link_Case, reference: ^Link_Reference, wire: ^Link_Wire,
                                read: ^Link_Read) -> (Link_Finding, string) {
	want := link_reference()
	if reference.channel != want.channel do return .Invalid, "reference.channel"
	if reference.child != want.child do return .Invalid, "reference.child"
	if reference.next != want.next do return .Invalid, "reference.next"
	if reference.step != want.step do return .Invalid, "reference.step"
	if reference.grant.deadline >= LINK_OVERALL do return .Invalid, "reference.deadline < overall"
	if field := link_grant_difference(&want.grant, &reference.grant); field != "" do return .Invalid, field

	canonical, input_error := link_input(kind)
	if input_error != .None do return .Invalid, "case"
	if wire.bytes != canonical.bytes do return .Invalid, "input.bytes"

	finding := link_compare(reference, read)
	if kind == .Zero || kind == .Over {
		if read^ != (Link_Read{err = .Record}) do return .Invalid, "rejected read"
		if finding != .Malformed do return .Invalid, "finding"
		return finding, ""
	}

	if read.err != .None do return .Invalid, "decode.error"
	if !read.attempted_encode do return .Invalid, "attempted_encode"
	if read.measure_error != .None do return .Invalid, "measure.error"
	if read.measured != LINK_SIZE do return .Invalid, "measured"
	if read.write_error != .None do return .Invalid, "write.error"
	if read.written != LINK_SIZE do return .Invalid, "written"
	if read.encoded.size != LINK_SIZE do return .Invalid, "encoded.size"
	if read.encoded.bytes[317] != LINK_GUARD do return .Invalid, "encoded.canary"
	if string(read.encoded.bytes[:LINK_SIZE]) != string(wire.bytes[:LINK_SIZE]) do return .Invalid, "encoded.bytes"

	sequence: u32 = 1
	expected := Link_Finding.Exact
	switch kind {
	case .Gap:
		sequence, expected = 2, .Number
	case .Last:
		sequence, expected = 65536, .Number
	case .Other:
		want.channel[0], expected = 73, .Other
	case .Both:
		want.channel[0], sequence, expected = 73, 2, .Both
	case .First, .Invalid, .Zero, .Over:
	}
	if read.value.sequence != sequence do return .Invalid, "sequence"
	if field := link_call_difference(&want, &read.value); field != "" do return .Invalid, field
	if finding != expected do return .Invalid, "finding"
	return finding, ""
}

@(private)
link_inventory :: proc(targets: []Link_Target, kind: Link_Case, reference: ^Link_Reference,
                       wire: ^Link_Wire, read: ^Link_Read) -> (Link_Report, dd.Error) {
	if kind < .First || kind > .Over || reference == nil || wire == nil || read == nil ||
	   len(targets) != len(LINK_TARGETS) {
		return {}, .Invalid
	}
	if wire.size > len(wire.bytes) do return {}, .Bounds
	if wire.size != LINK_SIZE do return {}, .Invalid
	if _, field := link_targets_difference(targets); field != "" do return {}, .Record
	finding, field := link_fixture_difference(kind, reference, wire, read)
	if field != "" do return {}, .Record
	// Only the Gap payload is proposed for row 10. Its decoded header and body
	// establish no send, sender, live expected number, storage or emission.
	return {finding, kind == .Gap, LINK_ALL_SITES_MISSING, false}, .None
}

@(private)
link_report_difference :: proc(report: Link_Report, finding: Link_Finding, codec_fields: bool) -> string {
	if report.finding != finding do return "finding"
	if report.codec_fields != codec_fields do return "codec_fields"
	if report.missing_sites != 0x1fff do return "missing_sites"
	if report.accepted do return "accepted"
	return ""
}

@(test)
approval_link_consume_cases :: proc(t: ^testing.T) {
	reference := link_reference()
	targets := LINK_TARGETS
	cases := [?]struct {kind: Link_Case, finding: Link_Finding, sequence: u32}{
		{.First, .Exact, 1}, {.Gap, .Number, 2}, {.Other, .Other, 1}, {.Both, .Both, 2},
		{.Zero, .Malformed, 0}, {.Last, .Number, 65536}, {.Over, .Malformed, 0},
	}
	for test in cases {
		wire, input_error := link_input(test.kind)
		if !testing.expect_value(t, input_error, .None) do return
		read := link_read(string(wire.bytes[:wire.size]))
		report, err := link_inventory(targets[:], test.kind, &reference, &wire, &read)
		_, field := link_fixture_difference(test.kind, &reference, &wire, &read)
		testing.expectf(t, err == .None, "%v inventory: %v at %s", test.kind, err, field)
		field = link_report_difference(report, test.finding, test.kind == .Gap)
		testing.expectf(t, field == "", "%v report: %s", test.kind, field)
		if test.finding != .Malformed {
			testing.expect_value(t, read.value.sequence, test.sequence)
		}
		if test.kind == .Both {
			testing.expect(t, read.value.sequence != reference.next)
			testing.expect(t, link_call_difference(&reference, &read.value) != "")
		}
	}
	invalid, err := link_input(.Invalid)
	testing.expect_value(t, invalid, Link_Wire{})
	testing.expect_value(t, err, .Invalid)
}

@(private)
link_expect_malformed :: proc(t: ^testing.T, label: string, input: string) {
	read := link_read(input)
	testing.expectf(t, read == (Link_Read{err = .Record}), "%s (%d bytes): want empty Record", label, len(input))
}

@(test)
approval_link_consume_wire_controls :: proc(t: ^testing.T) {
	reference := link_reference()
	wire, err := link_input(.First)
	if !testing.expect_value(t, err, .None) do return
	for cut in 0..<wire.size do link_expect_malformed(t, "proper prefix", string(wire.bytes[:cut]))
	wire.bytes[317] = 0xa5
	link_expect_malformed(t, "trailing byte", string(wire.bytes[:]))
	wire.bytes[317] = 0

	for at in 0..<8 {
		saved := wire.bytes[at]
		wire.bytes[at] = 'X'
		link_expect_malformed(t, "magic", string(wire.bytes[:wire.size]))
		wire.bytes[at] = saved
	}
	malformed := [?]struct {label: string, at: int, value: u8}{
		{"reply direction", 8, 133},
		{"nonce/body disagreement", 41, 22},
		{"effect out of range", 61, 255},
		{"reserved network bit", 308, 0x9f},
	}
	for fault in malformed {
		saved := wire.bytes[fault.at]
		wire.bytes[fault.at] = fault.value
		link_expect_malformed(t, fault.label, string(wire.bytes[:wire.size]))
		wire.bytes[fault.at] = saved
	}

	// Bit 5 in the grant alone and effect 2 both have valid wire encodings.
	unequal := [?]struct {field: string, at: int, value: u8}{
		{"grant.network", 308, 0x3f},
		{"effect", 61, 2},
	}
	for fault in unequal {
		saved := wire.bytes[fault.at]
		wire.bytes[fault.at] = fault.value
		read := link_read(string(wire.bytes[:wire.size]))
		testing.expect_value(t, read.err, .None)
		testing.expect_value(t, link_compare(&reference, &read), .Other)
		testing.expect_value(t, link_call_difference(&reference, &read.value), fault.field)
		testing.expect_value(t, read.write_error, .None)
		testing.expect_value(t, read.written, LINK_SIZE)
		testing.expect_value(t, string(read.encoded.bytes[:LINK_SIZE]), string(wire.bytes[:wire.size]))
		testing.expect_value(t, read.encoded.bytes[317], LINK_GUARD)
		wire.bytes[fault.at] = saved
	}
	// Changing both nonce copies preserves codec grammar, but changes the claim.
	wire.bytes[41], wire.bytes[96] = 22, 22
	read := link_read(string(wire.bytes[:wire.size]))
	testing.expect_value(t, read.err, .None)
	testing.expect_value(t, link_compare(&reference, &read), .Other)
	testing.expect_value(t, link_call_difference(&reference, &read.value), "nonce")
}

@(test)
approval_link_consume_encode_controls :: proc(t: ^testing.T) {
	wire, err := link_input(.First)
	if !testing.expect_value(t, err, .None) do return
	value, read_error := approval_profile2_decode(Approval_Call, string(wire.bytes[:wire.size]))
	if !testing.expect_value(t, read_error, .None) do return

	output: [318]u8
	for &byte in output do byte = 0xff
	canary := output
	written, write_error := approval_profile2_encode(output[:LINK_SIZE-1], value)
	testing.expect_value(t, written, 0)
	testing.expect_value(t, write_error, .Bounds)
	testing.expect_value(t, output, canary)

	// Consume has no dispatch bytes. A nonempty dispatch is an in-memory
	// encoding refusal, separate from the decoder's trailing-byte refusal.
	for field in LINK_INACTIVE_FIELDS {
		invalid := value
		link_mutate_inactive(&invalid, field)
		measured, measure_error := approval_profile2_encode(nil, invalid)
		written, write_error = approval_profile2_encode(output[:], invalid)
		testing.expectf(t, measured == 0 && measure_error == .Record, "%s measure", field)
		testing.expectf(t, written == 0 && write_error == .Record, "%s write", field)
		testing.expect_value(t, output, canary)
	}
}

@(private)
link_mutate_grant :: proc(grant: ^Engine_Grant, field: string) {
	switch field {
	case "grant.operation": grant.operation = .Verify
	case "grant.namespace": grant.namespace = .Fixture
	case "grant.caller": grant.caller[15] = 1
	case "grant.run": grant.run[15] = 1
	case "grant.nonce": grant.nonce[15] = 1
	case "grant.attempt": grant.attempt[15] = 1
	case "grant.review": grant.review[15] = 1
	case "grant.request": grant.request[31] = 1 if grant.request[31] == 0 else 0
	case "grant.policy": grant.policy[31] = 1 if grant.policy[31] == 0 else 0
	case "grant.manifest": grant.manifest[31] = 1
	case "grant.workspace.device": grant.workspace.device += 1
	case "grant.workspace.inode": grant.workspace.inode += 1
	case "grant.metadata_owner.device": grant.metadata_owner.device += 1
	case "grant.metadata_owner.inode": grant.metadata_owner.inode += 1
	case "grant.parent.device": grant.parent.device += 1
	case "grant.parent.inode": grant.parent.inode += 1
	case "grant.destination.parent.device": grant.destination.parent.device = 1
	case "grant.destination.parent.inode": grant.destination.parent.inode = 1
	case "grant.destination.leaf": grant.destination.leaf = "changed"
	case "grant.network": grant.network += {.Validate}
	case "grant.deadline": grant.deadline += 1
	}
}

@(private)
LINK_INACTIVE_FIELDS :: [?]string{"produced", "verified", "approval", "dispatch", "accepted", "result"}

@(private)
link_mutate_inactive :: proc(call: ^Approval_Call, field: string) {
	switch field {
	case "produced": call.produced.record.grant.attempt[15] = 1
	case "verified": call.verified.record.grant.attempt[15] = 1
	case "approval": call.approval.decision[15] = 1
	case "dispatch": call.dispatch.invocation[15] = 1
	case "accepted": call.accepted.dispatch.invocation[15] = 1
	case "result": call.result.moved.record.grant.attempt[15] = 1
	}
}

@(test)
approval_link_consume_comparison_controls :: proc(t: ^testing.T) {
	reference := link_reference()
	wire, err := link_input(.First)
	if !testing.expect_value(t, err, .None) do return
	read := link_read(string(wire.bytes[:wire.size]))
	if !testing.expect_value(t, read.err, .None) do return

	// These perturb decoded operands directly. Invalid in-memory values do
	// not assert any corresponding Consume bytes exist.
	headers := [?]string{"opcode", "channel", "child", "nonce", "effect", "sequence"}
	for field in headers {
		ref, got := reference, read
		expected := Link_Finding.Other
		switch field {
		case "opcode": got.value.opcode = .Current
		case "channel": got.value.channel[15] = 1
		case "child": got.value.child[15] = 1
		case "nonce": got.value.nonce[15] = 1
		case "effect": got.value.effect = .Build_Argv
		case "sequence":
			got.value.sequence, expected = 2, .Number
		}
		testing.expectf(t, link_compare(&ref, &got) == expected, "decoded %s", field)
		// The reference has no opcode slot, and its nonce comes from G.
		switch field {
		case "opcode": continue
		case "channel": ref.channel[15] = 1
		case "child": ref.child[15] = 1
		case "nonce": ref.grant.nonce[15] = 1
		case "effect": ref.step = .Build_Argv
		case "sequence": ref.next = 2
		}
		testing.expectf(t, link_compare(&ref, &read) == expected, "reference %s", field)
	}
	for field in LINK_INACTIVE_FIELDS {
		got := read
		link_mutate_inactive(&got.value, field)
		testing.expect_value(t, link_call_difference(&reference, &got.value), field)
		testing.expect_value(t, link_compare(&reference, &got), .Other)
	}
	grant_fields := [?]string{
		"grant.operation", "grant.namespace", "grant.caller", "grant.run", "grant.nonce",
		"grant.attempt", "grant.review", "grant.request", "grant.policy", "grant.manifest",
		"grant.workspace.device", "grant.workspace.inode", "grant.metadata_owner.device",
		"grant.metadata_owner.inode", "grant.parent.device", "grant.parent.inode",
		"grant.destination.parent.device", "grant.destination.parent.inode", "grant.destination.leaf",
		"grant.network", "grant.deadline",
	}
	for field in grant_fields {
		ref, got := reference, read
		link_mutate_grant(&ref.grant, field)
		testing.expect_value(t, link_grant_difference(&reference.grant, &ref.grant), field)
		testing.expect_value(t, link_compare(&ref, &read), .Other)
		link_mutate_grant(&got.value.grant, field)
		testing.expect_value(t, link_call_difference(&reference, &got.value), field)
		testing.expect_value(t, link_compare(&reference, &got), .Other)
		if field == "grant.nonce" do got.value.nonce = got.value.grant.nonce
		testing.expect_value(t, link_compare(&ref, &got), .Exact)
		// Equality alone cannot substitute both operands for the pinned values.
		targets := LINK_TARGETS
		report, inventory_error := link_inventory(targets[:], .First, &ref, &wire, &got)
		testing.expectf(t, inventory_error == .Record && report == (Link_Report{}), "equal substitution %s", field)
		_, difference := link_fixture_difference(.First, &ref, &wire, &got)
		testing.expect_value(t, difference, field)
	}

	// A valid byte substitution with a matching reference and real decoded
	// result is still a different fixture from the prescribed First.
	reference.channel[0], wire.bytes[9] = 73, 73
	other := link_read(string(wire.bytes[:wire.size]))
	testing.expect_value(t, link_compare(&reference, &other), .Exact)
	_, field := link_fixture_difference(.First, &reference, &wire, &other)
	testing.expect_value(t, field, "reference.channel")
	reference.channel[0] = 71
	_, field = link_fixture_difference(.First, &reference, &wire, &other)
	testing.expect_value(t, field, "input.bytes")
}

@(private)
link_expect_target_failure :: proc(t: ^testing.T, targets: []Link_Target, want_index: int, want_field: string,
                                  reference: ^Link_Reference, wire: ^Link_Wire, read: ^Link_Read,
                                  want_error: dd.Error = .Record) {
	index, field := link_targets_difference(targets)
	testing.expectf(t, index == want_index && field == want_field,
	                "step %d %s: first difference was step %d %s", want_index, want_field, index, field)
	report, err := link_inventory(targets, .Gap, reference, wire, read)
	testing.expectf(t, err == want_error && report == (Link_Report{}),
	                "step %d %s: expected empty %v, got %v %v", want_index, want_field, want_error, report, err)
}

@(test)
approval_link_consume_inventory_controls :: proc(t: ^testing.T) {
	reference := link_reference()
	wire, input_error := link_input(.Gap)
	if !testing.expect_value(t, input_error, .None) do return
	read := link_read(string(wire.bytes[:wire.size]))
	targets := LINK_TARGETS
	for i in 0..<len(targets) {
		row := &targets[i]
		row.index += 1
		link_expect_target_failure(t, targets[:], i, "index", &reference, &wire, &read)
		row.index -= 1
		saved := row.site
		row.site = .Invalid
		link_expect_target_failure(t, targets[:], i, "site", &reference, &wire, &read)
		row.site = saved

		fields := [?]struct {name: string, scalar: ^u32}{
			{"audit.pc", &row.audit.pc}, {"audit.lane", &row.audit.lane}, {"audit.number", &row.audit.number},
			{"audit.carry", &row.audit.carry}, {"audit.scope", &row.audit.scope},
			{"cursor.pc", &row.cursor.pc}, {"cursor.lane", &row.cursor.lane}, {"cursor.number", &row.cursor.number},
			{"cursor.carry", &row.cursor.carry}, {"cursor.scope", &row.cursor.scope},
			{"edge.offer", &row.edge.offer}, {"edge.sample", &row.edge.sample},
			{"edge.disposition", &row.edge.disposition}, {"edge.output", &row.edge.output},
			{"edge.effect", &row.edge.effect}, {"edge.next", &row.edge.next},
		}
		for field in fields {
			field.scalar^ += 1
			link_expect_target_failure(t, targets[:], i, field.name, &reference, &wire, &read)
			field.scalar^ -= 1
		}
	}
	link_expect_target_failure(t, targets[:12], 12, "count", &reference, &wire, &read, .Invalid)
	targets[11] = targets[10]
	link_expect_target_failure(t, targets[:], 11, "index", &reference, &wire, &read)
	targets = LINK_TARGETS
	targets[3], targets[6] = targets[6], targets[3]
	link_expect_target_failure(t, targets[:], 3, "index", &reference, &wire, &read)
	targets = LINK_TARGETS
	// Copy selector only: negativeReply + presented replaces negativeReply + reference.
	targets[11].edge.output = 38
	link_expect_target_failure(t, targets[:], 11, "edge.output", &reference, &wire, &read)
	targets = LINK_TARGETS
	targets[11].edge.next = 12
	link_expect_target_failure(t, targets[:], 11, "edge.next", &reference, &wire, &read)
	targets = LINK_TARGETS

	report, err := link_inventory(targets[:], .Gap, &reference, &wire, &read)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, link_report_difference(report, .Number, true), "")
	tampered := report
	tampered.missing_sites &= ~(u16(1) << 11)
	testing.expect_value(t, link_report_difference(tampered, .Number, true), "missing_sites")
	tampered = report
	tampered.accepted = true
	testing.expect_value(t, link_report_difference(tampered, .Number, true), "accepted")

	bad_read := read
	bad_read.encoded.bytes[317] = 0
	report, err = link_inventory(targets[:], .Gap, &reference, &wire, &bad_read)
	testing.expect_value(t, report, Link_Report{})
	testing.expect_value(t, err, .Record)
	_, field := link_fixture_difference(.Gap, &reference, &wire, &bad_read)
	testing.expect_value(t, field, "encoded.canary")

	report, err = link_inventory(targets[:], .Invalid, &reference, &wire, &read)
	testing.expect_value(t, report, Link_Report{})
	testing.expect_value(t, err, .Invalid)
	wire.size = 316
	report, err = link_inventory(targets[:], .Gap, &reference, &wire, &read)
	testing.expect_value(t, report, Link_Report{})
	testing.expect_value(t, err, .Invalid)
	wire.size = len(wire.bytes) + 1
	report, err = link_inventory(targets[:], .Gap, &reference, &wire, &read)
	testing.expect_value(t, report, Link_Report{})
	testing.expect_value(t, err, .Bounds)
}
