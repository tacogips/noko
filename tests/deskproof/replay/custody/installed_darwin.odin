#+build darwin
package custody

import "core:fmt"
import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
Driver :: struct {
	fs: Fixture,
	state: Projection,
	committed: dd.State,
	retirement: dd.ID,
	event: Native_Event,
	digests: [2]dd.Digest,
	root_pin, sibling_pin: u64,
}

@(private)
advance :: proc(d: ^Driver, input: Input) -> (index: int, result: Result, success: bool) {
	s := d.fs.site
	#partial switch input.op {
	case .init: return 0, .None, true
	case .observe: return observe_public(d, input)
	case .sealRead:
		return 0, .None, fail(s, "sealRead.boundary", "seal read before same-history publication and copy", input.arg)
	case .inventory: return inventory(d, input.index)
	case .installV3:
		if one_of(input.arg, {"absent", "presentRoot"}) do return install_v3(d)
		if input.arg == "foreignControl" do return foreign_control(d)
		return 0, .None, fail(s, "installV3.fixture", "same-history candidate or complete refused inventory", input.arg)
	case .legacyStatus: return legacy_status(d, input.index)
	case .validateStamp: return validate_stamp(d, input)
	case .inverseMove: return inverse_move(d)
	case .swap: return retire(d)
	case .crash:
		if !d.state.opened do return 0, .None, fail(s, "crash.opened", true, false)
		if !same(s, "crash.close", dd.Error.None, local.root_close(&d.fs.root)) {return 0, .None, false}
		d.state.opened = false
		d.state.synced = false
		return d.state.stored.pending, .Closed, true
	case .reopen: return reopen(d, input.arg)
	case .save:
		if input.arg == "upgrade" && input.index == -1 do return refuse_upgrade(d)
	}
	return 0, .None, fail(s, "last.op", "same-history custody seam required for this operation", input.op)
}

@(private)
check_outcome :: proc(s: Site, o: dd.Outcome, primary: dd.Error, decision: dd.Decision, publication: dd.Publication, field := "outcome") -> bool {
	return same(s, fmt.tprintf("%s.primary", field), primary, o.primary) &&
		same(s, fmt.tprintf("%s.cleanup", field), dd.Error.None, o.cleanup) &&
		same(s, fmt.tprintf("%s.decision", field), decision, o.decision) &&
		same(s, fmt.tprintf("%s.publication", field), publication, o.publication)
}

@(private)
check_lease :: proc(f: ^Fixture) -> bool {
	return same(f.site, "lease.held", false, f.leased) &&
		same(f.site, "lease.balance", f.acquires, f.releases) &&
		same(f.site, "fixture.callback", dd.Error.None, f.problem)
}

@(private)
install :: proc(f: ^Fixture) -> (state: dd.State, success: bool) {
	s := f.site
	request := dd.Request{verb = .Install, expect = {root = f.root_id}, bundle = BUNDLE}
	grant := preview_grant(f, &request, 1) or_return
	o := local.apply(&f.root, &f.workspace, request, &grant)
	f.install_review = grant.review
	want := dd.State{root = f.root_id, sequence = 1, current = BUNDLE}
	ok := check_outcome(s, o, .None, .Allow, .Committed, "installV3.apply") &&
		same(s, "install.transaction", grant.transaction, o.transaction) &&
		same(s, "install.state", want, o.state) &&
		same(s, "install.remaining", bit_set[dd.Slot]{.Current}, o.remaining) &&
		same(s, "install.consume", 1, f.consumes) &&
		same(s, "install.controlCreations", 1, f.controls) &&
		same(s, "install.pendingCreations", 4 + 2 * len(MEMBERS), f.pendings) &&
		same(s, "install.candidates", 1, f.candidates) &&
		same(s, "install.members", len(MEMBERS), f.members) && check_lease(f)
	return o.state, ok
}

@(private)
inventory :: proc(d: ^Driver, version: int) -> (index: int, result: Result, success: bool) {
	_, _, ok := install_v3(d)
	if !ok do return 0, .None, false
	if version == 3 do return 3, .Ready, true
	index, result = legacy_status(d, version) or_return
	if !same(d.fs.site, "inventory.legacyStatus.primary", dd.Error.None, d.event.primary) {
		return 0, .None, false
	}
	return index, result, true
}

