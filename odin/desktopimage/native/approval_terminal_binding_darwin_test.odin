#+test

#+build darwin

package imagenative

import dd "../../desktopdelivery"
import di ".."
import "core:sys/posix"
import "core:testing"

// Typed originals for the existing independent wire fixtures. No decoded
// field from the presented frame supplies an expectation.
@(private = "file")
terminal_binding_grant :: proc(op: Engine_Operation, destination: string) -> Engine_Grant {
	g := Engine_Grant{
		operation = op, namespace = .Release, caller = {0 = u8(op)}, run = {0 = 4},
		nonce = {0 = 4+u8(op)}, attempt = {0 = 8}, request = {0 = 9}, policy = {0 = 10},
		parent = {1, 1}, deadline = 100+u64(op),
	}
	switch op {
	case .Produce:
		g.workspace, g.metadata_owner = {1, 20}, {1, 21}
		g.network = {.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG}
	case .Verify:
		g.manifest = {0 = 35}
	case .Handoff:
		g.manifest, g.review = {0 = 35}, {0 = 12}
		g.destination = {{1, 1}, destination}
		g.network = {.Validate, .Assess}
	case .Invalid:
	}
	return g
}

@(private = "file")
terminal_binding_stat :: proc(inode, size, links, change: u8, directory: bool) -> Held_File_Stamp {
	return {
		id = {1, u64(inode)}, mode = transmute(posix.mode_t)(u16(0o40700) if directory else u16(0o100600)),
		uid = 7, gid = 8, length = posix.off_t(size), links = posix.nlink_t(links),
		modified = {tv_sec = -1}, changed = {tv_sec = posix.time_t(change)},
		created = {tv_sec = -3, tv_nsec = 999_999_999}, generation = u32(inode) if directory else 0,
	}
}

@(private = "file")
terminal_binding_metadata :: proc(root, parent, inode: u8, slot: string, directory: bool, tag: u8) -> Held_Metadata_Pin {
	p := Held_Metadata_Pin{
		binding = {run = {0 = 4}, attempt = {0 = 8}, request = {0 = 9},
		           root = {1, u64(root)}, parent = {1, u64(parent)}, kind = .Directory if directory else .File},
		identity = {id = {1, u64(inode)}, generation = u32(inode) if directory else 0,
		            birth = {tv_sec = -3, tv_nsec = 999_999_999}},
		stamp = {tag, {0 = 90} if tag == 2 else {}},
	}
	copy(p.binding.slot[:], slot)
	return p
}

@(private = "file")
terminal_binding_parents :: proc(op: Engine_Operation) -> Approval_Parent_Chain {
	candidate := terminal_binding_metadata(1, 1, 2, "candidate-08000000000000000000000000000000", true, 2)
	copied := terminal_binding_metadata(1, 1, 9, "copy-08000000000000000000000000000000", true, 2)
	work_names := [3]string{"work-05000000000000000000000000000000",
	                        "work-06000000000000000000000000000000",
	                        "work-07000000000000000000000000000000"}
	work := terminal_binding_metadata(1, 1, 30, work_names[int(op)-1], true, 1)
	p0 := terminal_binding_stat(1, 7, 2, 0, true)
	p1 := terminal_binding_stat(1, 7, 3, 1, true)
	p2 := terminal_binding_stat(1, 7, 4, 2, true)
	p3 := terminal_binding_stat(1, 7, 3, 3, true)
	v1 := terminal_binding_stat(1, 7, 4, 4, true)
	v2 := terminal_binding_stat(1, 7, 3, 5, true)
	h1 := terminal_binding_stat(1, 7, 4, 6, true)
	h2 := terminal_binding_stat(1, 7, 5, 7, true)
	h3 := terminal_binding_stat(1, 7, 4, 8, true)
	h4 := terminal_binding_stat(1, 7, 4, 9, true)
	switch op {
	case .Produce:
		return {p0, 3, {{.Private_Copy, .Candidate_Create, candidate, p0, p1},
		                 {.Sign_Storage, .Work_Create, work, p1, p2},
		                 {.Detach_Production, .Work_Remove, work, p2, p3}, {}}, p3}
	case .Verify:
		return {p3, 2, {{.Candidate_Image, .Work_Create, work, p3, v1},
		                 {.Detach_Candidate, .Work_Remove, work, v1, v2}, {}, {}}, v2}
	case .Handoff:
		return {v2, 4, {{.Copy_Records, .Copy_Create, copied, v2, h1},
		                 {.Copy_Image, .Work_Create, work, h1, h2},
		                 {.Detach_Copy, .Work_Remove, work, h2, h3},
		                 {.Move, .Exclusive_Rename, copied, h3, h4}}, h4}
	case .Invalid:
		return {}
	}
	return {}
}

