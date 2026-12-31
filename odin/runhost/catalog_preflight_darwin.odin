package runhost

// Launch authority preflight for a durable catalog start. It runs before the
// catalog is opened, so a grant that could never launch refuses the start with
// nothing selected, staged or committed. It reads only paths named by the
// caller's own grant and opens no catalog or runstore resource.

import "core:sys/posix"
import "core:crypto/sha2"
import "core:mem"
import "../agentaccess"
import fp "../flowplan"
import fr "../flowrun"
import ms "../modelswitch"
import sg "../stepgrant"

@(private)
dir_exists_ok :: proc(path: string) -> bool {
	buf: [posix.PATH_MAX]u8
	if len(path) == 0 || path[0] != '/' || len(path) >= len(buf) {
		return false
	}
	copy(buf[:], path)
	fd := posix.open(cstring(raw_data(buf[:])), {.DIRECTORY, .CLOEXEC})
	if fd < 0 {
		return false
	}
	posix.close(fd)
	return true
}

@(private)
exe_runnable_ok :: proc(path: string) -> bool {
	if len(path) == 0 || path[0] != '/' || !exe_reviewed_ok(path) {
		return false
	}
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	return posix.access(cstring(raw_data(buf[:])), {.X_OK}) == .OK
}

// True when the request carries no single-grant authority, or when that grant
// names an absolute reviewed executable, an existing working directory and an
// existing home. Profile grants keep their own preflight.
catalog_grant_preflight :: proc(req: Request) -> bool {
	if !req.has_grant {
		return true
	}
	g := req.grant
	return exe_runnable_ok(g.executable) && dir_exists_ok(g.working_dir) && dir_exists_ok(g.home)
}

// Preview owns its rows by value. No compiled source, token or configuration
// string escapes the read-only admission check.
Agent_Review_Row :: struct {
	id: [ACCESS_ID_BYTES]u8,
	size: u8,
	level: agentaccess.Level,
	source: agentaccess.Source,
}

Catalog_Launch_Review :: struct {
	revision, instance: [32]u8,
	max_issues, max_steps: u32,
	deadline_ms: u64,
	rows: [fr.MAX_NODES]Agent_Review_Row,
	count: int,
}

// This also works before a source has reserved a default run number. The root
// and number are needed only at the separate writing admission.
catalog_launch_preflight :: proc(req: Request, sel: Catalog_Selected, a: mem.Allocator) -> (Catalog_Launch_Review, bool) {
	req := req
	shape := req
	if shape.root == "" {shape.root = "/preview"}
	if shape.run_id == 0 {shape.run_id = 1}
	if !catalog_launch_request_valid(shape) || !catalog_grant_preflight(req) ||
	   !catalog_coordinates_match(sel.coord, req.snapshot) || !catalog_source_bounded(sel.source) {
		return {}, false
	}
	if _, ok := launch_grant_commit(req); !ok {return {}, false}
	ad, code := admit_source_inputs(sel.source, input_view(&req.inputs), req.has_grant || req.profile_mode, a)
	if code != "" {return {}, false}
	defer admitted_release(&ad)
	if !catalog_admission_matches(&ad, sel.coord.id, sel.source, sel.revision, sel.instance) {return {}, false}
	plan := admitted_plan(&ad)
	apply_access_rule(plan, ACCESS_CREATE_RULE)
	if fr.plan_versioned(plan) && !versioned_request_ok(req, false) {return {}, false}
	if sg.admit_run(plan_needs(plan), request_given(&req, false)) != .Granted {return {}, false}
	if req.has_grant && fr.grant_access_check(plan, &req.grant).refused {return {}, false}
	if req.profile_mode {
		pgrants: [ms.MAX_PROFILES]Profile_Grant
		grants: [ms.MAX_PROFILES]fr.Grant
		if !profile_preflight(req, &pgrants, &grants) {return {}, false}
		for i in 0 ..< req.profile_count {
			if fr.grant_access_check(plan, &grants[i]).refused {return {}, false}
		}
	}
	out := Catalog_Launch_Review{revision = ad.revision, instance = ad.instance, max_issues = ad.max_issues,
		max_steps = min(req.max_steps, ad.max_issues), deadline_ms = req.deadline_ms}
	sum, ok := fp.summary(&ad.handle)
	if !ok || sum.nodes > len(out.rows) || plan.n_nodes != int(sum.nodes) {return {}, false}
	for i in 0 ..< sum.nodes {
		node, found := fp.node(&ad.handle, fp.Node_Index(i))
		if !found {return {}, false}
		if node.kind != .Agent {continue}
		row := &out.rows[out.count]
		access := plan.nodes[i].access
		if len(node.id) == 0 || len(node.id) > len(row.id) ||
		   agentaccess.name(access.level) == "" || agentaccess.source_name(access.source) == "" {return {}, false}
		row.size = u8(copy(row.id[:], node.id))
		row.level, row.source = access.level, access.source
		out.count += 1
	}
	return out, true
}