@(private)
install_v3 :: proc(d: ^Driver) -> (index: int, result: Result, success: bool) {
	f := &d.fs
	s := f.site
	if d.state.slot != .None {
		return 0, .None, fail(s, "installV3.slot", Slot.None, d.state.slot)
	}
	if !stage_tree(f) || !bind_and_seal(f) do return 0, .None, false
	acquires, releases := f.acquires, f.releases
	d.committed = install(f) or_return
	// install() holds one lease for preview and one for apply. Count
	// the transition's apply lease independently of the setup preview.
	if !same(s, "installV3.previewAndApply.acquires", 2, f.acquires - acquires) ||
	   !same(s, "installV3.previewAndApply.releases", 2, f.releases - releases) {
		return 0, .None, false
	}
	status := local.apply(&f.root, &f.workspace, {verb = .Status}, nil)
	if !check_outcome(s, status, .None, .Allow, .Committed, "installV3.reread") ||
	   !same(s, "installV3.reread.state", d.committed, status.state) ||
	   !same(s, "installV3.reread.transaction", dd.ID{0 = 1}, status.transaction) ||
	   !same(s, "installV3.reread.consumes", 1, f.consumes) || !check_lease(f) {
		return 0, .None, false
	}
	raw: Record_Bytes
	read_record(f, &raw) or_return
	actual := read_inventory(f, .Current) or_return
	ready := committed_record(d, &raw, actual) or_return
	if !same(s, "installV3.created.control", f.control_created, actual.control.id) ||
	   !same(s, "installV3.created.state", f.pending_created, actual.state.id) ||
	   !same(s, "installV3.created.candidate", f.candidate_created, actual.root.id) {
		return 0, .None, false
	}
	for member, i in actual.members {
		found := false
		for created in f.members_created {
			if created == member.id do found = true
		}
		if !same(s, fmt.tprintf("installV3.created.members[%d]", i), true, found) do return 0, .None, false
	}
	for pin, i in f.creation.nodes {
		destination := actual.root.id if i == 0 else actual.members[i - 1].id
		if pin.id == {} || pin.id == destination {
			return 0, .None, fail(s, fmt.tprintf("installV3.creation[%d].id", i),
				"distinct source and destination", [2]dd.Root_ID{pin.id, destination})
		}
	}
	exists := members_on_disk(f, .Current) or_return
	if !same(s, "installV3.exists", u16(0x1ff), exists) ||
	   !same(s, "installV3.record.ready", exists & 0xff, ready) {
		return 0, .None, false
	}
	inv := project_inventory(d, actual) or_return
	d.root_pin, d.sibling_pin = actual.root.id.inode, actual.members[0].id.inode
	d.state.domain, d.state.slot, d.state.opened = .Installed, .Installed, true
	d.state.destination, d.state.installed_sibling = inv.root, inv.sibling
	d.state.placement, d.state.exists = {inv.root, {}}, exists
	d.state.stored = {int(raw.data[RECORD_VERSION]), inv.root, inv.sibling, ready, 0, 0, false}
	if d.state.physical {
		if !same(s, "installV3.previewApplyAndStatus.acquires", 3, f.acquires - acquires) ||
		   !same(s, "installV3.previewApplyAndStatus.releases", 3, f.releases - releases) {
			return 0, .None, false
		}
		d.state.installed = inv
		d.state.apply_tried = true
		d.state.creations = f.controls + f.candidates + f.members + 1 // The named record inode.
		d.state.lease_acquires += f.acquires - acquires - 2 // Preview and Status are controls.
		d.state.lease_releases += f.releases - releases - 2
		d.event.observed = inv
	}
	return 3, .Installed, true
}