@(private = "file")
terminal_binding_file :: proc(root, parent, inode, size, digest, tag: u8, leaf, slot: string) -> Held_Set_File {
	creation := terminal_binding_metadata(root, parent, inode, slot, false, tag)
	f := Held_Set_File{
		local_pin = {
			parent = {1, u64(parent)}, id = {1, u64(inode)}, content = {u64(size), {0 = digest}},
			stamp = terminal_binding_stat(inode, size, 1, digest, false),
			provenance = creation.stamp, binding = creation.binding, ticket_mode = .No_Ticket,
		},
		creation = creation,
	}
	copy(f.local_pin.leaf[:], leaf)
	return f
}

@(private = "file")
terminal_binding_set :: proc(moved: bool) -> Engine_Set {
	root := u64(9) if moved else 2
	s := Engine_Set{
		parent = {1, 1}, root = {1, root},
		image = {{1, root+1}, 13, {0 = 33}}, checksum = {{1, root+2}, 14, {0 = 34}},
		manifest = {{1, root+3}, 15, {0 = 35}},
	}
	if moved do s.casks_dir, s.cask = {1, 13}, {{1, 14}, 16, {0 = 36}}
	return s
}

@(private = "file")
terminal_binding_snapshot :: proc(g: Engine_Grant, chain: ^Approval_Parent_Chain, at: Engine_Files_At,
                                  version, asset: string, image_tag: u8) -> Approval_Snapshot {
	candidate, durable := at == .Candidate, at == .Durable
	root := u8(2) if candidate else 9
	s := Approval_Snapshot{
		origin = {g, .Candidate_Close if candidate else (.Durable_Reopen if durable else .Seal_Set)},
		evidence = {
			material = {at = at, run = g.run, attempt = g.attempt, request = g.request, uid = 7,
			            version_len = len(version), parent = g.parent, expected = terminal_binding_set(!candidate)},
			parent_stat = chain.final if candidate || durable else chain.deltas[3].before,
			root = {terminal_binding_stat(root, 7, 2 if candidate else 3, 1 if durable else 0, true),
			        chain.deltas[0].subject},
		},
	}
	m := &s.evidence.material
	copy(m.version[:], version)
	if durable do m.destination_len = copy(m.destination[:], g.destination.leaf)
	checksum: [di.IMAGE_ASSET_MAX_BYTES + len(".sha256")]u8
	n := copy(checksum[:], asset)
	n += copy(checksum[n:], ".sha256")
	e := &s.evidence
	e.image = terminal_binding_file(root, root, root+1, 13, 33, image_tag, asset, asset)
	e.checksum = terminal_binding_file(root, root, root+2, 14, 34, 2, string(checksum[:n]), string(checksum[:n]))
	e.manifest = terminal_binding_file(root, root, root+3, 15, 35, 1, "image.record", "image.record")
	if candidate {
		e.image.creation = {}
	} else {
		e.casks = {terminal_binding_stat(13, 7, 2, 0, true), terminal_binding_metadata(root, root, 13, "Casks", true, 1)}
		e.cask = terminal_binding_file(root, 13, 14, 16, 36, 1, "noko-app.rb", "Casks/noko-app.rb")
	}
	return s
}

@(private = "file")
terminal_binding_slot :: proc(kind: Submission_Kind, flags: u8, hint: bool) -> Approval_Submission_Slot {
	if flags == 0 do return {}
	slot := Approval_Submission_Slot{dispatch = {{0 = 60+u8(kind)}, kind, {10+u64(kind), {0 = 40+u8(kind)}}}}
	id := dd.ID{0 = 70+u8(kind)}
	if hint do slot.diagnostic_id = id
	if flags == 2 do slot.accepted = {slot.dispatch, id}
	return slot
}

@(private = "file")
Terminal_Binding_Original :: struct {
	grant, producer, verifier: Engine_Grant,
	issue: Held_File_Stamp,
	produced: Approval_Produced,
	verified: Approval_Verified,
	slots: [2]Approval_Submission_Slot,
	header: Approval_Call,
	evidence: Approval_Terminal2_Evidence,
}

