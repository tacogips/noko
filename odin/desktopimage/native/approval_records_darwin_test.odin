#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:strings"
import "core:testing"

@(test)
approval_records_projection_binds_external_pins_and_stage :: proc(t: ^testing.T) {
	for vector, i in ([?]string{approval_vector_open_produce, approval_vector_open_verify, approval_vector_open_handoff}) {
		o, opened := approval_decode(Approval_Open, transmute([]u8)vector)
		testing.expect_value(t, opened, .None)
		if opened != .None do continue
		r, read := approval_decode(Approval_Request, transmute([]u8)string(approval_vector_request))
		testing.expect_value(t, read, .None)
		if read != .None do continue
		tree: dd.Digest
		copy(tree[:], transmute([]u8)string(approval_vector_tree))
		testing.expect_value(t, r.stage.tree_digest, tree)
		testing.expect(t, r.bundle.digest != tree)
		testing.expect_value(t, r.stage.build_digest, dd.Digest{0 = 51})
		g := o.grant
		command := di.Image_Command{
			verb = di.Image_Command_Verb(i+2),
			request = di.Command_Request_Digest(g.request),
			manifest = di.Command_Manifest_Digest(g.manifest),
		}
		if i == 0 do command.build, command.bundle = r.build, r.bundle
		out, err := approval_project(&o, g.request, g.policy, &r.stage, command, .Read_Authority)
		testing.expect_value(t, err, .None)
		if err != .None do continue
		testing.expect_value(t, out.authority.request.stage_tree, tree)
		testing.expect_value(t, out.authority.request.bundle, r.bundle)
		testing.expect_value(t, out.authority.request.namespace, .Release)
		testing.expect_value(t, out.authority.policy.digest, g.policy)
		testing.expect_value(t, out.policy.signing.policy_digest, g.policy)
		testing.expect_value(t, out.authority.policy.identifiers[.CLI], out.policy.cli_id)
		testing.expect_value(t, out.authority.policy.identifiers[.Storage], out.policy.storage_id)
		testing.expect_value(t, out.policy.signing.team, "ABCDEFGHIJ")
		testing.expect_value(t, out.policy.tools[.Notarytool].path, "/developer/bin/notarytool")
		testing.expect_value(t, out.policy.timeout[.Hdiutil], u64(1_000_000_005))
		source, source_error := approval_source_expected(&out)
		if i == 0 {
			testing.expect_value(t, source_error, .None)
			testing.expect_value(t, source.build, r.build)
			testing.expect_value(t, source.bundle, r.bundle)
			testing.expect_value(t, source.tree, tree)
			testing.expect_value(t, source.source_digest, r.source_snapshot)
			testing.expect_value(t, source.dependencies, r.dependencies)
			args := source.arguments[.CLI]
			if len(args) == 4 do testing.expect_value(t, args[3], "-define:NOKO_VERSION=1.2.3")
			testing.expect_value(t, len(args), 4)
		} else {
			testing.expect_value(t, source_error, .Authority)
		}

		bad_stage := r.stage
		bad_stage.members[4].digest[0] ~= 1
		_, err = approval_project(&o, g.request, g.policy, &bad_stage, command, .Read_Authority)
		testing.expect_value(t, err, .Pin)
		_, err = approval_project(&o, g.request, g.policy, &r.stage, command, .Denied)
		testing.expect_value(t, err, .Authority)
		_, err = approval_project(&o, g.request, dd.Digest{0 = 1}, &r.stage, command, .Read_Authority)
		testing.expect_value(t, err, .Pin)
		_, err = approval_project(&o, dd.Digest{0 = 1}, g.policy, &r.stage, command, .Read_Authority)
		testing.expect_value(t, err, .Pin)
		bad_command := command
		if i == 0 {
			bad_command.bundle.digest = tree
		} else {
			bad_command.manifest = di.Command_Manifest_Digest(tree)
		}
		_, err = approval_project(&o, g.request, g.policy, &r.stage, bad_command, .Read_Authority)
		testing.expect_value(t, err, .Pin)
	}
}

