package x

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import journal "../intentstore"
import sa "../socialauth"
import soc "../soceffects"
import "spec"

@(private)
Collection_Cache :: struct {
	access: Reader_Cache_Access,
	prior: Reader_Cache_Snapshot,
	file: Reader_Local_File,
	identity: Digest_Identity,
	bindings: [2]sa.Binding,
	lock: posix.FD,
}

@(private)
collection_cache_authorize :: proc(user: rawptr, capability: Local_Capability, owner: soc.Digest,
                                     root: File_Root, leaf: string, bytes: u64) -> bool {
	t := cast(^Collect_Invocation)user
	if !collection_current(t) {return false}
	for &slot in t.caches {
		if slot.file.root != root || slot.file.leaf != leaf || slot.file.owner != owner {continue}
		current, checked := digest_fd_identity(root.root)
		if !checked || current != slot.identity || !journal.private_directory(root.root) {return false}
		for cap, i in ([2]Local_Capability{slot.access.read, slot.access.write}) {
			if cap != capability || !slot.bindings[i].valid {continue}
			if i == 1 && (t.claim.kind != .Consumed || t.command.verb != .Apply || t.binding_only) {return false}
			limit := cap.limits.response_bytes if i == 0 else cap.limits.request_bytes
			return bytes <= limit && sa.revalidate(t.env.account, &slot.bindings[i]) == .Ok
		}
	}
	return false
}

@(private)
collection_cache_current :: proc(t: ^Collect_Invocation) -> bool {
	for &slot in t.caches {
		for &binding in slot.bindings {
			if binding.valid && sa.revalidate(t.env.account, &binding) != .Ok {return false}
		}
	}
	return true
}

@(private)
collection_cache_close :: proc(t: ^Collect_Invocation) -> bool {
	closed := true
	for &slot in t.caches {
		if slot.file.root.root >= 0 && posix.close(slot.file.root.root) != .OK {closed = false}
		slot.file.root.root = -1
		if slot.lock >= 0 && posix.close(slot.lock) != .OK {closed = false}
		slot.lock = -1
		for &binding in slot.bindings {sa.binding_destroy(&binding)}
	}
	return closed
}

collection_cache_target :: proc(path, scope: string, a: mem.Allocator) -> (string, bool) {
	if !spec.absolute_input_path(path) || !reader_scope_valid(scope) {return "", false}
	h: hash.Context
	digest_init(&h, "noko.x.cache-target.v1")
	frame(&h, path)
	frame(&h, scope)
	hex: [64]u8
	digest_hex(finish(&h), &hex)
	target, err := strings.concatenate({"sha256:", string(hex[:])}, a)
	return target, err == nil
}

@(private)
collection_cache_bind :: proc(t: ^Collect_Invocation, slot: ^Collection_Cache, kind: Reader_Cache_Kind,
                               path, scope: string, now: i64, inspect: bool) -> soc.Category {
	root, leaf, valid := file_parent(path)
	if !valid || !reader_leaf_valid(leaf) {return .Invalid}
	target, hashed := collection_cache_target(path, scope, t.allocator)
	if !hashed {return .Invalid}
	policy_root, permitted := invocation_policy_root(t.env.account, .X_Reader, t.command.account, path, t.allocator)
	if !permitted {return .Denied}
	limit, _, read, write := reader_cache_parameters(kind)
	for secondary, i in ([2]spec.Secondary_Right{read, write}) {
		right := spec.secondary_right(secondary)
		match := false
		for grant in t.command.related {
			if grant == (Related_Right{right, t.command.account}) {match = true; break}
		}
		if !match {return .Denied}
		need := t.primary.need
		need.right = {sa.Operation(right.id), right.name}
		need.grant, need.target, need.file_root = need.right, target, policy_root
		need.limits.requests, need.limits.file_bytes = 1, u64(limit)
		need.limits.request_bytes = u64(limit) if i == 1 else 0
		need.limits.response_bytes = u64(limit) if i == 0 else 0
		bound, status := sa.bind(t.env.account, need, t.allocator)
		if status != .Ok {return .Denied}
		slot.bindings[i] = bound
		generation := generation_digest(&slot.bindings[i], nil)
		if generation != generation_digest(&t.primary, nil) {return .Denied}
		cap := Local_Capability{right = right, root = root, account = t.command.account,
			target = State_File{leaf}, limits = need.limits, max_files = 1, generation = generation}
		if i == 0 {slot.access.read = cap} else {slot.access.write = cap}
	}
	fd := open_file_root(root)
	if fd < 0 {return .Denied}
	slot.file = {{root, fd}, leaf, owner_digest(&t.primary)}
	id, identified := digest_fd_identity(fd)
	if !identified || !journal.private_directory(fd) {return .Denied}
	slot.identity = id
	slot.access.file, slot.access.kind, slot.access.scope = slot.file, kind, scope
	slot.access.gate, slot.access.probe = {t, collection_cache_authorize}, t.env.cache_probe
	if !inspect {return .Complete}
	snapshot, status := reader_cache_open(slot.access, now, t.allocator)
	if status != .Complete {return status}
	slot.prior = snapshot
	return .Complete
}