@(private = "file")
terminal_binding_original :: proc(completion: u8, version := "1.2.3", asset := Terminal2_Test_Asset,
                                  destination := "Approved", app_flags := u8(0), dmg_flags := u8(0),
                                  image_tag := u8(1), inplace := false) -> Terminal_Binding_Original {
	op := Engine_Operation(completion) if completion != 0 else .Produce
	o := Terminal_Binding_Original{
		grant = terminal_binding_grant(op, destination), producer = terminal_binding_grant(.Produce, ""),
		verifier = terminal_binding_grant(.Verify, ""),
		header = {opcode = .Terminal, channel = {0 = 91}, child = {0 = 92}, nonce = {0 = 4+completion}, sequence = 1},
	}
	o.grant.nonce = o.header.nonce
	chain := terminal_binding_parents(op)
	o.issue = chain.initial
	stamps := [4]Approval_Stamp{{2, {0 = 90}}, {1, {}}, {2, {0 = 90}}, {1, {}}}
	p := Engine_Produced{grant = o.producer, set = terminal_binding_set(false)}
	for kind, i in ([2]Submission_Kind{.App_Zip, .DMG}) {
		slot := terminal_binding_slot(kind, 2, true)
		d := slot.dispatch
		id := slot.accepted.submission_id
		s := di.Image_Submission{p.grant.request, p.grant.attempt, id,
		                         .App_Zip if i == 0 else .Signed_Image, d.input, .Accepted}
		if i == 0 do p.submissions.app = s
		if i == 1 do p.submissions.image = s
		p.receipts[i] = {p.grant.attempt, d.invocation, p.grant.request, kind, d.input.digest, {id, .Accepted}}
	}
	o.produced = {p, stamps}
	o.verified = {{o.verifier, p, p.set}, stamps}
	r := &o.header.result
	switch completion {
	case 0:
		r.outcome = {status = .Refused, primary = .Authority}
		o.slots = {terminal_binding_slot(.App_Zip, app_flags, true), terminal_binding_slot(.DMG, dmg_flags, true)}
		o.evidence = Approval_Terminal2_Incomplete{}
	case 1:
		o.header.effect = .Candidate_Close
		r.outcome, r.phase, r.publication, r.completion = {status = .Complete}, .Active, .Candidate, .Candidate_Closed
		r.produced = o.produced
		o.slots = {terminal_binding_slot(.App_Zip, 2, true), terminal_binding_slot(.DMG, 2, true)}
		arm := Approval_Terminal2_Production{parents = chain,
			candidate = terminal_binding_snapshot(o.grant, &chain, .Candidate, version, asset, 1)}
		digests := [3]u8{41, 42, 33}
		for effect, i in ([3]di.Effect{.Create_Dmg, .Sign_Dmg, .Dmg_Staple}) {
			inode := u8(8) if i == 0 && !inplace else 3
			f := terminal_binding_file(2, 2, inode, 11+u8(i), digests[i], 1, asset, asset)
			arm.images[i] = {effect, {0 = 80+u8(i)}, f.local_pin}
		}
		o.evidence = arm
	case 2:
		o.header.effect = .Candidate_Reopen
		r.outcome, r.phase, r.completion = {status = .Complete}, .Active, .Observations_Complete
		r.verified = o.verified
		o.evidence = Approval_Terminal2_Verification{chain}
	case 3:
		o.header.effect = .Durable_Reopen
		r.outcome, r.phase, r.publication, r.completion = {status = .Complete}, .Active, .Moved_Pending, .Handoff_Complete
		review := Engine_Approval{
			binding = {o.grant.request, o.grant.manifest, o.grant.attempt, asset, {13, {0 = 33}}, o.grant.destination},
			reviewer = {0 = 15}, decision = {0 = 12}, verification = {0 = 6},
		}
		moved_stamps := [6]Approval_Stamp{{2, {0 = 90}}, {image_tag, {0 = 90} if image_tag == 2 else {}},
		                                {2, {0 = 90}}, {1, {}}, {1, {}}, {1, {}}}
		r.moved = {{o.grant, o.verified.record, review, terminal_binding_set(true)}, stamps, moved_stamps}
		o.evidence = Approval_Terminal2_Transfer{chain,
			terminal_binding_snapshot(o.grant, &chain, .Sealed, version, asset, image_tag),
			terminal_binding_snapshot(o.grant, &chain, .Durable, version, asset, image_tag)}
	}
	r.submissions = o.slots
	return o
}

