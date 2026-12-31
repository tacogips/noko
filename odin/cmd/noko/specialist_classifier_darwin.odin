package main

import "../../agentaccess"
import "../../catalog"
import flowrun "../../flowrun"
import sp "../../specialist"
import sc "../../specialistcatalog"
import cli "../../specialistcli"
import host "../../specialisthost"
import "core:crypto/sha2"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"

@(private)
Classifier_Config :: struct {
	path: string,
	scope: host.Matrix_Scope,
	policy_id, catalog_id: [64]u8,
	frozen: bool,
}

@(private = "file")
Classifier_Snapshot :: struct {
	policy: cli.Classifier_Policy,
	authority: host.Classifier_Authority,
	targets: [sp.CLASSIFIER_CANDIDATES][32]u8,
	access: agentaccess.Access,
}

@(private = "file")
POLICY_REFUSED :: "classifier policy refused"
@(private = "file")
CLASSIFIER_REFUSED :: "classifier workflow or launch grant refused"
@(private = "file")
DESTINATION_REFUSED :: "classifier destination refused"

// The caller provides scratch memory. The parent is opened component by
// component, then the private leaf is checked before and after the bounded read.
@(private = "file")
classifier_read_policy :: proc(path: string) -> (string, bool) {
	if strings.index_byte(path, 0) >= 0 {return "", false}
	slash := strings.last_index_byte(path, '/')
	if slash <= 0 || slash == len(path) - 1 {return "", false}
	leaf := path[slash + 1:]
	if leaf == "." || leaf == ".." || len(leaf) > 255 {return "", false}
	name, unmade := strings.clone_to_cstring(leaf, context.temp_allocator)
	if unmade != nil {return "", false}
	dir := catalog_directory(path[:slash])
	if dir < 0 {return "", false}
	fd := posix.openat(posix.FD(dir), name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC}, {})
	if fd < 0 {
		_ = posix.close(posix.FD(dir))
		return "", false
	}
	before, after, named: posix.stat_t
	regular := posix.fstat(fd, &before) == .OK &&
	           posix.S_ISREG(before.st_mode) && before.st_uid == posix.geteuid() &&
	           (transmute(u16)before.st_mode & 0o7177) == 0
	text: string
	read := false
	if regular {text, read = job_read_open(fd, context.temp_allocator)}
	stable := read && posix.fstat(fd, &after) == .OK &&
	          posix.fstatat(posix.FD(dir), name, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
	          classifier_same_file(before, after) && classifier_same_file(after, named)
	file_closed := posix.close(fd) == .OK
	dir_closed := posix.close(posix.FD(dir)) == .OK
	return text, stable && file_closed && dir_closed
}

@(private = "file")
classifier_same_file :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
	       a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim && a.st_mode == b.st_mode && a.st_uid == b.st_uid
}