@(private)
legacy_status :: proc(d: ^Driver, version: int) -> (index: int, result: Result, success: bool) {
	f := &d.fs
	s := f.site
	original := read_inventory(f, .Current) or_return
	legacy_image(f, version) or_return
	before, after: Record_Bytes
	read_record(f, &before) or_return
	if !same(s, "legacyStatus.version", u8(version), before.data[RECORD_VERSION]) {return 0, .None, false}
	acquires, releases, consumes := f.acquires, f.releases, f.consumes
	out := local.apply(&f.root, &f.workspace, {verb = .Status}, nil)
	d.event.primary, d.event.cleanup = out.primary, out.cleanup
	read_record(f, &after) or_return
	seen := read_inventory(f, .Current) or_return
	if !same(s, "legacyStatus.bytes", before, after) ||
	   !compare_live_inventory(s, "legacyStatus", original, seen) ||
	   !same(s, "legacyStatus.consumes", consumes, f.consumes) ||
	   !same(s, "legacyStatus.acquires", 1, f.acquires - acquires) ||
	   !same(s, "legacyStatus.releases", 1, f.releases - releases) || !check_lease(f) {
		return 0, .None, false
	}
	inv := project_inventory(d, seen) or_return
	if d.state.physical {
		d.event.observed = inv
		d.state.legacy_converted = true
		d.state.lease_acquires += f.acquires - acquires
		d.state.lease_releases += f.releases - releases
	}
	// The encoded legacy format carries no provenance fields. Its implicit
	// absent pins are separate from the independently observed live stamps.
	d.state.stored.version = int(after.data[RECORD_VERSION])
	d.state.stored.node.stamp, d.state.stored.sibling.stamp = {1, 0}, {1, 0}
	if out.primary == .Identity {
		d.state.opened, d.state.blocked = false, true
		for pin, i in ([11]Disk_Pin{seen.control, seen.state, seen.root,
			seen.members[0], seen.members[1], seen.members[2], seen.members[3],
			seen.members[4], seen.members[5], seen.members[6], seen.members[7]}) {
			if pin.stamp.tag != 1 {
				fmt.eprintf("custody trace=%s step=%d legacyStatus version=%d liveIndex=%d id=%v tag=%d digest=%x cleanup=%v\n",
					s.path, s.step, version, i, pin.id, pin.stamp.tag, pin.stamp.digest, out.cleanup)
				break
			}
		}
		return version, .Identity, check_outcome(s, out, .Identity, .Recovery_Required,
			.Recovery_Required, "legacyStatus")
	}
	return version, .Ready, check_outcome(s, out, .None, .Allow, .Committed, "legacyStatus") &&
		same(s, "legacyStatus.state", d.committed, out.state)
}