@(test)
approval_records_reject_policy_substitution_even_with_matching_imported_pins :: proc(t: ^testing.T) {
	o, eo := approval_decode(Approval_Open, transmute([]u8)string(approval_vector_open_produce))
	r, er := approval_decode(Approval_Request, transmute([]u8)string(approval_vector_request))
	p, ep := approval_decode(Approval_Policy, transmute([]u8)string(approval_vector_policy))
	testing.expect(t, eo == .None && er == .None && ep == .None)
	if eo != .None || er != .None || ep != .None do return
	installed := o.grant.policy
	p.signer = "Developer ID Application: Foreign fixture"
	policy: [2048]u8
	pn, err := approval_encode(policy[:], p)
	testing.expect_value(t, err, .None)
	if err != .None do return
	o.policy_bytes = policy[:pn]
	_, err = approval_encode(nil, o)
	testing.expect_value(t, err, .Record)

	// A foreign record can be internally consistent. Its hash still cannot
	// replace the independently installed policy pin.
	r.policy = dd.digest_bytes(o.policy_bytes)
	request: [4096]u8
	rn, written := approval_encode(request[:], r)
	testing.expect_value(t, written, .None)
	if written != .None do return
	o.request_bytes, o.grant.policy = request[:rn], r.policy
	o.grant.request = dd.digest_bytes(o.request_bytes)
	_, err = approval_encode(nil, o)
	testing.expect_value(t, err, .None)
	cmd := di.Image_Command{.Produce, r.build, r.bundle, di.Command_Request_Digest(o.grant.request), {}}
	out, denied := approval_project(&o, o.grant.request, installed, &r.stage, cmd, .Read_Authority)
	testing.expect_value(t, denied, .Pin)
	testing.expect_value(t, out.grant, Engine_Grant{})
}

@(test)
approval_records_request_bounds_roles_tree_and_fixture :: proc(t: ^testing.T) {
	r, err := approval_decode(Approval_Request, transmute([]u8)string(approval_vector_request))
	testing.expect_value(t, err, .None)
	if err != .None do return
	word: [1030]u8
	for &c in word do c = 'a'
	for boundary in ([?]struct{role: dd.Role, index, limit: int}{
		{.App, 0, 1024}, {.App, 2, 1029}, {.CLI, 3, 152},
	}) {
		v := r
		v.arguments[boundary.role].words[boundary.index] = string(word[:boundary.limit])
		_, exact := approval_encode(nil, v)
		testing.expect_value(t, exact, .None)
		v.arguments[boundary.role].words[boundary.index] = string(word[:boundary.limit+1])
		_, over := approval_encode(nil, v)
		testing.expect_value(t, over, .Record)
	}
	v := r
	v.arguments[.App].count = IMAGE_APPROVAL_ARG_MAX
	for &arg in v.arguments[.App].words[3:] do arg = "x"
	_, exact := approval_encode(nil, v)
	testing.expect_value(t, exact, .None)
	v.arguments[.App].count += 1
	_, err = approval_encode(nil, v)
	testing.expect_value(t, err, .Record)
	v = r
	v.stage.tree_digest = r.bundle.digest
	_, err = approval_encode(nil, v)
	testing.expect_value(t, err, .Record)
	v = r
	v.stage.members[3].role, v.stage.members[4].role = .App, .CLI
	v.stage.tree_digest = approval_stage_tree(&v.stage)
	_, err = approval_encode(nil, v)
	testing.expect_value(t, err, .Record)
	v = r
	v.stage.members[0].role = .CLI
	v.stage.tree_digest = approval_stage_tree(&v.stage)
	_, err = approval_encode(nil, v)
	testing.expect_value(t, err, .Record)
	v = r
	v.namespace = .Fixture
	_, err = approval_encode(nil, v)
	testing.expect_value(t, err, .Record)
	v = r
	v.policy = {}
	_, err = approval_encode(nil, v)
	testing.expect_value(t, err, .Record)
	v = r
	v.source.path = "/source/../alias"
	_, err = approval_encode(nil, v)
	testing.expect_value(t, err, .Record)
	v = r
	v.arguments[.App].words[0] = "\xff"
	_, err = approval_encode(nil, v)
	testing.expect_value(t, err, .Record)
	v.arguments[.App].words[0] = "a\x00b"
	_, err = approval_encode(nil, v)
	testing.expect_value(t, err, .Record)

	// Independent raw vector offsets for the first role and count.
	buf: [8192]u8
	copy(buf[:], transmute([]u8)string(approval_vector_request))
	word_at := strings.index(approval_vector_request, "/tools/odin")
	testing.expect(t, word_at >= 9)
	if word_at < 9 do return
	role_at := word_at - 9
	buf[role_at] = 1
	_, err = approval_decode(Approval_Request, buf[:len(approval_vector_request)])
	testing.expect_value(t, err, .Record)
	buf[role_at] = 0
	for &byte in buf[role_at+1:role_at+5] do byte = 255
	_, err = approval_decode(Approval_Request, buf[:len(approval_vector_request)])
	testing.expect_value(t, err, .Record)

	// Restore the positive vector and replace only its fixed-width Soko revision.
	copy(buf[:], transmute([]u8)string(approval_vector_request))
	soko := buf[468:508]
	if !testing.expect_value(t, string(soko), r.soko_revision) do return
	copy(soko, "2596ef557673c1391ce557dfe8f5ee01d1c991be")
	_, err = approval_decode(Approval_Request, buf[:len(approval_vector_request)])
	testing.expect_value(t, err, .Record)
}