@(private = "file")
classifier_snapshot :: proc(ctx: ^Spec_Context, config: ^Classifier_Config, body: string, retain: ^^flowrun.Plan = nil) -> (Classifier_Snapshot, flowrun.Grant, string, bool) {
	latch: Typed_Latch
	context.temp_allocator = typed_latch(&latch, context.temp_allocator, strict = true)
	wire, read := classifier_read_policy(config.path)
	policy, parsed := cli.classifier_policy(wire, CONFIG_LIMIT, catalog.valid_id)
	if latch.failed {return {}, {}, OUT_OF_MEMORY, true}
	if !read || !parsed || policy.account != config.scope.account || policy.room != config.scope.room {
		return {}, {}, POLICY_REFUSED, false
	}
	store_value := ctx.command.values[.Catalog_Root] if .Catalog_Root in ctx.command.present else "state"
	scratch := context.temp_allocator
	store_root, store_found := sc.resolve_path_checked(ctx.cwd, store_value, scratch)
	config_root, config_found := sc.resolve_path_checked(ctx.cwd, ".noko/config", scratch)
	if latch.failed || store_found == .Out_Of_Memory || config_found == .Out_Of_Memory {return {}, {}, OUT_OF_MEMORY, true}
	if store_found != .Ok || config_found != .Ok {return {}, {}, "unsafe catalog path", false}
	if why, fatal := job_roots_reason(ctx.job_root, {store_root, config_root}); why != "" {return {}, {}, why, fatal}

	shape: Classifier_Shape
	ids: [sp.CLASSIFIER_CANDIDATES]string
	for candidate, index in policy.eligible[:policy.count] {ids[index] = candidate.id}
	message := Job_Message{text = body, classifier = &shape, classifier_ids = ids[:policy.count]}
	prepared: Spec_Prepared
	defer flowrun.plan_release(&prepared.plan)
	bound, admission := job_admit_workflow(config_root, store_root, policy.workflow, &prepared.plan, &message)
	if latch.failed || admission == .Out_Of_Memory {return {}, {}, OUT_OF_MEMORY, true}
	if admission != .Admitted {return {}, {}, CLASSIFIER_REFUSED, false}
	flowrun.plan_lock_access(prepared.plan)
	if why, fatal := spec_authorize(ctx, &prepared, config_root, store_root); why != "" {return {}, {}, why, fatal}
	if !classifier_locked(&prepared) {return {}, {}, CLASSIFIER_REFUSED, false}

	snap := Classifier_Snapshot{policy = policy, access = shape.access}
	catalog_digest: sha2.Context_256
	sha2.init_256(&catalog_digest)
	classifier_pin := spec_pin(&host.Dispatch_Start{}, bound)
	sha2.update(&catalog_digest, classifier_pin[:])
	for candidate, index in policy.eligible[:policy.count] {
		target: Spec_Prepared
		defer flowrun.plan_release(&target.plan)
		binding, admitted := job_admit_workflow(config_root, store_root, candidate.workflow, &target.plan)
		if latch.failed || admitted == .Out_Of_Memory {return {}, {}, OUT_OF_MEMORY, true}
		if admitted != .Admitted {return {}, {}, DESTINATION_REFUSED, false}
		if why, fatal := spec_authorize(ctx, &target, config_root, store_root); why != "" {return {}, {}, why, fatal}
		if target.has_grant && flowrun.grant_access_check(target.plan, &target.grant).refused {return {}, {}, DESTINATION_REFUSED, false}
		snap.targets[index] = spec_pin(&host.Dispatch_Start{}, binding)
		sha2.update(&catalog_digest, snap.targets[index][:])
	}
	digest: [32]u8
	sha2.final(&catalog_digest, digest[:])
	catalog_id := host.hex_text(digest[:], scratch)
	policy_id := host.deterministic_id({wire}, scratch)
	if latch.failed || len(catalog_id) != 64 || len(policy_id) != 64 {return {}, {}, OUT_OF_MEMORY, true}
	snap.authority = {policy_id, catalog_id}
	if retain != nil {
		retain^, prepared.plan = prepared.plan, nil
	}
	return snap, prepared.grant, "", false
}

@(private)
classifier_configure :: proc(ctx: ^Spec_Context, m: ^Spec_Matrix, config: ^Classifier_Config) -> string {
	path, failed := strings.concatenate({ctx.cwd, "/", ctx.command.values[.Classifier]}, context.temp_allocator)
	if failed != nil {return OUT_OF_MEMORY}
	authored := ctx.command.values[.Classifier]
	if strings.has_prefix(authored, "/") {path = authored}
	config.path = path
	config.scope = {m.config.account, m.config.room}
	snapshot, _, reason, _ := classifier_snapshot(ctx, config, "")
	if reason == "" {classifier_freeze(config, snapshot.authority)}
	return reason
}

@(private = "file")
classifier_freeze :: proc(config: ^Classifier_Config, authority: host.Classifier_Authority) {
	copy(config.policy_id[:], authority.policy)
	copy(config.catalog_id[:], authority.catalog)
	config.frozen = true
}

@(private = "file")
classifier_frozen :: proc(config: ^Classifier_Config, authority: host.Classifier_Authority) -> bool {
	return config.frozen && authority.policy == string(config.policy_id[:]) && authority.catalog == string(config.catalog_id[:])
}

@(private = "file")
classifier_policy_current :: proc(config: ^Classifier_Config, authority: host.Classifier_Authority) -> (match, no_memory: bool) {
	latch: Typed_Latch
	context.temp_allocator = typed_latch(&latch, context.temp_allocator, strict = true)
	wire, read := classifier_read_policy(config.path)
	digest := host.deterministic_id({wire})
	return read && digest == authority.policy && !latch.failed, latch.failed
}

@(private)
classifier_begin_pass :: proc(ctx: ^Spec_Context) -> string {
	config := ctx.classifier
	config.frozen = false
	snapshot, _, reason, fatal := classifier_snapshot(ctx, config, "")
	if fatal {return reason}
	if reason == "" {classifier_freeze(config, snapshot.authority)}
	return ""
}