@(private)
members_on_disk :: proc(f: ^Fixture, slot: dd.Slot) -> (bits: u16, success: bool) {
	app := posix.openat(f.install_fd, local.slot_leaf(slot), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if app < 0 do return 0, fail(f.site, "members.open", "installed directory", posix.errno())
	mask := u16(1 << 8)
	ok := true
	for member, i in MEMBERS {
		buffer: [256]u8
		copy(buffer[:], member.name)
		id, err := named_inode(app, cstring(raw_data(buffer[:])))
		if !same(f.site, member.name, dd.Error.None, err) {
			ok = false
			break
		}
		if id != 0 do mask |= u16(1) << uint(i)
	}
	closed := same(f.site, "members.close", posix.result.OK, posix.close(app))
	return mask, ok && closed
}

@(private)
retire :: proc(d: ^Driver) -> (index: int, result: Result, success: bool) {
	f := &d.fs
	s := f.site
	if d.state.slot != .Installed || !d.state.opened do return 0, .None, fail(s, "swap.slot", Slot.Installed, d.state.slot)
	r := dd.Request{verb = .Uninstall, expect = d.committed}
	previous := f.consumes
	if previous >= len(f.used_nonces) - 1 do return 0, .None, fail(s, "swap.nonce", "unused nonce", previous)
	grant := preview_grant(f, &r, u8(previous + 1)) or_return
	f.stop = .Retired_Current
	o := local.apply(&f.root, &f.workspace, r, &grant)
	f.stop = .None
	if !check_outcome(s, o, .Cancelled, .Unauthorized, .Recovery_Required) ||
	   !same(s, "swap.stop", dd.Slot.Retired_Current, f.seen_stop) ||
	   !same(s, "swap.remaining", bit_set[dd.Slot]{.Current, .Retired_Current}, o.remaining) ||
	   !same(s, "swap.transaction", grant.transaction, o.transaction) ||
	   !same(s, "swap.state", d.committed, o.state) ||
	   !same(s, "swap.consume", previous + 1, f.consumes) || !check_lease(f) {return 0, .None, false}
	d.retirement = o.transaction
	if !observe_placement(d, .Retired) do return 0, .None, false
	wire: Record_Bytes
	read_record(f, &wire) or_return
	if !same(s, "swap.record.version", u8(d.state.stored.version), wire.data[RECORD_VERSION]) {
		return 0, .None, false
	}
	return 0, .Retired, true
}

@(private)
observe_placement :: proc(d: ^Driver, slot: Slot) -> bool {
	f := &d.fs
	s := f.site
	active := dd.Slot.Current if slot == .Installed else dd.Slot.Retired_Current
	other := dd.Slot.Retired_Current if slot == .Installed else dd.Slot.Current
	empty, err := named_inode(f.install_fd, local.slot_leaf(other))
	if !same(s, "placement.empty.lookup", dd.Error.None, err) ||
	   !same(s, "placement.empty.inode", u64(0), empty) {return false}
	disk := disk_pin(s, f.install_fd, local.slot_leaf(active)) or_return
	pin := Pin{d.state.destination.inode, stamp_class(d, "placement.node.stamp", disk.stamp) or_return}
	inode := disk.id.inode
	leaf: cstring = "Noko.app/Contents" if slot == .Installed else ".delivery-retired-current/Contents"
	peer_disk := disk_pin(s, f.install_fd, leaf) or_return
	peer := Pin{d.state.installed_sibling.inode, stamp_class(d, "placement.sibling.stamp", peer_disk.stamp) or_return}
	sibling := peer_disk.id.inode
	if !same(s, "placement.node.inode", d.root_pin, inode) ||
	   !same(s, "placement.sibling.inode", d.sibling_pin, sibling) {return false}
	d.state.slot = slot
	d.state.destination, d.state.installed_sibling = pin, peer
	d.state.placement = {pin, {}} if slot == .Installed else {{}, pin}
	d.state.exists = members_on_disk(f, active) or_return
	return true
}

@(private)
reopen :: proc(d: ^Driver, codec: string) -> (index: int, result: Result, success: bool) {
	f := &d.fs
	s := f.site
	if d.state.opened || d.state.stored.version == 0 {
		return 0, .None, fail(s, "reopen.state", "closed inventory", d.state)
	}
	if !same(s, "reopen.close", dd.Error.None, local.root_close(&f.root)) || !open_root(f) {
		return 0, .None, false
	}
	// A rejected read must not inherit the preceding successful record size.
	d.event.bytes = 0
	if codec != "exact" {return malformed_reopen(d, codec)}
	out: dd.Outcome
	if d.state.slot == .Retired {
		step: dd.Step
		step, out = local.install_preview(&f.root, &f.workspace, {
			verb = .Recover, expect = d.committed, transaction = d.retirement,
		})
		if !same(s, "reopen.effect", dd.Effect.Preview, step.change.effect) {return 0, .None, false}
	} else {
		out = local.apply(&f.root, &f.workspace, {verb = .Status}, nil)
	}
	publication := dd.Publication.Recovery_Required if d.state.slot == .Retired else .Committed
	if !check_outcome(s, out, .None, .Allow, publication) ||
	   !same(s, "reopen.state", d.committed, out.state) ||
	   !observe_placement(d, d.state.slot) || !check_lease(f) {return 0, .None, false}
	wire: Record_Bytes
	read_record(f, &wire) or_return
	if wire.data[RECORD_VERSION] == 3 {d.event.bytes = wire.length}
	d.event.primary, d.event.cleanup = out.primary, out.cleanup
	d.state.opened = true
	return d.state.stored.pending, .Reopened, true
}

@(private)
refuse_upgrade :: proc(d: ^Driver) -> (index: int, result: Result, success: bool) {
	f := &d.fs
	s := f.site
	r := dd.Request{verb = .Uninstall, expect = d.committed}
	_ = preview_grant(f, &r, 2) or_return
	before, after: Record_Bytes
	read_record(f, &before) or_return
	calls := f.consumes
	out := local.apply(&f.root, &f.workspace, r, nil)
	read_record(f, &after) or_return
	ok := check_outcome(s, out, .Authority, .Unauthorized, .Unchanged) &&
		same(s, "upgrade.consumes", calls, f.consumes) &&
		same(s, "upgrade.record", before, after) && check_lease(f)
	return -1, .Unauthorized, ok
}

@(private)
inverse_move :: proc(d: ^Driver) -> (index: int, result: Result, success: bool) {
	f := &d.fs
	s := f.site
	if d.state.slot != .Retired || !d.state.opened || d.state.retirement_receipt != 0 {
		return 0, .None, fail(s, "inverseMove.state", "open pre-receipt retirement", d.state.slot)
	}
	before: Record_Bytes
	read_record(f, &before) or_return
	txn := d.retirement
	if !same(s, "inverseMove.before.version", u8(3), before.data[RECORD_VERSION]) ||
	   !same(s, "inverseMove.before.sequence", d.committed.sequence,
		record_number(before.data[RECORD_STATE + 16:RECORD_STATE + 24])) ||
	   string(before.data[RECORD_RECEIPT:RECORD_RECEIPT + len(txn)]) == string(txn[:]) ||
	   !same(s, "inverseMove.before.journal", string(txn[:]),
		string(before.data[RECORD_JOURNAL:RECORD_JOURNAL + len(txn)])) {
		return 0, .None, fail(s, "inverseMove.before.receipt", "matching uncommitted journal", txn)
	}
	retired := read_inventory(f, .Retired_Current) or_return
	r := dd.Request{verb = .Recover, expect = d.committed, transaction = txn}
	step, preview := local.install_preview(&f.root, &f.workspace, r)
	if !check_outcome(s, preview, .None, .Allow, .Recovery_Required, "inverseMove.preview") ||
	   !same(s, "inverseMove.preview.effect", dd.Effect.Preview, step.change.effect) ||
	   !same(s, "inverseMove.preview.first", dd.Effect.Move_Exclusive, step.preview[0].effect) ||
	   !same(s, "inverseMove.preview.source", dd.Slot.Retired_Current, step.preview[0].source) ||
	   !same(s, "inverseMove.preview.destination", dd.Slot.Current, step.preview[0].destination) ||
	   step.review == {} || f.consumes >= len(f.used_nonces) - 1 {return 0, .None, false}
	r.review = step.review
	previous := f.consumes
	grant := dd.Grant{
		caller = CALLER, run = RUN, nonce = {0 = u8(previous + 1)}, root = d.committed.root,
		verb = .Recover, sequence = d.committed.sequence, source = d.committed.current,
		desired = d.committed.current, transaction = txn, review = step.review,
		deadline = max(u64), verified = true,
	}
	out := local.apply(&f.root, &f.workspace, r, &grant)
	restored := read_inventory(f, .Current) or_return
	if !check_outcome(s, out, .None, .Allow, .Unchanged, "inverseMove.apply") ||
	   !same(s, "inverseMove.transaction", txn, out.transaction) ||
	   !same(s, "inverseMove.state", d.committed, out.state) ||
	   !same(s, "inverseMove.consumes", previous + 1, f.consumes) ||
	   !same(s, "inverseMove.control", retired.control, restored.control) ||
	   !same(s, "inverseMove.root", retired.root, restored.root) ||
	   !same(s, "inverseMove.members", retired.members, restored.members) ||
	   !observe_placement(d, .Installed) || !check_lease(f) {return 0, .None, false}
	status := local.apply(&f.root, &f.workspace, {verb = .Status}, nil)
	return 0, .Restored, check_outcome(s, status, .None, .Allow, .Committed, "inverseMove.reread") &&
		same(s, "inverseMove.reread.state", d.committed, status.state) && check_lease(f)
}

@(private)
foreign_control :: proc(d: ^Driver) -> (index: int, result: Result, success: bool) {
	f := &d.fs
	s := f.site
	if !stage_tree(f) || !bind_and_seal(f) do return 0, .None, false
	r := dd.Request{verb = .Install, expect = {root = f.root_id}, bundle = BUNDLE}
	grant := preview_grant(f, &r, 1) or_return
	fd := new_dir(s, f.install_fd, ".delivery-control") or_return
	before := fd_identity(fd)
	marked := set_foreign(s, fd)
	closed := same(s, "foreignControl.close", posix.result.OK, posix.close(fd))
	if !marked || !closed do return 0, .None, false
	acquires, releases := f.acquires, f.releases
	out := local.apply(&f.root, &f.workspace, r, &grant)
	d.event.primary, d.event.cleanup = out.primary, out.cleanup
	if !check_outcome(s, out, .Identity, .Recovery_Required, .Recovery_Required, "foreignControl.apply") ||
	   !same(s, "foreignControl.remaining", bit_set[dd.Slot]{}, out.remaining) ||
	   !same(s, "foreignControl.consumes", 0, f.consumes) ||
	   !same(s, "foreignControl.controlCreations", 0, f.controls) ||
	   !same(s, "foreignControl.pendingCreations", 0, f.pendings) ||
	   !same(s, "foreignControl.candidateCreations", 0, f.candidates) ||
	   !same(s, "foreignControl.memberCreations", 0, f.members) ||
	   !same(s, "foreignControl.acquires", 1, f.acquires - acquires) ||
	   !same(s, "foreignControl.releases", 1, f.releases - releases) || !check_lease(f) {
		return 0, .None, false
	}
	for leaf in ([4]cstring{".delivery-control", STATE_RECORD, "Noko.app", ".delivery-candidate"}) {
		inode, err := named_inode(f.install_fd, leaf)
		expected_inode := before.inode if string(leaf) == ".delivery-control" else 0
		if !same(s, "foreignControl.lookup", dd.Error.None, err) ||
		   !same(s, string(leaf), expected_inode, inode) {return 0, .None, false}
	}
	d.state.apply_tried = true
	d.state.lease_acquires += f.acquires - acquires
	d.state.lease_releases += f.releases - releases
	// No accepted control pin and no installed tree were produced.
	return 3, .Identity, true
}
