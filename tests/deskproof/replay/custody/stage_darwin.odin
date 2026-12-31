#+build darwin
package custody

import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
read_stage :: proc(d: ^Driver, input: Input) -> (index: int, result: Result, success: bool) {
	s := d.fs.site
	if d.state.domain != .None {
		return 0, .None, fail(s, "sealRead.domain", Domain.None, d.state.domain)
	}
	if !one_of(input.arg, {"absent", "none", "exact", "staleStore", "bundle"}) {
		return 0, .None, fail(s, "sealRead.fixture", "externally representable stage evidence", input.arg)
	}
	buffer: [1024]u8
	path := scratch_path(s, &buffer) or_return
	f := Fixture{site = s, scratch = -1, workspace_fd = -1, store_fd = -1, install_fd = -1, stage_fd = -1}
	ok := init_fixture(&f, path) && stage_tree(&f)
	if ok {result, ok = probe_copy_source(&f, &d.state, input)}
	clean := close_fixture(&f, path)
	return input.index, result, ok && clean
}

// The only public consumer of the private seal reader is the install copy.
// Probe on a disposable root and stop at the first candidate cancellation check.
@(private)
probe_copy_source :: proc(f: ^Fixture, state: ^Projection, input: Input) -> (result: Result, success: bool) {
	s := f.site
	if !same(s, "sealRead.bind", dd.Error.None, local.workspace_bind_stage_metadata(&f.workspace, &f.store)) {
		return .None, false
	}
	has_evidence := input.arg != "absent" && input.arg != "none"
	focus, peer := f.creation.nodes[0], f.creation.nodes[1]
	if input.index == 1 {focus, peer = f.creation.nodes[1], f.creation.nodes[0]}
	tag := u8(1) if input.arg == "absent" else 2
	if !same(s, "sealRead.fixture.node.tag", tag, focus.stamp.tag) ||
	   !same(s, "sealRead.fixture.sibling.tag", u8(1), peer.stamp.tag) {
		return .None, false
	}
	if has_evidence {
		err := seal_tree(f, &f.workspace) or_return
		if !same(s, "sealRead.fixture.seal", dd.Error.None, err) do return .None, false
	}
	if input.arg == "staleStore" {
		err := posix.renameat(f.scratch, "store", f.scratch, "moved-store")
		if !same(s, "sealRead.fixture.moveStore", posix.result.OK, err) do return .None, false
	}
	pin := BUNDLE_OTHER if input.arg == "bundle" else BUNDLE
	request := dd.Request{verb = .Install, expect = {root = f.root_id}, bundle = pin}
	grant := preview_grant(f, &request, 1) or_return
	f.stop = .Candidate
	out := local.apply(&f.root, &f.workspace, request, &grant)
	f.stop = .None
	if !same(s, "sealRead.transaction", grant.transaction, out.transaction) ||
	   !same(s, "sealRead.state", request.expect, out.state) ||
	   !same(s, "sealRead.consume", 1, f.consumes) ||
	   !check_lease(f) {return .None, false}
	if out.primary == .Identity {
		return .Identity, check_outcome(s, out, .Identity, .Recovery_Required, .Recovery_Required) &&
			same(s, "sealRead.refusal.candidates", 0, f.candidates) &&
			same(s, "sealRead.refusal.members", 0, f.members)
	}
	if !check_outcome(s, out, .Cancelled, .Unauthorized, .Recovery_Required) ||
	   !same(s, "sealRead.stop", dd.Slot.Candidate, f.seen_stop) ||
	   !same(s, "sealRead.candidates", 1, f.candidates) ||
	   !same(s, "sealRead.members", 0, f.members) {return .None, false}
	state.domain = .StageRoot if input.index == 0 else .StageMember
	state.slot = .Stage
	state.source = {1, {int(focus.stamp.tag), int(focus.stamp.tag == 2)}}
	state.source_sibling = {2, {int(peer.stamp.tag), int(peer.stamp.tag == 2)}}
	if has_evidence {state.seal = {1, 1, 2, state.source, state.source_sibling}}
	return .Pinned, true
}