@(private = "file")
terminal_binding_expected :: proc(o: ^Terminal_Binding_Original) -> Approval_Terminal2_Expected {
	e := Approval_Terminal2_Expected{grant = &o.grant, submissions = {&o.slots[0], &o.slots[1]}}
	if o.header.result.completion != .Incomplete {
		e.producer_grant, e.issue_parent, e.produced = &o.producer, &o.issue, &o.produced
		if o.grant.operation != .Produce do e.verifier_grant, e.verified = &o.verifier, &o.verified
	}
	return e
}

@(private = "file")
terminal_binding_expect :: proc(t: ^testing.T, wire: []u8, o: ^Terminal_Binding_Original, want: dd.Error,
                                loc := #caller_location) {
	e := terminal_binding_expected(o)
	testing.expect_value(t, compare_terminal2(wire, &e, &o.header, &o.evidence), want, loc = loc)
}

@(private = "file")
terminal_binding_reject_malformed :: proc(t: ^testing.T, wire: []u8, o: ^Terminal_Binding_Original,
                                          loc := #caller_location) {
	terminal_binding_expect(t, wire, o, .Record, loc = loc)
	decoded, err := decode_terminal2(wire)
	testing.expect_value(t, err, dd.Error.Record, loc = loc)
	testing.expect_value(t, decoded, Approval_Terminal2{}, loc = loc)
}

@(test)
approval_terminal_binding_matches_frozen_arms :: proc(t: ^testing.T) {
	for tag in 1..=3 {
		wire, n, _ := terminal2_vector(u8(tag), destination = "A")
		o := terminal_binding_original(u8(tag), destination = "A")
		terminal_binding_expect(t, wire[:n], &o, .None)
	}
	wire, n, _ := terminal2_vector(1, inplace = true)
	o := terminal_binding_original(1, inplace = true)
	terminal_binding_expect(t, wire[:n], &o, .None)

	long_asset :: "noko-app-" + Terminal2_Test_Long_Version + "-darwin-arm64.dmg"
	wire, n, _ = terminal2_vector(3, Terminal2_Test_Long_Version, Terminal2_Test_Long_Destination, copied_image_tag = 2)
	o = terminal_binding_original(3, Terminal2_Test_Long_Version, long_asset, Terminal2_Test_Long_Destination, image_tag = 2)
	testing.expect_value(t, n, 21687)
	terminal_binding_expect(t, wire[:n], &o, .None)
	terminal_binding_expect(t, wire[:n+1], &o, .Bounds)
}

@(test)
approval_terminal_binding_incomplete_prefixes_and_exact_slots :: proc(t: ^testing.T) {
	prefixes := [5][2]u8{{0, 0}, {1, 0}, {2, 0}, {2, 1}, {2, 2}}
	for prefix, i in prefixes {
		wire, n, _ := terminal2_vector(0, app_flags = prefix[0], dmg_flags = prefix[1])
		o := terminal_binding_original(0, app_flags = prefix[0], dmg_flags = prefix[1])
		terminal_binding_expect(t, wire[:n], &o, .None)
		if i + 1 < len(prefixes) {
			next := prefixes[i+1]
			other := terminal_binding_original(0, app_flags = next[0], dmg_flags = next[1])
			e := terminal_binding_expected(&other)
			// Keep B9 equal to the presented B9 to exercise the separate slot
			// operand. Reverse direction is checked against the next valid wire.
			decoded, err := decode_terminal2(wire[:n])
			testing.expect_value(t, err, dd.Error.None)
			testing.expect(t, approval_terminal2_matches(&decoded, &e))
			testing.expect_value(t, compare_terminal2(wire[:n], &e, &o.header, &o.evidence), dd.Error.Pin)
			changed, size, _ := terminal2_vector(0, app_flags = next[0], dmg_flags = next[1])
			terminal_binding_expect(t, changed[:size], &other, .None)
			e = terminal_binding_expected(&o)
			testing.expect_value(t, compare_terminal2(changed[:size], &e, &other.header, &other.evidence), dd.Error.Pin)
		}
	}
	// A pre-run denial can carry an empty slot pair under any issued operation.
	for operation in ([3]Engine_Operation{.Produce, .Verify, .Handoff}) {
		empty_wire, size, _ := terminal2_vector(0)
		empty := terminal_binding_original(0)
		empty.grant = terminal_binding_grant(operation, "Approved")
		empty.grant.nonce = empty.header.nonce
		terminal_binding_expect(t, empty_wire[:size], &empty, .None)
	}
}

