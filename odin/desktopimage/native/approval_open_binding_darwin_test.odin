#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:strings"
import "core:testing"

@(private = "file")
open2_request_hex :: "bc7b98a3b651aaf20225819c2a1b6cf823a65953d45b711c514dd485029a2b15"
@(private = "file")
open2_manifest_hex :: "3c00000000000000000000000000000000000000000000000000000000000000"
@(private = "file")
open2_build_hex :: "0f000000000000000000000000000000:" +
	"3300000000000000000000000000000000000000000000000000000000000000"
@(private = "file")
open2_bundle_hex :: "10000000000000000000000000000000:" +
	"3400000000000000000000000000000000000000000000000000000000000000"
@(private = "file")
open2_executable :: "/fixture/bin/noko-desktop-image"
@(private = "file")
open2_argv_at :: 9 + 2 * 16
@(private = "file")
open2_frame_capacity :: len(approval_vector_open_handoff) + 1

#assert(len(open2_build_hex) == 97 && len(open2_bundle_hex) == 97)
#assert(len(open2_request_hex) == 64 && len(open2_manifest_hex) == 64)
#assert(open2_argv_at + 32 == len(approval_vector_envelope))
#assert(len(approval_vector_open_produce) < open2_frame_capacity)
#assert(len(approval_vector_open_verify) < open2_frame_capacity)

@(private = "file")
Open2_Fixture :: struct {
	argv: [8]string,
	original: Open_Original,
	buffer: [open2_frame_capacity]u8,
	size: int,
}

// Synthetic stage observations retained separately from the presented R.
@(private = "file")
open2_inspected_stage :: proc() -> dd.Bundle {
	stage := dd.Bundle{
		build_digest = {0 = 0x33},
		version = "1.2.3",
		build_number = 10,
		members = {
			{"Contents", .Directory, .App, 0o755, 0, {}},
			{"Contents/Info.plist", .Plist, .App, 0o644, 0xb, {0 = 0x28}},
			{"Contents/MacOS", .Directory, .App, 0o755, 0, {}},
			{"Contents/MacOS/noko", .Executable, .CLI, 0o755, 0x17, {0 = 0x29}},
			{"Contents/MacOS/noko-app", .Executable, .App, 0o755, 0x18, {0 = 0x2a}},
			{"Contents/MacOS/noko-storage", .Executable, .Storage, 0o755, 0x19, {0 = 0x2b}},
			{"Contents/Resources", .Directory, .App, 0o755, 0, {}},
			{"Contents/Resources/NokoAppIcon.icns", .Icon, .App, 0o644, 0xc, {0 = 0x2c}},
		},
	}
	copy(stage.tree_digest[:], transmute([]u8)string(approval_vector_tree))
	return stage
}

