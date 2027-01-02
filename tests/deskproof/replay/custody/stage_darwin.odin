#+build darwin
package custody

import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
probe_stage :: proc(s: Site, input: Input) -> (result: Result, success: bool) {
	if !one_of(input.arg, {"none", "exact", "staleStore", "bundle"}) {
		return .None, fail(s, "sealRead.fixture", "public copy control", input.arg)
	}
	buffer: [1024]u8
	path := scratch_path(s, &buffer) or_return
	f := Fixture{site = s, scratch = -1, workspace_fd = -1, store_fd = -1, install_fd = -1, stage_fd = -1}
	ok := init_fixture(&f, path) && stage_tree(&f)
	if ok {result, ok = probe_copy_source(&f, input)}
	clean := close_fixture(&f, path)
	return result, ok && clean
}

// The only public consumer of the private seal reader is the install copy.
// This composed control runs on a disposable root. Its copy gate cannot
// supply a sealRead observation for a separate replay history.
@(private)
probe_copy_source :: proc(f: ^Fixture, input: Input) -> (result: Result, success: bool) {
	s := f.site
	if !same(s, "sealRead.bind", dd.Error.None, local.workspace_bind_stage_metadata(&f.workspace, &f.store)) {
		return .None, false
	}
	has_evidence := input.arg != "none"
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
	if !check_outcome(s, out, .Cancelled, .Recovery_Required, .Recovery_Required) ||
	   !same(s, "sealRead.stop", dd.Slot.Candidate, f.seen_stop) ||
	   !same(s, "sealRead.candidates", 1, f.candidates) ||
	   !same(s, "sealRead.members", 0, f.members) {return .None, false}
	return .Pinned, true
}
