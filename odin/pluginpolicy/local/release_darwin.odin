#+build darwin
// Release grants and revocations. A read-only preflight runs first and creates
// nothing. Only then are locks taken and every input decided again.
package pluginpolicy_local

import "base:runtime"
import "core:sys/posix"
import "core:time"
import policy ".."
import reg "../../pluginregistry"
import registry "../../pluginregistry/local"

@(private)
Release_Run :: struct {
	request:       policy.Request,
	expected:      Snapshot,
	target, other: Path,
	hosts:         []string,
	commit:        bool,
	refusal:       policy.Refusal,
	err:           Error,
	allocator:     runtime.Allocator,
}

@(private)
storage_error :: proc(status: reg.Status) -> Error {
	#partial switch status {
	case .Ok:
		return .None
	case .Unsafe:
		return .Unsafe_Storage
	case .Journal:
		return .Recovery_Required
	case .Invalid_Document, .Unsupported_Version, .Limit:
		return .Invalid_Registry
	case .Invalid_Directory:
		return .Invalid_Root
	case .Busy:
		return .Busy
	case .Stale:
		return .Stale
	case .Uncertain:
		return .Uncertain
	case .Memory:
		return .Memory
	}
	return .IO
}

// An existing config lock must be a private single-link file of the caller.
@(private)
lock_sound :: proc(dir: i32) -> Error {
	_, found, ok := named_meta(dir, LOCK_NAME)
	if !ok {return .IO}
	if !found {return .None}
	fd := i32(posix.openat(posix.FD(dir), LOCK_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return .Unsafe_Path}
	defer close_fd(fd)
	if _, private := file_private(fd); !private {return .Unsafe_Path}
	return .None
}

// Decide over one held layer and, at the commit stage, publish the result.
@(private)
decide_layer :: proc(run: ^Release_Run, dir: i32, found: policy.Found, held: registry.Held) -> (err: Error) {
	a := run.allocator
	current := read_layer(dir, a) or_return
	defer destroy_snapshot(&current)
	doc := parse_document(current.stamp.content, a) or_return
	defer destroy_table(doc, a)
	// Every setting and receipt of the layer must be understood before a write.
	settings := extract(doc, a) or_return
	policy.destroy_settings(&settings, a)
	exec := exec_table(doc) or_return
	stored := stored_receipts(exec, a) or_return
	defer destroy_stored(&stored)

	change, refusal := policy.decide_release(stored.receipts[:], run.request, found)
	run.refusal = refusal
	if refusal != .None || !run.commit {return .None}

	added := policy.Receipt{kind = policy.kind_of(run.request)}
	stamp: [40]u8
	if change.add {
		nanos := time.time_to_unix_nano(time.now())
		added.identity = found.identity
		added.tree_digest = found.tree_digest
		added.approved_at = reg.utc_text({nanos / 1_000_000_000, u32(nanos % 1_000_000_000)}, &stamp)
		added.hosts = run.hosts
	}
	write_change(doc, stored, change, added, a) or_return
	data := render_document(doc, a) or_return
	defer delete(data)
	if len(data) > MAX_BYTES {return .Too_Large}
	return publish(&run.target, dir, data[:], run.expected, a, held, true)
}

// Preflight reads only. Commit creates the private directory and lock first.
@(private)
edit_layer :: proc(run: ^Release_Run, found: policy.Found, held: registry.Held) -> (err: Error) {
	dir := open_dir(&run.target, run.commit) or_return
	defer close_fd(dir)
	if dir >= 0 && !dir_private(dir) {return .Unsafe_Path}
	distinct_targets(&run.target, dir, &run.other) or_return
	if !run.commit {
		if dir >= 0 {lock_sound(dir) or_return}
		return decide_layer(run, dir, found, held)
	}
	lock := lock_dir(dir) or_return
	defer close_fd(lock)
	unchanged(&run.target, dir, run.expected, run.allocator) or_return
	return decide_layer(run, dir, found, held)
}

@(private)
grant_body :: proc(user: rawptr, proof: registry.Proof, identity: reg.Release_Identity, tree_digest: string, held: registry.Held) {
	run := cast(^Release_Run)user
	found := policy.Found {
		identity = {identity.registry, identity.plugin, identity.version, identity.target, identity.artifact_sha256},
		tree_digest = tree_digest,
	}
	switch proof {
	case .Unproven:
		found.proof = .Unproven
	case .Proven:
		found.proof = .Proven
	case .Shadowed:
		found.proof = .Shadowed
	case .Changed:
		found.proof = .Changed
	}
	run.err = edit_layer(run, found, held)
}

@(private)
revoke_body :: proc(user: rawptr) {
	run := cast(^Release_Run)user
	run.err = edit_layer(run, {}, nil)
}

@(private)
release_stage :: proc(roots: Roots, run: ^Release_Run) -> Error {
	if len(roots.home) == 0 || roots.home[0] != '/' {return .Invalid_Root}
	status: reg.Status
	if policy.revoking(run.request) {
		status = registry.with_revocation(roots.home, run.commit, run, revoke_body)
	} else {
		id := policy.release_plugin(run.request.operand)
		status = registry.with_grant(roots.home, roots.work, id, run.commit, run, grant_body, run.allocator)
	}
	if status != .Ok {return storage_error(status)}
	return run.err
}

@(private)
commit_release :: proc(
	roots: Roots,
	request: policy.Request,
	expected: Snapshot,
	allocator: runtime.Allocator,
) -> (
	refusal: policy.Refusal,
	err: Error,
) {
	run := Release_Run{request = request, expected = expected, allocator = allocator}
	layer_dir(roots, .User, &run.target) or_return
	layer_dir(roots, .Project, &run.other) or_return
	if path_text(&run.target) == path_text(&run.other) {return .None, .Aliased_Targets}
	hosts, hosts_err := policy.normalize_hosts(request.hosts, allocator)
	if hosts_err != nil {return .None, .Memory}
	defer policy.destroy_hosts(hosts, allocator)
	run.hosts = hosts

	if e := release_stage(roots, &run); e != .None {return .None, e}
	if run.refusal != .None {return run.refusal, .None}
	run.commit = true
	if e := release_stage(roots, &run); e != .None {return .None, e}
	return run.refusal, .None
}