@(private = "file")
open2_fixture :: proc(t: ^testing.T, f: ^Open2_Fixture, op: Engine_Operation) -> bool {
	// The original comes from the separate retained records and launch
	// literals. Only the candidate comes from the Open vectors.
	grant_bytes, vector, digest: string
	argc: int
	switch op {
	case .Produce:
		grant_bytes, vector = approval_vector_grant, approval_vector_open_produce
		f.argv = {open2_executable, "produce", "--build", open2_build_hex,
		          "--bundle", open2_bundle_hex, "--request", open2_request_hex}
		argc = 8
		digest = "\xd6\x15\xe9\x22\x47\x24\xae\xc7\x1e\xff\x29\xe4\x29\x80\xb4\x46\x7a\xd8\x16\xc1\x9e\x05\x63\x44\xbe\x85\xd1\xc9\x69\x5d\xbd\xd6"
	case .Verify:
		grant_bytes, vector = approval_vector_verify_grant, approval_vector_open_verify
		f.argv = {open2_executable, "verify", "--manifest", open2_manifest_hex, "--request", open2_request_hex, "", ""}
		argc = 6
		digest = "\x6f\xb8\x13\x68\x84\xfe\xea\xf4\x11\x88\x30\x10\xee\x3e\x66\xd0\xc4\x5d\x1a\xa8\xfe\xc7\xcc\x04\xd0\xf4\x02\x44\x18\x86\x38\x80"
	case .Handoff:
		grant_bytes, vector = approval_vector_handoff_grant, approval_vector_open_handoff
		f.argv = {open2_executable, "handoff", "--manifest", open2_manifest_hex, "--request", open2_request_hex, "", ""}
		argc = 6
		digest = "\xbb\x20\xe3\x14\x17\x20\x82\x31\x41\x53\x14\x8c\x9f\x4f\x2b\xf8\x57\xb0\xdf\xd7\x08\xf0\x6b\x4f\x5f\x26\xcc\x84\x13\x59\x7a\xb6"
	case .Invalid:
		return false
	}
	o := &f.original
	o.channel, o.child = dd.ID{0 = 'G'}, dd.ID{0 = 'H'}
	o.argv = f.argv[:argc]
	copy(o.argv_digest[:], transmute([]u8)digest)
	o.request_bytes, o.policy_bytes = approval_vector_request, approval_vector_policy
	policy_pin :: "\xd3\x74\x3b\xe5\xc4\xdc\xaa\xa2\xe7\xcd\xb3\xe4\x94\x1d\x1f\x6b\x92\x6f\x59\x09\x4e\x9a\x54\xcd\x78\x69\x78\xf2\x14\xab\x59\xe3"
	copy(o.policy_pin[:], transmute([]u8)string(policy_pin))
	grant, ge := approval_decode(Engine_Grant, transmute([]u8)grant_bytes)
	request, re := approval_decode(Approval_Request, transmute([]u8)o.request_bytes)
	grant_ok := testing.expect_value(t, ge, dd.Error.None)
	request_ok := testing.expect_value(t, re, dd.Error.None)
	if !grant_ok || !request_ok do return false
	o.grant, o.stage = grant, open2_inspected_stage()
	stage_ok := testing.expect_value(t, o.stage, request.stage)
	policy_ok := testing.expect_value(t, o.policy_pin, request.policy)
	if !stage_ok || !policy_ok do return false
	if op != .Produce {
		produced, pe := approval_decode(Approval_Produced, transmute([]u8)string(approval_vector_produced))
		if !testing.expect_value(t, pe, dd.Error.None) do return false
		o.produced = produced
	}
	if op == .Handoff {
		verified, ve := approval_decode(Approval_Verified, transmute([]u8)string(approval_vector_verified))
		approval, ae := approval_decode(Engine_Approval, transmute([]u8)string(approval_vector_approval))
		verify_ok := testing.expect_value(t, ve, dd.Error.None)
		approval_ok := testing.expect_value(t, ae, dd.Error.None)
		if !verify_ok || !approval_ok do return false
		o.verified, o.approval = verified, approval
	}

	f.size = len(vector)
	if !testing.expect(t, len(approval_vector_envelope) <= f.size && f.size < len(f.buffer)) do return false
	copy(f.buffer[:f.size], transmute([]u8)vector)
	copy(f.buffer[:8], transmute([]u8)string("NOKOIMA2"))
	copy(f.buffer[open2_argv_at:open2_argv_at+32], transmute([]u8)digest)

	actual := f.argv
	command, parsed := di.parse_image_command(actual[1:argc])
	if !testing.expect(t, parsed) do return false
	testing.expect_value(t, dd.Digest(command.request), o.grant.request)
	testing.expect_value(t, dd.Digest(command.manifest), o.grant.manifest)
	_, decoded := approval_profile2_decode(Approval_Profile2_Open, string(f.buffer[:f.size]))
	if !testing.expect_value(t, decoded, dd.Error.None) do return false
	_, projected := project_open2(string(f.buffer[:f.size]), actual[:argc], false, o)
	return testing.expect_value(t, projected, dd.Error.None)
}

@(private = "file")
open2_expect_error :: proc(t: ^testing.T, payload: string, actual: []string,
                           original: ^Open_Original, expected: dd.Error, dry_present := false,
                           loc := #caller_location) {
	projection, err := project_open2(payload, actual, dry_present, original)
	testing.expect_value(t, err, expected, loc = loc)
	testing.expect_value(t, projection, Approval_Projection{}, loc = loc)
}