@(private)
collection_cache_prepare :: proc(t: ^Collect_Invocation, needs: Collect_Needs, inspect: bool) -> soc.Category {
	c := &t.command
	count := int(needs.author_cache)+int(needs.usage_cache)
	paths := c.read_grants[int(t.pin.identity != {}):]
	if len(paths) != count || (c.verb == .Status && len(c.create_grants) != 0) ||
	   (c.verb != .Status && len(c.create_grants) != count) {return .Denied}
	for path, i in paths {
		if c.verb != .Status && c.create_grants[i] != path {return .Denied}
		for previous in paths[:i] {if previous == path {return .Denied}}
	}
	if needs.author_cache {
		status := collection_cache_bind(t, &t.caches[0], .Author, paths[0], "author", needs.now.seconds, inspect)
		if status != .Complete {return status}
	}
	if needs.usage_cache {
		scope := needs.scope if needs.scope != "" else "usage"
		status := collection_cache_bind(t, &t.caches[1], .Usage, paths[count-1], scope, needs.now.seconds, inspect)
		if status != .Complete {return status}
	}
	return .Complete
}

@(private)
collection_cache_observe :: proc(report: ^Read_Report, out: ^Collect_Read_Report,
                                  a: mem.Allocator, enabled: [2]bool) -> bool {
	if enabled[0] && len(report.author_delta) != 0 {
		b := buffer_start(COLLECT_AUTHOR_CACHE_BYTES, a)
		put(&b, "[")
		for node, i in report.author_delta {
			if i != 0 {put(&b, ",")}
			write_node(&b, node)
		}
		put(&b, "]")
		if b.failed {return false}
		out.author_delta = buffer_text(&b)
	}
	if enabled[1] && report.usage.requests != 0 {
		b := buffer_start(32, a)
		write_value(&b, report.usage.response_bytes)
		if b.failed {return false}
		out.usage_observation = buffer_text(&b)
	}
	return true
}

@(private)
collection_cache_commit :: proc(user: rawptr, binding: Collect_Binding, batch: Collect_Cache_Batch,
                                  a: mem.Allocator) -> Collect_Cache_Result {
	t := cast(^Collect_Invocation)user
	uncertain := Collect_Cache_Result{receipt = {category = .Unknown, intent = t.claim.intent},
		author = .Uncertain if batch.author != .Off else .Off, usage = .Uncertain if batch.usage != .Off else .Off}
	if t.claim.kind != .Consumed || binding.generation != generation_digest(&t.primary, nil) ||
	   !collection_current(t) || len(batch.records) > 1002 {return uncertain}
	reports, err := make([]Read_Report, len(batch.records), a)
	if err != nil {return uncertain}
	accepted: [1002]int
	n := 0
	for record, i in batch.records {
		if record.author != "" {
			doc, valid := soc.decode_json(record.author, soc.json_bounds(COLLECT_AUTHOR_CACHE_BYTES), a)
			if valid != .Valid || doc.kind != .Array {return uncertain}
			reports[i].author_delta = doc.items
			accepted[n] = i
			n += 1
		}
		if record.usage != "" {
			bytes, ok := reader_decimal(record.usage, 0, spec.MAX_JSON_BYTES)
			if !ok {return uncertain}
			reports[i].usage = {record.attempts, bytes}
		}
	}
	result := Collect_Cache_Result{author = batch.author, usage = batch.usage}
	statuses := [2]^Collect_Cache_Status{&result.author, &result.usage}
	for slot, i in t.caches {
		if slot.file.root.root < 0 || statuses[i]^ != .No_Delta {continue}
		delta := n != 0 if i == 0 else false
		if i == 1 {
			for report in reports {if report.usage.requests != 0 {delta = true; break}}
		}
		if !delta {continue}
		ordinals := accepted[:n] if i == 0 else nil
		category := reader_cache_commit_one(&t.caches[i].access, slot.prior, reports, ordinals, batch.now.seconds, a)
		#partial switch category {
		case .Complete: statuses[i]^ = .Persisted
		case .Denied: statuses[i]^ = .Stale
		case .Unknown: return uncertain
		case: statuses[i]^ = .Failed
		}
	}
	record := t.claim
	record.parent, record.author, record.usage = t.claim.tag, result.author, result.usage
	record.category = .Complete
	for check in statuses {
		if check^ == .Stale || check^ == .Failed {record.category = .Partial}
	}
	if collection_record_save(t, &record, .Receipt) != .Durable {return uncertain}
	result.receipt = {intent = record.intent, category = record.category, evidence = record.tag, durable = true}
	return result
}

