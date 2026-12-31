#+build darwin
package custody

import "core:fmt"
import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
compare_pin :: proc(s: Site, field: string, want, got: Pin) -> bool {
	return same(s, fmt.tprintf("%s.inode", field), want.inode, got.inode) &&
		same(s, fmt.tprintf("%s.stamp.tag", field), want.stamp.tag, got.stamp.tag) &&
		same(s, fmt.tprintf("%s.stamp.digest", field), want.stamp.digest, got.stamp.digest)
}

@(private)
compare_record :: proc(s: Site, field: string, want, got: Record) -> bool {
	return same(s, fmt.tprintf("%s.version", field), want.version, got.version) &&
		compare_pin(s, fmt.tprintf("%s.node", field), want.node, got.node) &&
		compare_pin(s, fmt.tprintf("%s.sibling", field), want.sibling, got.sibling) &&
		same(s, fmt.tprintf("%s.ready", field), want.ready, got.ready) &&
		same(s, fmt.tprintf("%s.removed", field), want.removed, got.removed) &&
		same(s, fmt.tprintf("%s.pending", field), want.pending, got.pending) &&
		same(s, fmt.tprintf("%s.complete", field), want.complete, got.complete)
}

@(private)
compare_state :: proc(s: Site, a, b: Projection, current: bool) -> bool {
	return same(s, "s.domain", a.domain, b.domain) &&
		same(s, "s.seal.workspace", a.seal.workspace, b.seal.workspace) &&
		same(s, "s.seal.bundle", a.seal.bundle, b.seal.bundle) &&
		same(s, "s.seal.store", a.seal.store, b.seal.store) &&
		compare_pin(s, "s.seal.node", a.seal.node, b.seal.node) &&
		compare_pin(s, "s.seal.sibling", a.seal.sibling, b.seal.sibling) &&
		compare_pin(s, "s.source", a.source, b.source) &&
		compare_pin(s, "s.sourceSibling", a.source_sibling, b.source_sibling) &&
		compare_pin(s, "s.destination", a.destination, b.destination) &&
		compare_pin(s, "s.installedSibling", a.installed_sibling, b.installed_sibling) &&
		same(s, "s.slot", a.slot, b.slot) &&
		same(s, "s.stagePublished", a.stage_published, b.stage_published) &&
		compare_pin(s, "s.placement[0]", a.placement[0], b.placement[0]) &&
		compare_pin(s, "s.placement[1]", a.placement[1], b.placement[1]) &&
		compare_record(s, "s.stored", a.stored, b.stored) &&
		compare_record(s, "s.staged", a.staged, b.staged) &&
		same(s, "s.save", a.save, b.save) &&
		same(s, "s.exists", a.exists, b.exists) &&
		same(s, "s.opened", a.opened, b.opened) &&
		same(s, "s.synced", a.synced, b.synced) &&
		same(s, "s.sawResume", a.saw_resume, b.saw_resume) &&
		same(s, "s.substituted", a.substituted, b.substituted) &&
		same(s, "s.blocked", a.blocked, b.blocked) &&
		(!current || (same(s, "s.physical", a.physical, b.physical) &&
		 compare_inventory(s, "s.installed", a.installed, b.installed) &&
		 same(s, "s.creations", a.creations, b.creations) &&
		 same(s, "s.leaseAcquires", a.lease_acquires, b.lease_acquires) &&
		 same(s, "s.leaseReleases", a.lease_releases, b.lease_releases) &&
		 same(s, "s.retirementReceipt", a.retirement_receipt, b.retirement_receipt) &&
		 same(s, "s.applyTried", a.apply_tried, b.apply_tried) &&
		 same(s, "s.legacyConverted", a.legacy_converted, b.legacy_converted)))
}

@(private)
compare_inventory :: proc(s: Site, field: string, a, b: Inventory) -> bool {
	if !compare_pin(s, fmt.tprintf("%s.control", field), a.control, b.control) ||
	   !compare_pin(s, fmt.tprintf("%s.state", field), a.state, b.state) ||
	   !compare_pin(s, fmt.tprintf("%s.root", field), a.root, b.root) ||
	   !compare_pin(s, fmt.tprintf("%s.sibling", field), a.sibling, b.sibling) ||
	   !same(s, fmt.tprintf("%s.members.length", field), a.count, b.count) {return false}
	for pin, i in a.members {
		if !compare_pin(s, fmt.tprintf("%s.members[%d]", field, i), pin, b.members[i]) do return false
	}
	return true
}

@(private)
compare_event :: proc(s: Site, a, b: Event, current: bool) -> bool {
	return same(s, "last.input", a.input, b.input) &&
		same(s, "last.index", a.index, b.index) &&
		same(s, "last.result", a.result, b.result) &&
		(!current || (same(s, "last.primary", a.native.primary, b.native.primary) &&
		 same(s, "last.cleanup", a.native.cleanup, b.native.cleanup) &&
		 same(s, "last.codec", a.native.codec, b.native.codec) &&
		 same(s, "last.bytes", a.native.bytes, b.native.bytes) &&
		 compare_inventory(s, "last.observed", a.native.observed, b.native.observed) &&
		 same(s, "last.observedStamp.tag", a.native.observed_stamp.tag, b.native.observed_stamp.tag) &&
		 same(s, "last.observedStamp.digest", a.native.observed_stamp.digest, b.native.observed_stamp.digest)))
}