@(test)
approval_open2_projects_all_arms_with_payload_borrows :: proc(t: ^testing.T) {
	for op in ([?]Engine_Operation{.Produce, .Verify, .Handoff}) {
		f: Open2_Fixture
		if !open2_fixture(t, &f, op) do continue
		before := f.buffer
		o := &f.original
		actual := f.argv
		payload := string(f.buffer[:f.size])
		projected, err := project_open2(payload, actual[:len(o.argv)], false, o)
		if !testing.expect_value(t, err, dd.Error.None) do continue
		testing.expect_value(t, projected.grant, o.grant)
		testing.expect_value(t, projected.stage, o.stage)
		testing.expect_value(t, projected.authority.request.request, o.grant.request)
		testing.expect_value(t, projected.authority.policy.digest, o.policy_pin)
		testing.expect_value(t, projected.policy.signing.policy_digest, o.policy_pin)
		testing.expect_value(t, projected.policy.signing.team, "ABCDEFGHIJ")
		testing.expect_value(t, projected.policy.identity_ref, "fixture.identity")
		testing.expect_value(t, projected.asset, "noko-app-1.2.3-darwin-arm64.dmg")

		asset_at := strings.index(payload, projected.asset)
		signer_at := strings.index(payload, projected.authority.policy.signer)
		if testing.expect(t, asset_at >= 0 && signer_at >= 0) {
			testing.expect(t, raw_data(projected.asset) == raw_data(payload[asset_at:]))
			testing.expect(t, raw_data(projected.authority.policy.signer) == raw_data(payload[signer_at:]))
		}
		source, source_error := approval_source_expected(&projected)
		if op == .Produce {
			testing.expect_value(t, source_error, .None)
			testing.expect_value(t, source.build, projected.authority.request.build)
			testing.expect_value(t, source.bundle, projected.authority.request.bundle)
			testing.expect_value(t, source.tree, o.stage.tree_digest)
			for role in dd.Role {
				args := source.arguments[role]
				retained := &projected._source_request.arguments[role]
				testing.expect_value(t, len(args), int(retained.count))
				testing.expect(t, raw_data(args) == &retained.words[0])
			}
		} else {
			testing.expect_value(t, source_error, .Authority)
			testing.expect_value(t, source.build, dd.Build_Pin{})
			testing.expect_value(t, source.bundle, dd.Bundle_Pin{})
			for args in source.arguments do testing.expect(t, args == nil)
		}
		testing.expect_value(t, f.buffer, before)
	}
}

