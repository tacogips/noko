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
compare_state :: proc(s: Site, a, b: Projection) -> bool {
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
		same(s, "s.blocked", a.blocked, b.blocked)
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
		input := row.event.input
		if input.op == .crash &&
		   !same(s, "last.arg", input.arg, fmt.tprintf("%v", driver.state.save)) {return false}
		index, result := previous.index, previous.result
		if !((driver.state.blocked || driver.state.stored.complete) && input == previous.input) {
			index, result = advance(driver, input) or_return
		}
		previous = {input, index, result}
		if !same(s, "last.index", row.event.index, index) ||
		   !same(s, "last.result", row.event.result, result) ||
		   !compare_state(s, row.projection, driver.state) {return false}
	}
	return true
}

// Status reopens the actual control directory and state-file descriptors.
// A stable foreign xattr is placed on precisely the selected object.
@(private)
observe_public :: proc(s: Site, input: Input) -> (index: int, result: Result, success: bool) {
	if input.first != input.second ||
	   (input.first != NO_READ && (input.first.names != "foreign" || !input.first.acl_absent ||
	    input.first.probe != "value" || input.first.length != 1 || input.first.digest != 1)) {
		return 0, .None, fail(s, "last.first/second", "metadata reads representable by stable public fixtures",
			[2]Read{input.first, input.second})
	}
	path_buffer: [1024]u8
	path := scratch_path(s, &path_buffer) or_return
	f := Fixture{site = s, scratch = -1, workspace_fd = -1, store_fd = -1, install_fd = -1, stage_fd = -1}
	ok := init_fixture(&f, path) && stage_tree(&f) && bind_and_seal(&f)
	if ok {index, result, ok = observe_control_or_state(&f, input)}
	clean := close_fixture(&f, path)
	return index, result, ok && clean
}

@(private)
observe_control_or_state :: proc(f: ^Fixture, input: Input) -> (index: int, result: Result, success: bool) {
	s := f.site
	receipt := install(f) or_return
	leaf: cstring = ".delivery-control" if input.arg == "Control" else STATE_RECORD
	before, io_error := named_inode(f.install_fd, leaf)
	if !same(s, "metadata.before.lookup", dd.Error.None, io_error) || before == 0 {
		return 0, .None, fail(s, "metadata.before.inode", "named control or state", before)
	}
	fd := root_file(f, leaf) or_return
	foreign_attr := input.first.names == "foreign"
	ok := true
	if foreign_attr {
		ok = set_foreign(s, fd)
	} else {
		n := get_xattr(i32(fd), "com.apple.provenance", nil, 0, 0, 0)
		why := posix.errno()
		ok = same(s, "metadata.fixture.probe", -1, n) &&
			same(s, "metadata.fixture.errno", i32(93), i32(why))
	}
	closed := same(s, "metadata.close", posix.result.OK, posix.close(fd))
	if !ok || !closed {return 0, .None, false}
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
	return 1, .Observed, check_outcome(s, out, .None, .Allow, .Committed) &&
		same(s, "metadata.status.state", receipt, out.state)
}