@(private)
classifier_lease_claim :: proc(lease: ^Spec_Lease) -> host.Lease_Claim {
	return {LEASE_NAME, lease.holder, lease.generation}
}

// The cursor always moves before a turn. Its allocator is independent of that
// turn's scratch, which is released before dispatch can run.
@(private)
classifier_advance :: proc(cursor: ^string, id: string) -> bool {
	moved, failed := strings.clone(id)
	if failed != nil {return false}
	classifier_reset(cursor)
	cursor^ = moved
	return true
}

@(private)
classifier_reset :: proc(cursor: ^string) {
	if cursor^ != "" {delete(cursor^)}
	cursor^ = ""
}

@(private = "file")
classifier_record :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, work: host.Classifier_Work, authority: host.Classifier_Authority, result: host.Classifier_Result, pending := false) -> (selected: bool, refusal, fatal: string) {
	if !spec_lease_renew(lease, true) {return false, "", job_status_text(.Lease_Held)}
	status := host.classifier_finish(store, ctx.classifier.scope, work, classifier_lease_claim(lease), authority, result, pending)
	#partial switch status {
	case .Ok:
		return result.refusal == .None && result.outcome == .Selected, host.classifier_reason(result.refusal), ""
	case .Conflict: return false, "", ""
	case: return false, "", job_status_text(status)
	}
}

@(private = "file")
classifier_turn :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, work: host.Classifier_Work) -> (selected: bool, refusal, fatal: string) {
	claim := classifier_lease_claim(lease)
	bound := host.classifier_bind(store, ctx.classifier.scope, work, claim)
	if bound == .Conflict {return false, "", ""}
	if bound != .Ok {return false, "", job_status_text(bound)}

	prepared: Spec_Prepared
	defer flowrun.plan_release(&prepared.plan)
	snapshot, grant, why, broken := classifier_snapshot(ctx, ctx.classifier, work.body, &prepared.plan)
	if broken {return false, "", why}
	if why != "" || !classifier_frozen(ctx.classifier, snapshot.authority) {
		reason := host.Classifier_Reason.Admission if why != "" else .Authority_Changed
		return classifier_record(ctx, store, lease, work, {}, {refusal = reason}, pending = true)
	}
	prepared.grant, prepared.has_grant = grant, true
	access, unmade := strings.concatenate({agentaccess.source_name(snapshot.access.source), "/", agentaccess.name(snapshot.access.level)}, context.temp_allocator)
	if unmade != nil {return false, "", OUT_OF_MEMORY}
	if spec_stopping(ctx.specialist_test_hooks) {return false, "", ""}
	if !spec_lease_renew(lease, true) {return false, "", job_status_text(.Lease_Held)}
	if !classifier_locked(&prepared) {return false, "", CLASSIFIER_REFUSED}
	matches, undetermined := classifier_policy_current(ctx.classifier, snapshot.authority)
	if undetermined {return false, "", OUT_OF_MEMORY}
	if !matches {
		return classifier_record(ctx, store, lease, work, {}, {refusal = .Authority_Changed}, pending = true)
	}
	reserved := host.classifier_reserve(store, ctx.classifier.scope, work, claim, snapshot.authority, access)
	if reserved == .Conflict {return false, "", ""}
	if reserved != .Ok {return false, "", job_status_text(reserved)}

	// Only this confirmed reservation may start a provider. The exact plan
	// previously checked and locked is the one passed to the joined runner.
	if !classifier_locked(&prepared) || spec_stopping(ctx.specialist_test_hooks) {
		return classifier_record(ctx, store, lease, work, snapshot.authority, {refusal = .Interrupted})
	}
	decision, store_lost, no_memory := classifier_run_votes(ctx, store, lease, work.task, &prepared, &snapshot.policy)
	if store_lost {return false, "", job_status_text(.Lease_Held)}
	if no_memory {return false, "", OUT_OF_MEMORY}
	if spec_stopping(ctx.specialist_test_hooks) {decision = {refusal = .Interrupted}}
	fresh, _, changed, fatal_check := classifier_snapshot(ctx, ctx.classifier, "")
	if fatal_check {return false, "", changed}
	if changed != "" || fresh.authority != snapshot.authority {decision = {refusal = .Authority_Changed}}
	if decision.refusal == .None && decision.outcome == .Selected {
		index := decision.winner
		candidate := snapshot.policy.eligible[index]
		pin := host.hex_text(snapshot.targets[index][:])
		if len(pin) != 64 {return false, "", OUT_OF_MEMORY}
		return classifier_record(ctx, store, lease, work, snapshot.authority,
			{outcome = .Selected, id = candidate.id, workflow = candidate.workflow, pin = pin})
	}
	return classifier_record(ctx, store, lease, work, snapshot.authority, {outcome = decision.outcome, refusal = decision.refusal})
}