// Desktop adds directory/executable identities to the existing grant
// commitment. Keep the CLI's profile and legacy grant semantics independent.
desktop_grant_commit :: proc(req: Request) -> ([32]u8, bool) {
	before, pinned := desktop_grant_paths(req)
	if !pinned {return {}, false}
	commit, valid := launch_grant_commit(req)
	if !valid {return {}, false}
	after, bound := desktop_grant_paths(req)
	if !bound || before != after {return {}, false}
	bytes: [64]u8
	copy(bytes[:32], commit[:])
	copy(bytes[32:], before[:])
	return sha256(bytes[:]), true
}

@(private)
desktop_grant_paths :: proc(req: Request) -> ([32]u8, bool) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	if req.has_grant {
		if !desktop_grant_path(&hash, req.grant.executable, false, false) ||
		   !desktop_grant_path(&hash, req.grant.working_dir, true, false) ||
		   !desktop_grant_path(&hash, req.grant.home, true, true) {return {}, false}
	}
	if req.profile_mode {
		if req.profile_count < 1 || req.profile_count > len(req.profiles) ||
		   !desktop_grant_path(&hash, req.workdir, true, false) {return {}, false}
		for i in 0 ..< req.profile_count {
			p := req.profiles[i]
			if !desktop_grant_path(&hash, p.executable, false, false) ||
			   !desktop_grant_path(&hash, p.private_root, true, true) {return {}, false}
		}
	}
	out: [32]u8
	sha2.final(&hash, out[:])
	return out, true
}

@(private)
desktop_grant_path :: proc(hash: ^sha2.Context_256, path: string, directory, strict: bool) -> bool {
	if !canonical_path_ok(path) {return false}
	if directory && !dir_owned_ok(path, strict) {return false}
	device, inode, _, _, _, _, ok := launch_file_meta(path)
	if !ok || inode == 0 {return false}
	catalog_launch_hash_number(hash, device)
	catalog_launch_hash_number(hash, inode)
	return true
}

// Commits to the reviewed plan and effective inputs independently of the
// subsequently reserved run number and directory. The ordered argv and the
// grant have their own commitments at the process boundary.
desktop_catalog_preview :: proc(req: Request, review: ^Catalog_Launch_Review) -> (out: [32]u8) {
	if review == nil || review.count < 0 || review.count > len(review.rows) {return {}}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	shape := req
	shape.root, shape.run_id = "", 0
	input := catalog_launch_request_hash(&shape)
	sha2.update(&hash, input[:])
	sha2.update(&hash, review.revision[:])
	sha2.update(&hash, review.instance[:])
	catalog_launch_hash_number(&hash, u64(review.max_steps))
	catalog_launch_hash_number(&hash, review.deadline_ms)
	for &row in review.rows[:review.count] {
		if row.size == 0 || int(row.size) > len(row.id) {return {}}
		catalog_launch_hash_text(&hash, string(row.id[:row.size]))
		catalog_launch_hash_number(&hash, u64(row.level))
		catalog_launch_hash_number(&hash, u64(row.source))
	}
	sha2.final(&hash, out[:])
	return
}