@(private)
collection_cache_status_dispatch :: proc(user: rawptr, cmd: ^Command, out: []u8,
                                           a: mem.Allocator) -> soc.Outcome {
	_ = a
	t := cast(^Collect_Invocation)user
	e := t.env
	if !local_dispatch_live(e) || e.origin != cmd.origin || e.credential != cmd.credential {
		return {category = .Denied}
	}
	record, found := collection_record_load(t, .Preview, cmd.approval.id)
	if found != .Found || record.paths != collection_cache_paths(cmd) || record.preview != {} || record.flags == 0 {
		return {category = .Denied}
	}
	local := (record.flags & 4) != 0
	if local {
		policy, allowed := local_policy_read(e.effects.dir, cmd.account, t.allocator)
		if !allowed || !local_policy_allows(&policy, cmd.primary) {return {category = .Denied}}
		t.local = policy
	} else {
		if e.account == nil {return {category = .Denied}}
		right := right_of(.collect)
		bound, status := sa.bind(e.account, {profile = .X_Reader, origin = cmd.origin, credential = cmd.credential,
			right = right, grant = right, account = cmd.account, limits = {requests = 1, seconds = 1}}, t.allocator)
		if status != .Ok {return {category = .Denied}}
		t.primary = bound
		// Status uses the exact file and cache rights and rechecks the generation,
		// but does not open collection pages or mutate the cache.
		t.owner, status = sa.bind(e.account, {profile = .X_Reader, origin = cmd.origin, credential = cmd.credential,
			right = right, grant = right, account = cmd.account, limits = {requests = 1, seconds = 1}}, t.allocator)
		if status != .Ok {return {category = .Denied}}
	}
	scope, error := strings.clone(string(record.scope[:record.scope_len]), t.allocator)
	if error != nil {return {category = .Unsent}}
	needs := Collect_Needs{author_cache = (record.flags & 1) != 0, usage_cache = (record.flags & 2) != 0,
		scope = scope, now = collection_now(t)}
	cache := soc.Category.Denied
	if local {
		if collection_empty_cache_allowed(t, needs) {cache = .Complete}
	} else {cache = collection_cache_prepare(t, needs, false)}
	if cache != .Complete || record.binding != collection_cache_identity(t) {return {category = .Denied}}
	result := soc.Outcome{category = .Unknown, intent = record.intent}
	claim, claimed := collection_record_load(t, .Consumed, record.intent)
	if claimed == .Missing {result.category = .Unsent}
	if claimed == .Found && claim.parent == record.tag && claim.binding == record.binding && claim.launch == {} {
		receipt, receipt_found := collection_record_load(t, .Receipt, record.intent)
		if receipt_found == .Found && receipt.parent == claim.tag && receipt.binding == claim.binding &&
		   (receipt.category == .Complete || receipt.category == .Partial) {
			result.category, result.durable, result.evidence = receipt.category, true, receipt.tag
		}
	}
	if !collection_current(t) {return {category = .Denied}}
	return collection_cache_summary(out, result)
}

@(private)
collection_empty_cache_allowed :: proc(t: ^Collect_Invocation, needs: Collect_Needs) -> bool {
	for grant in t.command.related {
		if grant.account != t.command.account || !local_policy_allows(&t.local, grant.right) {return false}
	}
	for right, i in ([4]spec.Secondary_Right{.Cache_Author_Read, .Cache_Author_Write, .Cache_Usage_Read, .Cache_Usage_Write}) {
		enabled := needs.author_cache if i < 2 else needs.usage_cache
		if enabled && !local_policy_allows(&t.local, spec.secondary_right(right)) {return false}
	}
	index := int(t.pin.identity != {})
	creates := 0
	for on, i in ([2]bool{needs.author_cache, needs.usage_cache}) {
		if !on {continue}
		path := t.local.cache_paths[i]
		if !spec.absolute_input_path(path) || index >= len(t.command.read_grants) ||
		   t.command.read_grants[index] != path {return false}
		if t.command.verb != .Status && (creates >= len(t.command.create_grants) ||
		   t.command.create_grants[creates] != path) {return false}
		index += 1
		creates += 1
	}
	return len(t.command.read_grants) == index &&
	       len(t.command.create_grants) == (0 if t.command.verb == .Status else creates)
}

// Inspect only the authenticated local receipt header. The actual status
// entrance still binds all rights and verifies the original receipt chain.
collection_status_local :: proc(env: ^Environment, command: Command) -> (bool, bool) {
	if env == nil || command.id != .collect || command.verb != .Status {return false, false}
	t := Collect_Invocation{env = env, command = command}
	r, found := collection_record_load(&t, .Preview, command.approval.id)
	if found != .Found {return false, false}
	return (r.flags & 4) != 0, r.paths == collection_cache_paths(&t.command)
}
