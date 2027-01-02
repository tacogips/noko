// Release approval decisions. Stored intent alone grants nothing. A receipt is
// added only over fresh matching evidence and removed only by its own key.
// Contract: docs/migration/noko-durable-local-plugin-config.md
package pluginpolicy

import "base:runtime"
import "core:slice"
import "core:strings"

Kind :: enum u8 {
	Unsandboxed,
	Egress,
}

// What the installation adapter could establish about one release.
Proof :: enum u8 {
	Unproven,
	Proven,
	Shadowed,
	Changed,
}

Identity :: struct {
	registry, plugin, version, target, artifact_sha256: string,
}

// Borrowed, and only meaningful while the adapter holds its locks.
Found :: struct {
	proof:       Proof,
	identity:    Identity,
	tree_digest: string,
}

Receipt :: struct {
	identity:    Identity,
	tree_digest: string,
	approved_at: string,
	kind:        Kind,
	hosts:       []string,
}

// The write intent. drop is an index into the given receipts or NO_DROP.
NO_DROP :: -1

Change :: struct {
	drop: int,
	add:  bool,
}

release_edit :: proc(r: Request) -> bool {
	return (r.op == .Set_Sandbox && r.has_release) || r.op == .Set_Egress
}

revoking :: proc(r: Request) -> bool {
	return (r.op == .Set_Sandbox && r.enabled) || (r.op == .Set_Egress && r.clear)
}

kind_of :: proc(r: Request) -> Kind {
	return r.op == .Set_Egress ? .Egress : .Unsandboxed
}

// The plugin part of an admitted PLUGIN@SEMVER+sha256:HEX.
release_plugin :: proc(release: string) -> string {
	for i in 0 ..< len(release) {
		if release[i] == '@' {return release[:i]}
	}
	return ""
}

// Exact textual equality, including build metadata and digest spelling.
names_release :: proc(identity: Identity, release: string) -> bool {
	parts := [?]string{identity.plugin, "@", identity.version, "+sha256:", identity.artifact_sha256}
	rest := release
	for part in parts {
		if len(rest) < len(part) || rest[:len(part)] != part {return false}
		rest = rest[len(part):]
	}
	return len(rest) == 0
}

// The one decision for a grant or a revocation. A refusal changes nothing.
decide_release :: proc(receipts: []Receipt, r: Request, found: Found) -> (change: Change, refusal: Refusal) {
	change.drop = NO_DROP
	if refusal = admit(r); refusal != .None {return}
	if !release_edit(r) {return change, .Usage}
	kind := kind_of(r)
	matches, index := 0, NO_DROP
	for receipt, i in receipts {
		if receipt.kind == kind && names_release(receipt.identity, r.operand) {
			matches += 1
			index = i
		}
	}
	if revoking(r) {
		if matches != 1 {return change, kind == .Egress ? .Egress_Revocation : .Sandbox_Revocation}
		change.drop = index
		return
	}
	unproven: Refusal = kind == .Egress ? .Egress_Approval : .Sandbox_Approval
	switch found.proof {
	case .Unproven:
		return change, unproven
	case .Shadowed:
		return change, .Project_Shadow
	case .Changed:
		if MUTANT != "stale_tree" {return change, .Release_Changed}
	case .Proven:
	}
	if !names_release(found.identity, r.operand) {return change, unproven}
	if matches > 1 {return change, .Release_Conflict}
	if matches == 1 {
		old := receipts[index].identity
		if old.registry != found.identity.registry || old.target != found.identity.target {
			return change, .Release_Conflict
		}
		change.drop = index
	}
	change.add = true
	return
}

// Lowercase, sorted and unique copies of admitted hosts, owned by the caller.
normalize_hosts :: proc(hosts: []string, allocator: runtime.Allocator) -> (out: []string, err: runtime.Allocator_Error) {
	list := make([]string, len(hosts), allocator) or_return
	for host, i in hosts {
		lowered, clone_err := strings.clone(host, allocator)
		if clone_err != nil {
			destroy_hosts(list, allocator)
			return nil, clone_err
		}
		bytes := transmute([]u8)lowered
		for &b in bytes {
			if b >= 'A' && b <= 'Z' {b += 'a' - 'A'}
		}
		list[i] = lowered
	}
	slice.sort(list)
	kept := 0
	for host in list {
		if kept > 0 && list[kept - 1] == host {
			delete(host, allocator)
			continue
		}
		list[kept] = host
		kept += 1
	}
	// The unused tail must not keep freed or duplicated strings.
	for i in kept ..< len(list) {list[i] = ""}
	return list[:kept], nil
}

destroy_hosts :: proc(hosts: []string, allocator: runtime.Allocator) {
	for host in hosts {delete(host, allocator)}
	delete(hosts, allocator)
}