@(test)
approval_open2_rejects_argv_and_dry_presence_before_reading_payload :: proc(t: ^testing.T) {
	for op in ([?]Engine_Operation{.Produce, .Verify, .Handoff}) {
		f: Open2_Fixture
		if !open2_fixture(t, &f, op) do continue
		o := &f.original
		argc := len(o.argv)
		payload := string(f.buffer[:f.size])
		actual := f.argv
		open2_expect_error(t, payload, actual[:argc], nil, .Invalid)
		open2_expect_error(t, payload, actual[:argc], o, .Authority, true)
		// Even a malformed payload is behind the empty-valued dry-run setting.
		open2_expect_error(t, "", actual[:argc], o, .Authority, true)

		actual[0] = "/fixture/bin/substitute"
		open2_expect_error(t, payload, actual[:argc], o, .Pin)
		actual = f.argv
		for i in 0..<argc {
			actual[i] = ""
			open2_expect_error(t, payload, actual[:argc], o, .Invalid)
			actual[i] = "a\x00b"
			open2_expect_error(t, payload, actual[:argc], o, .Invalid)
			actual[i] = f.argv[i]
		}
		open2_expect_error(t, payload, nil, o, .Invalid)
		open2_expect_error(t, payload, actual[:argc-1], o, .Invalid)
		over: [9]string
		copy(over[:], actual[:argc])
		over[argc] = "extra"
		open2_expect_error(t, payload, over[:argc+1], o, .Invalid)

		// Joining the first two arguments into one word with a NUL would
		// give the same delimited stream if the word checks were skipped.
		joined := actual
		switch op {
		case .Produce: joined[1] = "produce\x00--build"
		case .Verify:  joined[1] = "verify\x00--manifest"
		case .Handoff: joined[1] = "handoff\x00--manifest"
		case .Invalid: continue
		}
		copy(joined[2:], actual[3:argc])
		open2_expect_error(t, payload, joined[:argc-1], o, .Invalid)
		// Preserve the number of words but move their first boundary.
		shifted := actual
		shifted[1] = f.argv[1][:len(f.argv[1])-1]
		shifted[2] = "e--build" if op == .Produce else ("y--manifest" if op == .Verify else "f--manifest")
		open2_expect_error(t, payload, shifted[:argc], o, .Invalid)
		actual[argc-1] = "24" + open2_request_hex[2:]
		open2_expect_error(t, "", actual[:argc], o, .Pin)

		// A matching registered vector with the wrong precomputed digest
		// still fails before looking at the frame.
		changed := o^
		changed.argv_digest[0] ~= 1
		open2_expect_error(t, "", f.argv[:argc], &changed, .Pin)
		changed.argv_digest = {}
		open2_expect_error(t, payload, f.argv[:argc], &changed, .Pin)
		changed = o^
		changed.argv = nil
		open2_expect_error(t, payload, f.argv[:argc], &changed, .Pin)

		// Preserve argv shape while denying a noncanonical request pin.
		actual = f.argv
		actual[argc-1] = "0000000000000000000000000000000000000000000000000000000000000000"
		open2_expect_error(t, payload, actual[:argc], o, .Invalid)
		actual[argc-1] = "BC7B" + open2_request_hex[4:]
		open2_expect_error(t, payload, actual[:argc], o, .Invalid)
	}
}

@(test)
approval_open2_rejects_profile_scope_and_record_boundaries :: proc(t: ^testing.T) {
	for op in ([?]Engine_Operation{.Produce, .Verify, .Handoff}) {
		f: Open2_Fixture
		if !open2_fixture(t, &f, op) do continue
		actual := f.argv
		args := actual[:len(f.original.argv)]
		o := &f.original
		bytes := f.buffer
		bytes[7] = '1'
		open2_expect_error(t, string(bytes[:f.size]), args, o, .Record)
		// With a stale registration and a bad frame, argv rejection comes first.
		stale := o^
		stale.argv_digest[0] ~= 1
		open2_expect_error(t, string(bytes[:f.size]), args, &stale, .Pin)
		bytes = f.buffer
		bytes[8] = 2
		open2_expect_error(t, string(bytes[:f.size]), args, o, .Record)
		bytes = f.buffer
		bytes[f.size] = 0xff
		open2_expect_error(t, string(bytes[:f.size+1]), args, o, .Record)
		for cut in ([?]int{0, 8, open2_argv_at + 31, f.size - 1}) {
			open2_expect_error(t, string(f.buffer[:cut]), args, o, .Record)
		}

		bytes = f.buffer
		bytes[open2_argv_at] ~= 1
		open2_expect_error(t, string(bytes[:f.size]), args, o, .Pin)
		bytes = f.buffer
		for &byte in bytes[open2_argv_at:open2_argv_at+32] do byte = 0
		open2_expect_error(t, string(bytes[:f.size]), args, o, .Record)
		bytes = f.buffer
		bytes[open2_argv_at+32] = 0 // invalid Engine_Operation
		open2_expect_error(t, string(bytes[:f.size]), args, o, .Record)
		for offset in ([?]int{9, 25}) { // first bytes of channel and child
			bytes = f.buffer
			bytes[offset] ~= 1
			open2_expect_error(t, string(bytes[:f.size]), args, o, .Authority)
			bytes[offset] = 0
			open2_expect_error(t, string(bytes[:f.size]), args, o, .Record)
		}
		changed := o^
		changed.grant.caller[0] ~= 0x80
		if op == .Produce {
			// Produce admits only the caller fixed in R. Exercise the
			// independent scope comparison with the retained caller instead.
			open2_expect_error(t, string(f.buffer[:f.size]), args, &changed, .Authority)
		} else {
			bytes = f.buffer
			caller_at :: open2_argv_at + 32 + 2
			bytes[caller_at] = changed.grant.caller[0]
			open2_expect_error(t, string(bytes[:f.size]), args, o, .Authority)
		}
		changed = o^
		changed.grant.deadline -= 1
		open2_expect_error(t, string(f.buffer[:f.size]), args, &changed, .Authority)
	}

	f: Open2_Fixture
	if !open2_fixture(t, &f, .Produce) do return
	oversize, alloc := make([]u8, IMAGE_APPROVAL_PAYLOAD_MAX + 1, context.allocator)
	if !testing.expect(t, alloc == nil) do return
	defer delete(oversize, context.allocator)
	copy(oversize, f.buffer[:f.size])
	open2_expect_error(t, string(oversize[:IMAGE_APPROVAL_PAYLOAD_MAX]), f.original.argv, &f.original, .Record)
	open2_expect_error(t, string(oversize), f.original.argv, &f.original, .Bounds)
}