@(test)
approval_terminal_binding_incomplete_hint_matrix :: proc(t: ^testing.T) {
	prefixes := [5][2]u8{{0, 0}, {1, 0}, {2, 0}, {2, 1}, {2, 2}}
	slot_widths := [3]int{18, 75, 149}
	kinds := [2]Submission_Kind{.App_Zip, .DMG}
	for prefix in prefixes {
		app_flags, dmg_flags := prefix[0], prefix[1]
		present := u8(0)
		for flags, i in prefix {
			if flags != 0 do present |= u8(1) << u8(i)
		}
		hint_offsets := [2]int{12+69+58, 12+69+slot_widths[app_flags]+58}
		for hints in u8(0)..=present {
			wire, n, inner := terminal2_vector(0, app_flags = app_flags, dmg_flags = dmg_flags)
			testing.expect_value(t, inner, 69+slot_widths[app_flags]+slot_widths[dmg_flags])
			testing.expect_value(t, n, 12+inner)
			o := terminal_binding_original(0, app_flags = app_flags, dmg_flags = dmg_flags)
			engine := Engine_Result{outcome = o.header.result.outcome}
			for kind, i in kinds {
				bit := u8(1) << u8(i)
				o.slots[i] = terminal_binding_slot(kind, prefix[i], (hints & bit) != 0)
				slot := o.slots[i]
				if (present & bit) != 0 && (hints & bit) == 0 do wire[hint_offsets[i]] = 0
				engine.submission_dispatches[i], engine.notary_ids[i] = slot.dispatch, slot.diagnostic_id
				if slot.accepted != {} {
					d := slot.dispatch
					engine.submissions[i] = {o.grant.attempt, d.invocation, o.grant.request,
					                         kind, d.input.digest, {slot.accepted.submission_id, .Accepted}}
				}
			}
			o.header.result.submissions = o.slots
			projected, projection_err := approval_result_from_engine(&engine, o.grant, {}, {})
			testing.expect_value(t, projection_err, dd.Error.None)
			testing.expect_value(t, projected, o.header.result)
			terminal_binding_expect(t, wire[:n], &o, .None)
			inner_call, v1_err := approval_decode(Approval_Call, wire[12:n])
			testing.expect_value(t, v1_err, dd.Error.None)
			testing.expect_value(t, inner_call, o.header)
			terminal_binding_reject_malformed(t, wire[12:n], &o)

			for kind, i in kinds {
				if prefix[i] == 0 do continue
				bit := u8(1) << u8(i)
				other := o
				other.slots[i] = terminal_binding_slot(kind, prefix[i], (hints & bit) == 0)
				other.header.result.submissions = other.slots
				_, header_err := approval_encode(nil, other.header)
				testing.expect_value(t, header_err, dd.Error.None)
				e := terminal_binding_expected(&other)
				if (hints & bit) == 0 {
					// With today's one-way projection, the omitted hint would
					// otherwise agree even with the matching, checked B9.
					decoded, err := decode_terminal2(wire[:n])
					testing.expect_value(t, err, dd.Error.None)
					testing.expect(t, approval_terminal2_matches(&decoded, &e))
				}
				testing.expect_value(t, compare_terminal2(wire[:n], &e, &o.header, &o.evidence), dd.Error.Pin)
			}
		}
	}
}

@(test)
approval_terminal_binding_rejects_malformed_slots :: proc(t: ^testing.T) {
	o := terminal_binding_original(0)
	valid, size, _ := terminal2_vector(0)
	terminal_binding_expect(t, valid[:size], &o, .None)
	for prefix in ([4][2]u8{{0, 1}, {0, 2}, {1, 1}, {1, 2}}) {
		wire, n, _ := terminal2_vector(0, app_flags = prefix[0], dmg_flags = prefix[1])
		terminal_binding_reject_malformed(t, wire[:n], &o)
	}
	// An absent dispatch cannot have a diagnostic ID.
	for offset in ([2]int{12+69+1, 12+69+18+1}) {
		wire := valid
		wire[offset] = 71
		terminal_binding_reject_malformed(t, wire[:size], &o)
	}

	o = terminal_binding_original(0, app_flags = 2, dmg_flags = 2)
	valid, size, _ = terminal2_vector(0, app_flags = 2, dmg_flags = 2)
	terminal_binding_expect(t, valid[:size], &o, .None)
	for slot_start, i in ([2]int{12+69, 12+69+149}) {
		// Each mutation leaves the other slot and the checked call untouched.
		for offset in ([5]int{0, 1+16, 58, 74, 75+16}) {
			wire := valid
			switch offset {
			case 0, 74: wire[slot_start+offset] = 2 // invalid presence flag
			case 1+16, 75+16: wire[slot_start+offset] = 2-u8(i) // wrong kind
			case 58: wire[slot_start+offset] = 73 // hint differs from acceptance
			}
			terminal_binding_reject_malformed(t, wire[:size], &o)
		}
	}
}

