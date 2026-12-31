#+build darwin
package pluginpolicy_local

import "base:runtime"
import policy ".."
import reg "../../pluginregistry"
import registry "../../pluginregistry/local"

// An established release has a verified installed tree and user-owned
// receipts for that exact identity. Hosts borrow the receipt document.
Inspect_Release :: struct {
	verified, unsandboxed: bool,
	egress: []string,
}

Inspect_Release_Use :: proc(user: rawptr, result: Inspect_Release) -> bool

@(private)
Release_Inspection :: struct {
	version: string,
	receipts: []policy.Receipt,
	user: rawptr,
	use: Inspect_Release_Use,
	err: Error,
}

@(private)
inspect_release_found :: proc(user: rawptr, proof: registry.Proof, identity: reg.Release_Identity, tree: string, held: registry.Held) {
	request := (^Release_Inspection)(user)
	result: Inspect_Release
	if proof == .Proven && identity.version == request.version {
		current, status := registry.still_proven(held)
		if status != .Ok {request.err = storage_error(status); return}
		if current {
			result.verified = true
			for receipt in request.receipts {
				if receipt.identity != policy.Identity(identity) || receipt.tree_digest != tree {continue}
				switch receipt.kind {
				case .Unsandboxed: result.unsandboxed = true
				case .Egress: result.egress = receipt.hosts
				}
			}
		}
	}
	if !request.use(request.user, result) {request.err = .Memory}
}

// Project documents cannot confer a release exception. The same inert release
// verifier used by the policy CLI checks the selected user registration and
// project shadowing. The grant proof is held only through this callback.
inspect_release :: proc(roots: Roots, id, version: string, a: runtime.Allocator, user: rawptr, use: Inspect_Release_Use) -> Error {
	if use == nil {return .Invalid_Registry}
	work: Path
	resolve_work(roots.work, &work) or_return
	doc := load(roots, .User, a) or_return
	defer destroy_table(doc, a)
	exec := exec_table(doc) or_return
	stored := stored_receipts(exec, a) or_return
	defer destroy_stored(&stored)
	request := Release_Inspection{version = version, receipts = stored.receipts[:], user = user, use = use}
	status := registry.with_grant(roots.home, path_text(&work), id, false, &request, inspect_release_found, a)
	if status != .Ok {return storage_error(status)}
	return request.err
}