@(test)
approval_open2_rejects_disagreeing_policies_stage_and_exact_bytes :: proc(t: ^testing.T) {
	for op in ([?]Engine_Operation{.Produce, .Verify, .Handoff}) {
		f: Open2_Fixture
		if !open2_fixture(t, &f, op) do continue
		payload := string(f.buffer[:f.size])
		o := f.original
		changed := o
		changed.policy_pin[0] ~= 1
		open2_expect_error(t, payload, o.argv, &changed, .Pin)
		changed.policy_pin = {}
		open2_expect_error(t, payload, o.argv, &changed, .Pin)
		changed = o
		changed.stage.members[4].digest[0] ~= 1
		changed.stage.tree_digest = approval_stage_tree(&changed.stage)
		open2_expect_error(t, payload, o.argv, &changed, .Pin)
		changed.stage = {}
		open2_expect_error(t, payload, o.argv, &changed, .Pin)

		// Both independent byte alternatives are well-formed records.
		request, re := approval_decode(Approval_Request, transmute([]u8)o.request_bytes)
		policy, pe := approval_decode(Approval_Policy, transmute([]u8)o.policy_bytes)
		if !testing.expect(t, re == .None && pe == .None) do continue
		request.source.path = "/alternate/source"
		policy.signer = "Developer ID Application: Other fixture"
		request_bytes: [4096]u8
		policy_bytes: [2048]u8
		rn, rw := approval_encode(request_bytes[:], request)
		pn, pw := approval_encode(policy_bytes[:], policy)
		if !testing.expect(t, rw == .None && pw == .None) do continue
		changed = o
		changed.request_bytes = string(request_bytes[:rn])
		open2_expect_error(t, payload, o.argv, &changed, .Pin)
		changed = o
		changed.policy_bytes = string(policy_bytes[:pn])
		open2_expect_error(t, payload, o.argv, &changed, .Pin)
	}
}

@(test)
approval_open2_rejects_self_consistent_request_and_grant_substitution :: proc(t: ^testing.T) {
	f: Open2_Fixture
	if !open2_fixture(t, &f, .Produce) do return
	o := &f.original
	request, re := approval_decode(Approval_Request, transmute([]u8)o.request_bytes)
	if !testing.expect_value(t, re, dd.Error.None) do return
	request.source.path = "/alternate/source"
	request_bytes: [4096]u8
	rn, rw := approval_encode(request_bytes[:], request)
	if !testing.expect_value(t, rw, dd.Error.None) do return
	grant := o.grant
	grant.request = dd.digest_bytes(request_bytes[:rn])
	candidate := Approval_Profile2_Open{
		channel = o.channel, child = o.child, argv = o.argv_digest, grant = grant,
		request_bytes = string(request_bytes[:rn]), policy_bytes = approval_vector_policy,
	}
	bytes: [4096]u8
	n, we := approval_profile2_encode(bytes[:], candidate)
	if !testing.expect_value(t, we, dd.Error.None) do return
	payload := string(bytes[:n])
	decoded, de := approval_profile2_decode(Approval_Profile2_Open, payload)
	if !testing.expect_value(t, de, dd.Error.None) do return
	testing.expect_value(t, decoded, candidate)
	open2_expect_error(t, payload, o.argv, o, .Pin)

	// Construct a separate retained R/G pair for the altered source. Keep
	// the launch vector fixed to exercise approval_project's parsed pin.
	conflict := o^
	conflict.request_bytes, conflict.grant = string(request_bytes[:rn]), grant
	open2_expect_error(t, payload, o.argv, &conflict, .Pin)
}