@(test)
approval_terminal_binding_checks_header_and_codec_bounds :: proc(t: ^testing.T) {
	wire, n, inner := terminal2_vector(0)
	o := terminal_binding_original(0)
	terminal_binding_expect(t, wire[:n], &o, .None)
	for offset in ([4]int{12+9, 12+25, 12+41, 12+61}) {
		wire[offset] ~= 1
		// Keep the mutated field canonical, including the independently issued
		// grant for the changed nonce and a valid effect on Incomplete.
		other := o
		switch offset {
		case 12+9: other.header.channel[0] ~= 1
		case 12+25: other.header.child[0] ~= 1
		case 12+41:
			other.header.nonce[0] ~= 1
			other.grant.nonce = other.header.nonce
		case 12+61: other.header.effect = .Produce_Grant
		}
		terminal_binding_expect(t, wire[:n], &other, .None)
		terminal_binding_expect(t, wire[:n], &o, .Authority)
		wire[offset] ~= 1
	}
	for seq in ([5]u32{0, 1, 65535, 65536, 65537}) {
		wire[12+57], wire[12+58], wire[12+59], wire[12+60] = u8(seq>>24), u8(seq>>16), u8(seq>>8), u8(seq)
		other := o
		other.header.sequence = seq
		if seq == 0 || seq > 65536 {
			terminal_binding_expect(t, wire[:n], &o, .Record)
		} else {
			terminal_binding_expect(t, wire[:n], &other, .None)
			terminal_binding_expect(t, wire[:n], &o, .None if seq == 1 else .Authority)
		}
	}
	wire, n, inner = terminal2_vector(0)
	terminal_binding_expect(t, nil, &o, .Record)
	terminal_binding_expect(t, wire[:n-1], &o, .Record)
	terminal_binding_expect(t, wire[:n+1], &o, .Record)
	terminal_binding_expect(t, wire[12:12+inner], &o, .Record)
	for offset in ([3]int{12+9, 12+25, 12+41}) {
		changed := wire
		changed[offset] = 0
		terminal_binding_reject_malformed(t, changed[:n], &o)
	}

	// Negative result fields are full comparisons, even at the same header.
	for offset in ([6]int{62, 63, 64, 65, 66, 67}) {
		other := o
		changed := wire
		switch offset {
		case 62:
			other.header.result.outcome.status = .Failed
			changed[12+offset] = u8(Engine_Status.Failed)
		case 63:
			other.header.result.outcome.primary = .Timeout
			changed[12+offset] = u8(dd.Error.Timeout)
		case 64:
			other.header.result.outcome.cleanup = .IO
			changed[12+offset] = u8(dd.Error.IO)
		case 65:
			other.header.result.tool = .Recovery_Required
			changed[12+offset] = u8(Tool_Error.Recovery_Required)
		case 66:
			other.header.result.phase = .Active
			changed[12+offset] = u8(di.Phase.Active)
		case 67:
			other.header.result.publication = .Recovery_Required
			changed[12+offset] = u8(Approval_Publication.Recovery_Required)
		}
		terminal_binding_expect(t, changed[:n], &other, .None)
		terminal_binding_expect(t, changed[:n], &o, .Pin)
		terminal_binding_expect(t, wire[:n], &other, .Pin)
	}
	other := o
	other.header.grant = o.grant
	terminal_binding_expect(t, wire[:n], &other, .Record)
}