@(private)
replay :: proc(path: string, states: []State) -> bool {
	s := Site{path, 0}
	path_buffer: [1024]u8
	dir := scratch_path(s, &path_buffer) or_return
	driver := Driver{fs = Fixture{site = s, scratch = -1, workspace_fd = -1,
		store_fd = -1, install_fd = -1, stage_fd = -1}}
	ok := init_fixture(&driver.fs, dir) && replay_steps(&driver, path, states)
	clean := close_fixture(&driver.fs, dir)
	return ok && clean
}

@(private)
replay_steps :: proc(driver: ^Driver, path: string, states: []State) -> bool {
	previous: Event
	for row, i in states {
		s := Site{path, i}
		driver.fs.site = s
		if i == 0 {
			// The initial relation selects the physical or historical driver mode.
			driver.state.physical = row.projection.physical
		}
		next := previous
		if row.dispatched {
			input := row.event.input
			if input.op == .crash &&
			   !same(s, "last.arg", input.arg, fmt.tprintf("%v", driver.state.save)) {return false}
			driver.event = {}
			index, result := advance(driver, input) or_return
			next = {input, index, result, driver.event}
		} else if !(driver.state.blocked || driver.state.stored.complete) {
			return fail(s, "dispatched", "operation in a nonterminal state", false)
		} else if !check_lease(&driver.fs) {return false}
		if !compare_event(s, row.event, next, row.current) ||
		   !compare_state(s, row.projection, driver.state, row.current) {return false}
		previous = next
	}
	return true
}

// Status reopens the actual control directory and state-file descriptors.
// A stable foreign xattr is placed on precisely the selected object.
@(private)
observe_public :: proc(d: ^Driver, input: Input) -> (index: int, result: Result, success: bool) {
	s := d.fs.site
	read := input.first
	if read != input.second || !read.acl_absent ||
	   !one_of(read.names, {"none", "provenance", "foreign", "extra"}) ||
	   (read != NO_READ && (read.probe != "value" || read.length == 0 || read.digest == 0)) {
		return 0, .None, fail(s, "observe.samples", "private observe_provenance sample boundary required",
			[2]Read{input.first, input.second})
	}
	path_buffer: [1024]u8
	path := scratch_path(s, &path_buffer) or_return
	f := Fixture{site = s, scratch = -1, workspace_fd = -1, store_fd = -1, install_fd = -1, stage_fd = -1}
	ok := init_fixture(&f, path) && stage_tree(&f) && bind_and_seal(&f)
	if ok {index, result, ok = observe_control_or_state(d, &f, input)}
	clean := close_fixture(&f, path)
	return index, result, ok && clean
}

@(private)
observe_control_or_state :: proc(d: ^Driver, f: ^Fixture, input: Input) -> (index: int, result: Result, success: bool) {
	s := f.site
	receipt := install(f) or_return
	leaf: cstring = ".delivery-control" if input.arg == "Control" else STATE_RECORD
	before, io_error := named_inode(f.install_fd, leaf)
	if !same(s, "metadata.before.lookup", dd.Error.None, io_error) || before == 0 {
		return 0, .None, fail(s, "metadata.before.inode", "named control or state", before)
	}
	fd := root_file(f, leaf) or_return
	requested := input.first
	foreign_attr := one_of(requested.names, {"foreign", "extra"})
	stamp, ok := read_stamp(s, fd, string(leaf))
	class: Stamp
	if ok {
		if foreign_attr {
			want_tag := u8(1) if requested.names == "foreign" else 2
			ok = same(s, "observe.foreign.fixture.provenanceTag", want_tag, stamp.tag) && set_foreign(s, fd)
		} else if requested == NO_READ {
			ok = same(s, "observe.absent.fixture.provenanceTag", u8(1), stamp.tag)
		} else {
			n := get_xattr(i32(fd), "com.apple.provenance", nil, 0, 0, 0)
			ok = same(s, "observe.present.fixture.provenanceTag", u8(2), stamp.tag) &&
				same(s, "observe.present.fixture.length", requested.length, n)
		}
	}
	closed := same(s, "metadata.close", posix.result.OK, posix.close(fd))
	if !ok || !closed {return 0, .None, false}
	if !foreign_attr {
		class = stamp_class(d, "observe.stamp", stamp) or_return
		if !same(s, "observe.fixture.digestClass", requested.digest, class.digest) {return 0, .None, false}
	}
	calls := f.consumes
	out := local.apply(&f.root, &f.workspace, {verb = .Status}, nil)
	after, after_error := named_inode(f.install_fd, leaf)
	if !same(s, "metadata.after.lookup", dd.Error.None, after_error) ||
	   !same(s, "metadata.after.inode", before, after) ||
	   !same(s, "metadata.consumes", calls, f.consumes) || !check_lease(f) {
		return 0, .None, false
	}
	if foreign_attr {
		return 0, .Identity, check_outcome(s, out, .Identity, .Recovery_Required, .Recovery_Required)
	}
	d.event.observed_stamp = class
	return class.tag, .Observed, check_outcome(s, out, .None, .Allow, .Committed) &&
		same(s, "metadata.status.state", receipt, out.state)
}