@(test)
approval_open2_rejects_inactive_priors_and_each_retained_handoff_binding :: proc(t: ^testing.T) {
	p, v, h: Open2_Fixture
	if !open2_fixture(t, &p, .Produce) || !open2_fixture(t, &v, .Verify) ||
	   !open2_fixture(t, &h, .Handoff) {
		return
	}
	handoff := h.original
	for fault in 0..<3 {
		inactive := p.original
		switch fault {
		case 0: inactive.produced = handoff.produced
		case 1: inactive.verified = handoff.verified
		case 2: inactive.approval = handoff.approval
		}
		open2_expect_error(t, string(p.buffer[:p.size]), p.original.argv, &inactive, .Record)
	}
	for fault in 0..<2 {
		inactive := v.original
		if fault == 0 do inactive.verified = handoff.verified
		if fault == 1 do inactive.approval = handoff.approval
		open2_expect_error(t, string(v.buffer[:v.size]), v.original.argv, &inactive, .Record)
	}
	for fixture in ([?]^Open2_Fixture{&v, &h}) {
		o := fixture.original
		payload := string(fixture.buffer[:fixture.size])
		changed := o
		changed.produced.stamps[0].digest[0] ~= 1
		open2_expect_error(t, payload, o.argv, &changed, .Pin)
		changed.produced = {}
		open2_expect_error(t, payload, o.argv, &changed, .Pin)
	}
	for fault in 0..<7 {
		changed := handoff
		switch fault {
		case 0: changed.verified.produced_stamps[0].digest[0] ~= 1
		case 1: changed.verified.record.grant.nonce[0] ~= 0x80
		case 2: changed.approval.verification[0] ~= 0x80
		case 3: changed.approval.decision[0] ~= 0x80
		case 4: changed.approval.reviewer[0] ~= 0x80
		case 5: changed.verified = {}
		case 6: changed.approval = {}
		}
		open2_expect_error(t, string(h.buffer[:h.size]), handoff.argv, &changed, .Pin)
	}

	// A different verification nonce with its matching approval is a valid
	// wire arm. It still disagrees with the separately retained H records.
	changed := Approval_Profile2_Open{
		channel = handoff.channel, child = handoff.child, argv = handoff.argv_digest,
		grant = handoff.grant, request_bytes = approval_vector_request,
		policy_bytes = approval_vector_policy, verified = handoff.verified, approval = handoff.approval,
	}
	changed.verified.record.grant.nonce[0] ~= 0x80
	changed.approval.verification = changed.verified.record.grant.nonce
	bytes: [open2_frame_capacity]u8
	n, err := approval_profile2_encode(bytes[:], changed)
	if !testing.expect_value(t, err, dd.Error.None) do return
	open2_expect_error(t, string(bytes[:n]), handoff.argv, &handoff, .Pin)
}

@(test)
approval_open2_rejects_a_valid_open_for_the_other_six_word_operation :: proc(t: ^testing.T) {
	v, h: Open2_Fixture
	if !open2_fixture(t, &v, .Verify) || !open2_fixture(t, &h, .Handoff) {
		return
	}
	for fixture in ([?]^Open2_Fixture{&v, &h}) {
		other := &h if fixture == &v else &v
		// Simulate a registration with the wrong verb and otherwise matching
		// retained value. Matching the envelope must still reach the command
		// authority validator, which compares the parsed verb to the grant.
		original := fixture.original
		original.argv = other.original.argv
		original.argv_digest = other.original.argv_digest
		bytes := fixture.buffer
		copy(bytes[open2_argv_at:open2_argv_at+32], original.argv_digest[:])
		open2_expect_error(t, string(bytes[:fixture.size]), other.original.argv, &original, .Authority)
	}
}