@(test)
approval_terminal_binding_checks_arm_after_scope :: proc(t: ^testing.T) {
	wire, n, _ := terminal2_vector(1)
	o := terminal_binding_original(1)
	terminal_binding_expect(t, wire[:n], &o, .None)
	e := terminal_binding_expected(&o)
	incomplete := terminal_binding_original(0)
	wrong_completion := incomplete.header
	wrong_completion.nonce, wrong_completion.effect = o.header.nonce, o.header.effect
	_, err := approval_encode(nil, wrong_completion)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, compare_terminal2(wire[:n], &e, &wrong_completion, &o.evidence), dd.Error.Authority)

	wrong_opcode := o.header
	wrong_opcode.opcode, wrong_opcode.result = .Current, {}
	_, err = approval_encode(nil, wrong_opcode)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, compare_terminal2(wire[:n], &e, &wrong_opcode, &o.evidence), dd.Error.Authority)

	e.issue_parent = nil
	testing.expect_value(t, compare_terminal2(wire[:n], &e, &wrong_opcode, &incomplete.evidence), dd.Error.Authority)
	testing.expect_value(t, compare_terminal2(wire[:n], &e, &o.header, &incomplete.evidence), dd.Error.Record)
	testing.expect_value(t, compare_terminal2(wire[:n], &e, &o.header, &o.evidence), dd.Error.Invalid)
	testing.expect_value(t, compare_terminal2(wire[:n-1], &e, &o.header, &o.evidence), dd.Error.Record)
	e.submissions[0] = nil
	testing.expect_value(t, compare_terminal2(wire[:n-1], &e, &o.header, &o.evidence), dd.Error.Invalid)

	empty_wire, size, _ := terminal2_vector(0)
	terminal_binding_expect(t, empty_wire[:size], &incomplete, .None)
	e = terminal_binding_expected(&incomplete)
	testing.expect_value(t, compare_terminal2(empty_wire[:size], &e, &incomplete.header, &o.evidence), dd.Error.Record)
	testing.expect_value(t, compare_terminal2(empty_wire[:size], &e, &incomplete.header, &incomplete.evidence), dd.Error.None)
}

@(test)
approval_terminal_binding_requires_independent_inputs :: proc(t: ^testing.T) {
	wire, n, _ := terminal2_vector(3)
	o := terminal_binding_original(3)
	terminal_binding_expect(t, wire[:n], &o, .None)
	e := terminal_binding_expected(&o)
	testing.expect_value(t, compare_terminal2(wire[:n], nil, &o.header, &o.evidence), dd.Error.Invalid)
	testing.expect_value(t, compare_terminal2(wire[:n], &e, nil, &o.evidence), dd.Error.Invalid)
	testing.expect_value(t, compare_terminal2(wire[:n], &e, &o.header, nil), dd.Error.Invalid)
	for missing in 0..<8 {
		part := e
		switch missing {
		case 0: part.grant = nil
		case 1: part.submissions[0] = nil
		case 2: part.submissions[1] = nil
		case 3: part.issue_parent = nil
		case 4: part.producer_grant = nil
		case 5: part.produced = nil
		case 6: part.verifier_grant = nil
		case 7: part.verified = nil
		}
		testing.expect_value(t, compare_terminal2(wire[:n], &part, &o.header, &o.evidence), dd.Error.Invalid)
	}

	zero_grant: Engine_Grant
	wrong := e
	wrong.grant = &zero_grant
	testing.expect_value(t, compare_terminal2(wire[:n], &wrong, &o.header, &o.evidence), dd.Error.Record)
	stale := o
	stale.grant.deadline += 1
	terminal_binding_expect(t, wire[:n], &stale, .Pin)
	stale.grant = stale.verifier
	stale.grant.nonce = o.grant.nonce
	terminal_binding_expect(t, wire[:n], &stale, .Authority)
	stale = o
	stale.issue.changed.tv_sec -= 1
	terminal_binding_expect(t, wire[:n], &stale, .Pin)
	stale = o
	stale.producer.deadline -= 1
	terminal_binding_expect(t, wire[:n], &stale, .Pin)
	stale = o
	stale.verifier.deadline -= 1
	terminal_binding_expect(t, wire[:n], &stale, .Pin)
	stale = o
	stale.produced.stamps[0].digest[1] = 1
	terminal_binding_expect(t, wire[:n], &stale, .Pin)
	stale = o
	stale.verified.produced_stamps[0].digest[1] = 1
	terminal_binding_expect(t, wire[:n], &stale, .Pin)

	// The reviewer can differ while the grant decision and recorded set agree.
	stale = o
	stale.header.result.moved.record.approval.reviewer[0] += 1
	reviewer := 12 + 105 + (255+len("Approved")) + 1334 + (84+len(Terminal2_Test_Asset)+60+len("Approved"))
	wire[reviewer] = 16
	terminal_binding_expect(t, wire[:n], &stale, .None)
	terminal_binding_expect(t, wire[:n], &o, .Pin)
	wire[reviewer] = 15
	stale = o
	stale.evidence = Approval_Terminal2_Verification{terminal_binding_parents(.Verify)}
	terminal_binding_expect(t, wire[:n], &stale, .Record)
	stale.evidence = {}
	terminal_binding_expect(t, wire[:n], &stale, .Record)
}