@(test)
approval_records_caps_and_closed_policy :: proc(t: ^testing.T) {
	bytes, alloc := make([]u8, IMAGE_APPROVAL_PAYLOAD_MAX+1, context.allocator)
	testing.expect(t, alloc == nil)
	if alloc != nil do return
	defer delete(bytes, context.allocator)
	_, req := approval_decode(Approval_Request, bytes[:IMAGE_APPROVAL_REQUEST_MAX])
	_, req_over := approval_decode(Approval_Request, bytes[:IMAGE_APPROVAL_REQUEST_MAX+1])
	_, policy := approval_decode(Approval_Policy, bytes[:IMAGE_APPROVAL_POLICY_MAX])
	_, policy_over := approval_decode(Approval_Policy, bytes[:IMAGE_APPROVAL_POLICY_MAX+1])
	_, open := approval_decode(Approval_Open, bytes[:IMAGE_APPROVAL_PAYLOAD_MAX])
	_, open_over := approval_decode(Approval_Open, bytes[:])
	testing.expect(t, req == .Record && req_over == .Bounds && policy == .Record && policy_over == .Bounds &&
	                  open == .Record && open_over == .Bounds)
	r, re := approval_decode(Approval_Request, transmute([]u8)string(approval_vector_request))
	p, pe := approval_decode(Approval_Policy, transmute([]u8)string(approval_vector_policy))
	testing.expect(t, re == .None && pe == .None)
	if re != .None || pe != .None do return
	copy(bytes[:], transmute([]u8)r.signing_text)
	bytes[len(r.signing_text)] = '#'
	for &b in bytes[len(r.signing_text)+1:IMAGE_APPROVAL_POLICY_MAX+1] do b = 'a'
	r.signing_text = string(bytes[:IMAGE_APPROVAL_POLICY_MAX])
	_, exact := approval_encode(nil, r)
	testing.expect_value(t, exact, .None)
	r.signing_text = string(bytes[:IMAGE_APPROVAL_POLICY_MAX+1])
	_, err := approval_encode(nil, r)
	testing.expect_value(t, err, .Record)
	p.app_layout = {.Attribute, "", "com.fixture_ticket"}
	_, err = approval_encode(nil, p)
	testing.expect_value(t, err, .None)
	p.app_layout.attribute_path = "Contents/../Contents"
	_, err = approval_encode(nil, p)
	testing.expect_value(t, err, .Record)
	p.app_layout = {.Separate_File, "", "com.fixture_ticket"}
	_, err = approval_encode(nil, p)
	testing.expect_value(t, err, .Record)
	p.app_layout = {.Separate_File, "", ""}
	p.tools[.Stapler].path = p.tools[.Notarytool].path
	_, err = approval_encode(nil, p)
	testing.expect_value(t, err, .Record)
}

@(test)
approval_records_refuse_mixed_grants_stamps_and_repeated_evidence :: proc(t: ^testing.T) {
	m, err := approval_decode(Approval_Moved, transmute([]u8)string(approval_vector_moved))
	testing.expect_value(t, err, .None)
	if err != .None do return
	for fault in 0..<18 {
		bad := m
		v, p := &bad.record.verified, &bad.record.verified.produced
		switch fault {
		case 0: v.grant.run[0] ~= 1
		case 1: p.grant.attempt[0] ~= 1
		case 2: v.grant.request[0] ~= 1
		case 3: v.grant.policy[0] ~= 1
		case 4: bad.record.grant.nonce = p.grant.nonce
		case 5: v.grant.manifest[0] ~= 1
		case 6: p.grant.namespace = .Fixture
		case 7: v.set.image.id.inode += 1
		case 8: bad.record.approval.reviewer = p.grant.caller
		case 9: bad.record.approval.verification = p.grant.nonce
		case 10: bad.record.approval.binding.destination.leaf = "different"
		case 11: bad.record.set.image.id = v.set.image.id
		case 12: bad.record.set.image.digest[0] ~= 1
		case 13: bad.produced_stamps[1] = bad.stamps[1]
		case 14: bad.stamps[0] = {tag = 2}
		case 15: p.submissions.app.request[0] ~= 1
		case 16: p.receipts[1].reply.verdict = .Denied
		case 17: p.receipts[1].invocation = p.receipts[0].invocation
		}
		_, denied := approval_encode(nil, bad)
		testing.expectf(t, denied == .Record, "mixed evidence accepted at control %v", fault)
	}
	// Change the embedded Produce nonce to the Handoff nonce on the wire.
	buf: [4096]u8
	copy(buf[:], transmute([]u8)string(approval_vector_moved))
	nonce := len(approval_vector_handoff_grant) + len(approval_vector_verify_grant) + 34
	buf[nonce] = 23
	out, refused := approval_decode(Approval_Moved, buf[:len(approval_vector_moved)])
	testing.expect_value(t, refused, .Record)
	testing.expect_value(t, out, Approval_Moved{})
}
