#+build darwin
package custody

import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
Driver :: struct {
	fs: Fixture,
	state: Projection,
	committed: dd.State,
	retirement: dd.ID,
	root_pin, sibling_pin: u64,
}

@(private)
advance :: proc(d: ^Driver, input: Input) -> (index: int, result: Result, success: bool) {
	s := d.fs.site
	#partial switch input.op {
	case .init: return 0, .None, true
	case .observe: return observe_public(s, input)
	case .sealRead: return read_stage(d, input)
	case .inventory: return inventory(d, input.index)
	case .swap: return retire(d)
	case .crash:
		if !d.state.opened do return 0, .None, fail(s, "crash.opened", true, false)
		if !same(s, "crash.close", dd.Error.None, local.root_close(&d.fs.root)) {return 0, .None, false}
		d.state.opened = false
		return d.state.stored.pending, .Closed, true
	case .reopen: return reopen(d, input.arg)
	case .save:
		if input.arg == "upgrade" && input.index == -1 do return refuse_upgrade(d)
	}
	return 0, .None, fail(s, "last.op", "publicly observable custody cut", input.op)
}

@(private)
check_outcome :: proc(s: Site, o: dd.Outcome, primary: dd.Error, decision: dd.Decision, publication: dd.Publication) -> bool {
	return same(s, "outcome.primary", primary, o.primary) &&
		same(s, "outcome.cleanup", dd.Error.None, o.cleanup) &&
		same(s, "outcome.decision", decision, o.decision) &&
		same(s, "outcome.publication", publication, o.publication)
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
	want := dd.State{root = f.root_id, sequence = 1, current = BUNDLE}
	ok := check_outcome(s, o, .None, .Allow, .Committed) &&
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
	f := &d.fs
	s := f.site
	if d.state.slot != .None {
		return 0, .None, fail(s, "inventory.version/slot", "empty native installation", [2]int{version, int(d.state.slot)})
	}
	if !stage_tree(f) || !bind_and_seal(f) {
		return 0, .None, false
	}
	d.committed = install(f) or_return
	if version < 3 {legacy_image(f, version) or_return}
	return inventory_projection(d)
}

@(private)
observed_pin :: proc(s: Site, dir: posix.FD, leaf: cstring, class: int) -> (value: Pin, inode: u64, success: bool) {
	fd := posix.openat(dir, leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return {}, 0, fail(s, string(leaf), "installed inventory member", posix.errno())
	id := fd_identity(fd)
	info: [4096]u8
	n := get_xattr(i32(fd), "com.apple.provenance", raw_data(info[:]), len(info), 0, 0)
	why := posix.errno()
	if !same(s, "inventory.member.close", posix.result.OK, posix.close(fd)) {return {}, 0, false}
	if id == {} do return {}, 0, fail(s, "inventory.member.id", "named inode", id)
	if n == -1 && i32(why) == 93 do return {class, {1, 0}}, id.inode, true
	if n > 0 && n <= len(info) do return {class, {2, 1}}, id.inode, true
	return {}, 0, fail(s, "inventory.provenance", "absent or nonempty bounded attribute", n)
}

@(private)
inventory_projection :: proc(d: ^Driver) -> (index: int, result: Result, success: bool) {
	f := &d.fs
	s := f.site
	status := local.apply(&f.root, &f.workspace, {verb = .Status}, nil)
	if !check_outcome(s, status, .None, .Allow, .Committed) ||
	   !same(s, "inventory.status.state", d.committed, status.state) || !check_lease(f) {
		return 0, .None, false
	}
	raw: Record_Bytes
	read_record(f, &raw) or_return
	node := Pin{}
	peer := Pin{}
	node, d.root_pin = observed_pin(s, f.install_fd, "Noko.app", 1) or_return
	peer, d.sibling_pin = observed_pin(s, f.install_fd, "Noko.app/Contents", 2) or_return
	src, src_error := named_inode(f.stage_fd, "Noko.app")
	if !same(s, "inventory.source.lookup", dd.Error.None, src_error) || src == 0 || src == d.root_pin {
		return 0, .None, fail(s, "inventory.freshInode", "different source and destination inodes", [2]u64{src, d.root_pin})
	}
	exists := members_on_disk(f, .Current) or_return
	version := int(raw.data[RECORD_VERSION])
	d.state = {
		domain = .Installed, slot = .Installed, opened = true,
		destination = node, installed_sibling = peer, placement = {node, {}},
		exists = exists, stored = {version = version, node = node, sibling = peer, ready = exists & 0xff},
	}
	return version, .Ready, true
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
	grant := preview_grant(f, &r, 2) or_return
	f.stop = .Retired_Current
	o := local.apply(&f.root, &f.workspace, r, &grant)
	f.stop = .None
	if !check_outcome(s, o, .Cancelled, .Unauthorized, .Recovery_Required) ||
	   !same(s, "swap.stop", dd.Slot.Retired_Current, f.seen_stop) ||
	   !same(s, "swap.remaining", bit_set[dd.Slot]{.Current, .Retired_Current}, o.remaining) ||
	   !same(s, "swap.transaction", grant.transaction, o.transaction) ||
	   !same(s, "swap.state", d.committed, o.state) ||
	   !same(s, "swap.consume", 2, f.consumes) || !check_lease(f) {return 0, .None, false}
	d.retirement = o.transaction
	if !observe_placement(d, .Retired) do return 0, .None, false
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
	pin, inode := observed_pin(s, f.install_fd, local.slot_leaf(active), 1) or_return
	leaf: cstring = "Noko.app/Contents" if slot == .Installed else ".delivery-retired-current/Contents"
	peer, sibling := observed_pin(s, f.install_fd, leaf, 2) or_return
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
	d.state.opened = true
	return 0, .Reopened, true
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