@(test)
approval_terminal_binding_full_arm_and_canonical_tails :: proc(t: ^testing.T) {
	wire, n, inner := terminal2_vector(1)
	o := terminal_binding_original(1)
	terminal_binding_expect(t, wire[:n], &o, .None)

	// Only the first revision's file generation changes, since it is a
	// distinct inode. The entire embedded v1 call remains byte-identical.
	first_revision := 12 + inner + 2054 + 7736
	generation := first_revision + 17 + 494 + 97
	wire[generation] = 1
	other := o
	arm := other.evidence.(Approval_Terminal2_Production)
	arm.images[0].pin.stamp.generation = 1
	other.evidence = arm
	terminal_binding_expect(t, wire[:n], &other, .None)
	terminal_binding_expect(t, wire[:n], &o, .Pin)
	wire[generation] = 0

	// A collision inside valid standalone records fails cross-link decode.
	invocation := first_revision + 1
	wire[invocation] = 61
	terminal_binding_expect(t, wire[:n], &o, .Record)
	decoded, err := decode_terminal2(wire[:n])
	testing.expect_value(t, err, dd.Error.Record)
	testing.expect_value(t, decoded, Approval_Terminal2{})
	wire[invocation] = 80
	terminal_binding_expect(t, wire[:n], &o, .None)

	other = o
	arm = other.evidence.(Approval_Terminal2_Production)
	arm.parents.deltas[3].effect = .Move
	other.evidence = arm
	terminal_binding_expect(t, wire[:n], &other, .Pin)
	arm = o.evidence.(Approval_Terminal2_Production)
	arm.candidate.evidence.material.version[127] = 'x'
	other.evidence = arm
	terminal_binding_expect(t, wire[:n], &other, .Pin)
	version_tail := 12 + inner + 2054 + 256 + 73 + 127
	wire[version_tail] = 'x'
	terminal_binding_expect(t, wire[:n], &o, .Record)
	decoded, err = decode_terminal2(wire[:n])
	testing.expect_value(t, err, dd.Error.Record)
	testing.expect_value(t, decoded, Approval_Terminal2{})

	wire, n, _ = terminal2_vector(2)
	o = terminal_binding_original(2)
	terminal_binding_expect(t, wire[:n], &o, .None)
	verify := o.evidence.(Approval_Terminal2_Verification)
	verify.parents.deltas[2].subject.identity.generation = 1
	o.evidence = verify
	terminal_binding_expect(t, wire[:n], &o, .Pin)

	wire, n, _ = terminal2_vector(3)
	o = terminal_binding_original(3)
	terminal_binding_expect(t, wire[:n], &o, .None)
	transfer := o.evidence.(Approval_Terminal2_Transfer)
	transfer.durable.evidence.material.destination[254] = 'x'
	o.evidence = transfer
	terminal_binding_expect(t, wire[:n], &o, .Pin)
}

@(test)
approval_terminal_binding_child_result_rejects_launcher_receipt :: proc(t: ^testing.T) {
	wire, n, _ := terminal2_vector(3)
	o := terminal_binding_original(3)
	m := o.header.result.moved
	engine := Engine_Result{outcome = {status = .Complete}, moved = m.record}
	engine.row.s.phase, engine.row.s.progress.last = .Active, .Durable_Reopen
	result, err := approval_result_from_engine(&engine, o.grant, m.produced_stamps, m.stamps)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, result, o.header.result)
	o.header.result = result
	terminal_binding_expect(t, wire[:n], &o, .None)

	engine.receipt = {m.record, o.header.child}
	failed, receipt_err := approval_result_from_engine(&engine, o.grant, m.produced_stamps, m.stamps)
	testing.expect_value(t, receipt_err, dd.Error.Invalid)
	testing.expect_value(t, failed, Approval_Result{})
	// A v1 Receipt cannot stand in for the child's B9 framing either.
	receipt_wire := transmute([]u8)string(approval_vector_receipt)
	_, decoded_err := approval_decode(Approval_Receipt, receipt_wire)
	testing.expect_value(t, decoded_err, dd.Error.None)
	terminal_binding_expect(t, receipt_wire, &o, .Record)
}