@(private = "file")
Classifier_Decoded :: struct {
	using decision: sp.Classifier_Decision,
	refusal: host.Classifier_Reason,
}

@(private = "file")
classifier_run_votes :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, task: string, prepared: ^Spec_Prepared, policy: ^cli.Classifier_Policy) -> (Classifier_Decoded, bool, bool) {
	result, lost := spec_joined_run(ctx, store, lease, task, prepared)
	defer flowrun.run_result_release(&result)
	if lost || result.code != .None {return {refusal = .Provider}, lost, result.code == .Out_Of_Memory}
	latch: Typed_Latch
	context.temp_allocator = typed_latch(&latch, context.temp_allocator, strict = true)
	eligible := policy.eligible[:policy.count]
	votes, decoded := cli.classifier_votes(string(flowrun.result_bytes(&result)), flowrun.MAX_TEXT_BYTES, eligible)
	if !decoded || latch.failed {return {refusal = .Invalid_Result}, false, latch.failed}
	return {decision = sp.classifier_decide(.Work, eligible, policy.priority[:policy.ranked], votes.items[:votes.count])}, false, false
}

// A temporary arena contains one row, all of its admissions and result
// decoding. Only the owned cursor and fixed diagnostic codes leave the call.
@(private)
classifier_next_turn :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, cursor: ^string) -> (found, selected: bool, refusal, fatal: string) {
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return false, false, "", OUT_OF_MEMORY}
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	work, exists, status := host.classifier_next(store, ctx.classifier.scope, cursor^)
	if status != .Ok {return false, false, "", job_status_text(status)}
	if !exists {return false, false, "", ""}
	if !classifier_advance(cursor, work.task) {return false, false, "", OUT_OF_MEMORY}
	raw, present := cli.json_member(work.payload, "body")
	if !present {return true, false, "", job_status_text(.Store_Failed)}
	work.body, present = cli.json_text(raw)
	if !present {return true, false, "", OUT_OF_MEMORY}
	selected, refusal, fatal = classifier_turn(ctx, store, lease, work)
	return true, selected, refusal, fatal
}

@(private)
classifier_once :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease) -> (refusal, fatal: string) {
	cursor: string
	defer classifier_reset(&cursor)
	for _ in 0..<host.MATRIX_ROUTE_BATCH {
		if spec_stopping(ctx.specialist_test_hooks) {break}
		if !spec_lease_renew(lease) {return "", job_status_text(.Lease_Held)}
		found, _, held, broken := classifier_next_turn(ctx, store, lease, &cursor)
		if broken != "" {return "", broken}
		if !found {break}
		if refusal == "" {refusal = held}
	}
	return refusal, ""
}

// Fresh catalog and policy admission is required to consume an existing
// selection. The job plan's admitted pin must come from exactly its target.
@(private)
classifier_prepare_claim :: proc(ctx: ^Spec_Context, start: ^host.Dispatch_Start, admitted: host.Binding) -> (host.Classifier_Claim, string, bool) {
	selection := start.classification
	if selection.phase == "" {return {}, "", false}
	if ctx.classifier == nil || selection.phase != "selected" {return {}, "classifier selection required", false}
	fresh, _, reason, fatal := classifier_snapshot(ctx, ctx.classifier, "")
	if reason != "" {return {}, reason, fatal}
	if fresh.authority != selection.authority || !classifier_frozen(ctx.classifier, fresh.authority) {return {}, "classifier authority changed", false}
	i := sp.classifier_index(fresh.policy.eligible[:fresh.policy.count], selection.id)
	if i < 0 || fresh.policy.eligible[i].workflow != admitted.workflow ||
	   fresh.targets[i] != spec_pin(&host.Dispatch_Start{}, admitted) {return {}, "classifier destination changed", false}
	pin := host.hex_text(fresh.targets[i][:])
	if len(pin) != 64 {return {}, OUT_OF_MEMORY, true}
	if pin != selection.pin {return {}, "classifier selection changed", false}
	matches, undetermined := classifier_policy_current(ctx.classifier, selection.authority)
	if undetermined {return {}, OUT_OF_MEMORY, true}
	if !matches {return {}, "classifier authority changed", false}
	return {ctx.classifier.scope, selection, start.payload}, "", false
}
