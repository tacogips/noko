package x

import "core:mem"
import "core:crypto/hash"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../auth"
import journal "../intentstore"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"
import transport "../transport"
import "spec"

@(private)
Invocation_Media :: struct {
	state: Media_Operation,
	rights: [MAX_RELATED_RIGHTS]sa.Binding,
	root_rights: [MAX_RELATED_RIGHTS][spec.MAX_ATTACHMENTS]sa.Binding,
	access: [MAX_RELATED_RIGHTS]Media_Binding,
	steps: [spec.MAX_ATTACHMENTS]soc.Processing_Step,
	coordinates: [spec.MAX_ATTACHMENTS]string,
	count: int,
	sent: soc.Wire,
	seal: soc.Digest,
	finalize: bool,
	polls: u8,
}

@(private)
file_parent :: proc(path: string) -> (string, string, bool) {
	if !spec.absolute_input_path(path) {return "", "", false}
	at := strings.last_index_byte(path, '/')
	return path[:max(at, 1)], path[at+1:], true
}

// Walk from / with descriptor-relative no-follow opens. The caller has
// already bound the exact absolute root in an owner policy.
@(private)
open_file_root :: proc(path: string) -> posix.FD {
	fd := posix.open("/", {.DIRECTORY, .CLOEXEC})
	if fd < 0 || path == "/" {return fd}
	for rest := path[1:]; rest != ""; {
		name, _, tail := strings.partition(rest, "/")
		if len(name) == 0 || len(name) > 255 {
			_ = posix.close(fd)
			return -1
		}
		leaf: [256]u8
		copy(leaf[:], name)
		next := posix.openat(fd, cstring(&leaf[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		closed := posix.close(fd) == .OK
		if !closed || next < 0 {
			if next >= 0 { _ = posix.close(next) }
			return -1
		}
		fd, rest = next, tail
	}
	return fd
}

@(private)
invocation_files_close :: proc(op: ^Operation) -> bool {
	closed := true
	for root in op.file_roots[:op.file_count] {
		if posix.close(root.root) != .OK {closed = false}
	}
	for &binding in op.file_bindings[:op.file_count] {sa.binding_destroy(&binding)}
	op.file_count = 0
	return closed
}

@(private)
invocation_files_bind :: proc(op: ^Operation, limits: sa.Limits) -> bool {
	for paths, writable in ([2][]string{op.command.read_grants, op.command.create_grants}) {
		for path in paths {
			root, valid := invocation_policy_root(op.env.account, op.main.need.profile,
				op.command.account, path, op.allocator)
			if !valid {return false}
			found := false
			for entry in op.file_roots[:op.file_count] {
				if entry.path == root {found = true; break}
			}
			if found {continue}
			if op.file_count == len(op.file_roots) {return false}
			need := op.main.need
			need.file_root = root
			if writable == 0 && op.command.output_path == "" {
				need.limits.file_bytes = limits.file_bytes
			} else {
				need.limits.file_bytes = max(need.limits.file_bytes,
					limits.response_bytes if spec.get(op.command.id).effect == .Stream else WRITER_REPLY_BYTES)
			}
			binding, status := sa.bind(op.env.account, need, op.allocator)
			if status != .Ok {return false}
			if sa.binding_identity(&binding) != sa.binding_identity(&op.main) {
				sa.binding_destroy(&binding)
				return false
			}
			fd := open_file_root(root)
			if fd < 0 {
				sa.binding_destroy(&binding)
				return false
			}
			identity, checked := digest_fd_identity(fd)
			if !checked {
				_ = posix.close(fd)
				sa.binding_destroy(&binding)
				return false
			}
			op.file_identities[op.file_count] = identity
			op.file_roots[op.file_count], op.file_bindings[op.file_count] = {root, fd}, binding
			op.file_count += 1
		}
	}
	return true
}

@(private)
invocation_files_current :: proc(op: ^Operation) -> bool {
	for &binding, i in op.file_bindings[:op.file_count] {
		if sa.revalidate(op.env.account, &binding) != .Ok {return false}
		current := open_file_root(op.file_roots[i].path)
		if current < 0 {return false}
		identity, checked := digest_fd_identity(current)
		closed := posix.close(current) == .OK
		if !closed || !checked || identity != op.file_identities[i] {return false}
	}
	return true
}

@(private)
invocation_file_allowed :: proc(op: ^Operation, request: soc.Authorization) -> bool {
	if request.file_path == "" {return true}
	if request.point == .Publish && request.purpose == .Read && op.command.output_path != "" {
		_, leaf, _ := file_parent(op.command.output_path)
		return request.file_path == leaf
	}
	if slice.contains(op.command.read_grants, request.file_path) {return true}
	if op.media == nil {return false}
	paths: [spec.MAX_ATTACHMENTS]string
	found := media_file_paths(&op.media.state, request.file_path, &paths)
	if found == 0 {return false}
	for path in paths[:found] {
		if !slice.contains(op.command.read_grants, path) {return false}
	}
	return true
}

@(private)
invocation_media_close :: proc(op: ^Operation) -> bool {
	m := op.media
	if m == nil {return true}
	for &binding in m.rights[:m.count] {sa.binding_destroy(&binding)}
	for &bindings in m.root_rights[:m.count] {
		for &binding in bindings {sa.binding_destroy(&binding)}
	}
	op.media = nil
	return media_close(&m.state)
}

@(private)
invocation_extend_access :: proc(op: ^Operation) {
	if op.file_count == 0 && len(op.command.related) == 0 {return}
	h: hash.Context
	digest_init(&h, "noko.x.invocation-rights.v1")
	frame_bytes(&h, op.main_access.rights[:])
	for path in op.command.read_grants {frame(&h, path)}
	frame(&h, op.command.output_path)
	for grant in op.command.related {
		frame(&h, grant.right.name)
		frame(&h, grant.account)
	}
	op.main_access.rights = finish(&h)
	digest_init(&h, "noko.x.invocation-policies.v1")
	frame_bytes(&h, op.main_access.generation[:])
	if op.memory != nil {
		frame_bytes(&h, op.memory.policy.generation[:])
		for &id, i in op.memory.file_ids[:op.memory.count] {
			frame_bytes(&h, id[:])
			frame_number(&h, u64(op.memory.coordinates[i].device))
			frame_number(&h, u64(op.memory.coordinates[i].inode))
		}
	}
	for &binding, i in op.file_bindings[:op.file_count] {
		generation := generation_digest(&binding, nil)
		frame_bytes(&h, generation[:])
		frame_number(&h, u64(op.file_identities[i].device))
		frame_number(&h, u64(op.file_identities[i].inode))
	}
	if op.media != nil {
		for &binding in op.media.rights[:op.media.count] {
			generation := generation_digest(&binding, nil)
			frame(&h, binding.need.file_root)
			frame_bytes(&h, generation[:])
		}
		for &bindings in op.media.root_rights[:op.media.count] {
			for &binding in bindings {
				if !binding.valid {continue}
				generation := generation_digest(&binding, nil)
				frame(&h, binding.need.file_root)
				frame_bytes(&h, generation[:])
			}
		}
	}
	op.main_access.generation = finish(&h)
}

@(private)
invocation_media_bind :: proc(op: ^Operation, m: ^Invocation_Media) -> soc.Category {
	op.media = m
	o := &op.command.operands
	flat, ok := command_operands(o^)
	if !ok {return .Invalid}
	rights, valid := spec.rights_for(&flat)
	if !valid {return .Invalid}
	if op.command.id == .finalize_media_upload && len(op.command.related) == 1 {
		rights.related[0], rights.count = spec.secondary_right(.Media_Status), 1
		m.finalize = true
	}
	legacy := o.attachments != nil && !writer_dm(o.id) && op.command.credential == .OAuth1
	for right, i in rights.related[:rights.count] {
		alias := ""
		for supplied in op.command.related {
			if supplied.right == right {alias = supplied.account; break}
		}
		if alias == "" {return .Denied}
		role := sa.Profile.X_Reader if right == spec.secondary_right(.Media_Status) else .X_Writer
		need := sa.Need{profile = role, origin = op.command.origin, credential = op.command.credential,
			account = alias, right = {sa.Operation(right.id), right.name}, grant = {sa.Operation(right.id), right.name},
			target = op.main.need.target, limits = op.main.need.limits}
		if role == .X_Reader {
			capacity, inspected := invocation_capacity(op.env.account, role, alias, op.allocator)
			files := u64(max(1, len(o.attachments)))
			polls := min(u64(MEDIA_MAX_POLLS), u64(capacity.requests)/files,
				capacity.response_bytes/(files*WRITER_REPLY_BYTES))
			if !inspected || polls == 0 {return .Denied}
			m.polls = u8(polls)
			need.limits.file_bytes, need.limits.request_bytes = 0, 0
			need.limits.requests = u32(files*polls)
			need.limits.response_bytes = WRITER_REPLY_BYTES * u64(need.limits.requests)
		}
		if role == .X_Writer {
			capacity, inspected := invocation_capacity(op.env.account, role, alias, op.allocator)
			if !inspected || capacity.request_bytes == 0 {return .Denied}
			need.limits.file_bytes = 0
			need.limits.requests = min(capacity.requests, u32(MEDIA_MAX_PHASES))
			need.limits.request_bytes = min(capacity.request_bytes, spec.MAX_FILE_BYTES + u64(MEDIA_MAX_PHASES)*spec.MAX_DOCUMENT)
			need.limits.response_bytes = min(capacity.response_bytes, u64(need.limits.requests)*WRITER_REPLY_BYTES)
		}
		if legacy {need.origin = .X_Legacy_Upload}
		if role == .X_Writer && len(o.attachments) != 0 {
			first := -1
			for item, file in o.attachments {
				if right == spec.operation_right(.create_media_metadata) && item.alt == nil {continue}
				root, allowed := invocation_policy_root(op.env.account, role, alias, item.ref.path, op.allocator)
				if !allowed {return .Denied}
				need.file_root = root
				binding, status := invocation_media_right(op, need, legacy)
				if status != .Ok {return .Denied}
				// Publish each owned binding to the cleanup owner before
				// inspecting another attachment.
				if first < 0 {
					first = file
					m.rights[i] = binding
					m.count += 1
				} else {
					m.root_rights[i][file] = binding
				}
			}
			if first < 0 {return .Denied}
		} else {
			binding, status := invocation_media_right(op, need, legacy)
			if status != .Ok {return .Denied}
			m.rights[i] = binding
			m.count += 1
		}
		m.access[i] = {access(&m.rights[i], nil, &op.command), need.limits.request_bytes}
	}
	invocation_extend_access(op)
	for &related in m.access[:m.count] {related.access.generation = op.main_access.generation}
	return .Complete
}

@(private)
invocation_media_current :: proc(op: ^Operation) -> bool {
	if op.media == nil {return true}
	for &binding in op.media.rights[:op.media.count] {
		if sa.revalidate(op.env.account, &binding) != .Ok {return false}
	}
	for &bindings in op.media.root_rights[:op.media.count] {
		for &binding in bindings {
			if binding.valid && sa.revalidate(op.env.account, &binding) != .Ok {return false}
		}
	}
	return true
}

@(private)
invocation_media_credential :: proc(user: rawptr, phase: Media_Phase, input: soc.Wire,
                                      a: mem.Allocator) -> (secret.Secret, bool) {
	wire := input
	op := cast(^Operation)user
	m := op.media
	if !live(op) || !invocation_media_current(op) || !invocation_files_current(op) ||
	   sa.revalidate(op.env.account, &op.main) != .Ok {return nil, false}
	binding := &op.main
	if phase.access != op.main_access {
		binding = nil
		for related, i in m.access[:m.count] {
			if phase.access != related.access {continue}
			binding = &m.rights[i]
			if int(phase.file) < len(m.root_rights[i]) && m.root_rights[i][phase.file].valid {
				binding = &m.root_rights[i][phase.file]
			}
			break
		}
	}
	if binding == nil || sa.Operation(phase.right.id) != binding.need.right.id ||
	   phase.right.name != binding.need.right.name || phase.authority != wire.authority {return nil, false}
	seal, checked := soc.wire_digest(&wire)
	if !checked {return nil, false}
	sa.lease_destroy(&op.main_lease)
	secret.destroy(&op.signature)
	if binding.need.origin == .X_Legacy_Upload {
		signed_wire := wire
		signed_wire.credential = nil
		token, signed := account_sign_upload(op.env.account, binding, &signed_wire, op.allocator)
		if !signed {return nil, false}
		op.signature = token
	} else {
		lease, status := sa.lease(op.env.account, binding)
		if status != .Ok {return nil, false}
		op.main_lease = lease
		if binding.need.credential == .OAuth1 {
			signed, ok := sign_oauth1(&wire, sa.lease_secret(&op.main_lease), wall(op), op.allocator)
			if !ok {return nil, false}
			op.signature = signed
		}
	}
	target, allocated := strings.clone(wire.target, op.allocator)
	if allocated != nil {return nil, false}
	m.sent, m.seal = {authority = wire.authority, target = target, method = wire.method, x_upload = wire.x_upload}, seal
	if op.signature != nil {return op.signature, true}
	return sa.lease_secret(&op.main_lease), true
}

@(private)
invocation_media_prefix :: proc(user: rawptr, ordinal: u32, recipe: soc.Phase,
                                  prefix: []soc.Phase_Result, a: mem.Allocator) -> (soc.Wire, bool) {
	op := cast(^Operation)user
	outcomes, err := make([]soc.Outcome, len(prefix), a)
	if err != nil {return {}, false}
	for prior, i in prefix {
		outcomes[i] = {category = .Complete, durable = true, intent = op.command.approval.id,
			phase = u32(i+1), confirmed = u32(i+1), evidence = prior.evidence, correlation = prior.correlation,
			correlation_len = prior.correlation_len, acknowledged = prior.acknowledged}
	}
	return media_materialize_prefix(&op.media.state, ordinal, recipe, outcomes, a)
}

@(private)
invocation_media_single :: proc(user: rawptr, ordinal: u32, phase: soc.Phase,
                                  previous: ^soc.Outcome, a: mem.Allocator) -> (soc.Wire, bool) {
	return media_materialize_single(&(cast(^Operation)user).media.state, ordinal, phase, previous, a)
}

@(private)
invocation_media_match :: proc(user: rawptr, ordinal: u32, phase: soc.Phase, wire: ^soc.Wire,
                                 response: ^soc.Response, a: mem.Allocator) -> soc.Receipt {
	op := cast(^Operation)user
	state := &op.media.state
	row, valid := media_phase(state, ordinal)
	if !valid || wire == nil {return {}}
	if row.kind == .Publish {
		receipt, output := match_bound_write(op.command.operands, op.media.seal, wire, response,
			{actor = op.expected_actor, forbidden = {secret.expose(sa.lease_secret(&op.main_lease)), secret.expose(op.signature)}}, a)
		if receipt.category != .Complete {return receipt}
		if !media_save_projection(state, output) {return {}}
		receipt.acknowledged = row.after
		op.projected = media_projected(state)
		return receipt
	}
	receipt := media_match(state, ordinal, phase, wire, response, a)
	if receipt.category == .Complete {op.projected = media_projected(state)}
	return receipt
}

@(private)
invocation_media_build_check :: proc(user: rawptr, step: soc.Processing_Step, id: string,
                                       a: mem.Allocator) -> (soc.Wire, bool) {
	op := cast(^Operation)user
	recipe, ok := invocation_status_recipe(op, step.ordinal)
	if !ok || len(id) > soc.MAX_ID || recipe.phase.access != step.status {return {}, false}
	check := soc.Outcome{intent = op.command.approval.id, category = .Unknown,
		phase = step.ordinal, confirmed = step.ordinal-1, acknowledged = recipe.phase.before,
		correlation_len = u16(len(id))}
	copy(check.correlation[:], id)
	wire, allowed := media_status_wire(recipe, &check, op, invocation_media_credential, a)
	if !allowed {return {}, false}
	wire.correlation = id
	return wire, true
}

@(private)
invocation_media_match_check :: proc(user: rawptr, pending: ^soc.Outcome, response: ^soc.Response,
                                       a: mem.Allocator) -> (soc.Verified_Verdict, soc.Receipt, time.Duration) {
	op := cast(^Operation)user
	recipe, ok := invocation_status_recipe(op, pending.phase)
	if !ok {return {}, {}, 0}
	verdict, receipt, processing := media_status_match(recipe, pending, response, a)
	if processing.state == .Failed {verdict = .No_Effect}
	return verdict, receipt, time.Duration(processing.delay_seconds)*time.Second
}

@(private)
invocation_media_delay :: proc(user: rawptr, _: u32, response: ^soc.Response) -> time.Duration {
	op := cast(^Operation)user
	state := &op.media.state
	p := media_finalize_processing(response, state.dm, op.allocator)
	return time.Duration(p.delay_seconds)*time.Second
}

@(private)
invocation_media_publish_match :: proc(o: spec.Operands, response: ^soc.Response, a: mem.Allocator) -> (soc.Receipt, string) {
	return match_write(o, response, a)
}

@(private)
invocation_media_plan :: proc(op: ^Operation, ctx: ^soc.Context, preview: soc.Digest) -> (soc.Plan, soc.Category) {
	cmd := &op.command
	files := File_Rights{read = cmd.read_grants, roots = op.file_roots[:op.file_count]}
	if cmd.media_arguments != "" {
		paths, n, valid := media_input_paths(cmd.id, cmd.media_arguments, cmd.read_grants, op.allocator)
		if !valid {return {}, .Invalid}
		refs: [spec.MAX_ATTACHMENTS]spec.File_Ref
		for path, i in paths[:n] {
			ref, category := media_describe_file(ctx, op.main_access, files, path.path,
				min(path.limit, op.main.need.limits.file_bytes), op.allocator)
			if category != .Complete {return {}, category}
			refs[i] = ref
		}
		args, attachments, ok := media_decode_arguments(cmd.id, cmd.media_arguments, refs[:n], op.allocator)
		if !ok {return {}, .Invalid}
		cmd.operands.args, cmd.operands.attachments = args, attachments
	}
	if cmd.describe_media {
		if cmd.operands.attachments != nil {
			refs, err := slice.clone(([]spec.Attachment)(cmd.operands.attachments), op.allocator)
			if err != nil {return {}, .Unsent}
			for &item in refs {
				limit, _ := media_file_kind(item.kind, writer_dm(cmd.id), cmd.credential == .OAuth1)
				ref, status := media_describe_file(ctx, op.main_access, files, item.ref.path, min(limit, op.main.need.limits.file_bytes), op.allocator)
				if status != .Complete {return {}, status}
				item.ref = ref
			}
			cmd.operands.attachments = spec.Attachments(refs)
		} else {
			ref, ok := spec.value(&cmd.operands, "filePath").(spec.File_Ref)
			if !ok {return {}, .Invalid}
			observed, status := media_describe_file(ctx, op.main_access, files, ref.path, op.main.need.limits.file_bytes, op.allocator)
			if status != .Complete {return {}, status}
			values := spec.values_of(cmd.operands.args)
			values[spec.parameter_index(cmd.id, "filePath")] = observed
			cmd.operands.args = spec.arguments(cmd.id, values)
		}
	}
	max_file := op.main.need.limits.file_bytes
	total: u64
	for attachment in cmd.operands.attachments {
		if attachment.ref.length > max_file-total {return {}, .Denied}
		total += attachment.ref.length
	}
	if ref, supplied := spec.value(&cmd.operands, "filePath").(spec.File_Ref); supplied && ref.length > max_file {
		return {}, .Denied
	}
	m := op.media
	inputs := Plan_Inputs{}
	if op.env.invocation != nil {inputs = op.env.invocation.plan}
	if cmd.previous != {} {
		if inputs.previous != {} && inputs.previous != cmd.previous {return {}, .Invalid}
		inputs.previous = cmd.previous
	}
	limits := transport.default_limits()
	limits.body = WRITER_REPLY_BYTES
	options := Media_Options{main = {op.main_access, op.main.need.limits.request_bytes},
		related = m.access[:m.count], files = files, actor = op.expected_actor,
		limits = limits, user = op, credential = invocation_media_credential, publish = publish_wire,
		match_publish = invocation_media_publish_match}
	plan, category := media_prepare(&m.state, ctx, cmd^, options, inputs, preview, op.allocator)
	if category != .Complete {return {}, category}
	if !invocation_media_cost(op) {return {}, .Denied}
	for f, i in m.state.files[:m.state.file_count] {m.coordinates[i] = f.ref.path}
	plan.x_file_coordinates = m.coordinates[:m.state.file_count]
	plan.user, plan.materialize, plan.match = op, invocation_media_single, invocation_media_match
	if cmd.operands.attachments != nil {
		count := 0
		for _, i in plan.phases {
			recipe, ready := media_status_recipe(&m.state, u32(i+1))
			if !ready {continue}
			m.steps[count] = {recipe.ordinal, recipe.phase.access, recipe.phase.authority, m.polls,
				time.Second, (60 if recipe.dm else 5)*time.Second}
			count += 1
		}
		plan.materialize, plan.materialize_prefix = nil, invocation_media_prefix
		plan.processing = m.steps[:count]
		plan.build_check, plan.match_check, plan.check_delay = invocation_media_build_check,
			invocation_media_match_check, invocation_media_delay
	}
	return plan, .Complete
}

@(private)
invocation_rights_valid :: proc(cmd: ^Command, operands: ^spec.Operands, mode: spec.Effect) -> bool {
	if cmd.protected_graphql && cmd.protected_input == {} {return false}
	if mode == .Read && is_memory_command(cmd) {
		if cmd.reader_account != "" || len(cmd.create_grants) != 0 || cmd.output_path != "" ||
		   cmd.protected_input != {} || cmd.media_arguments != "" || len(cmd.read_grants) == 0 ||
		   len(cmd.read_grants) > READER_MEMORY_PARTS {return false}
		for path, i in cmd.read_grants {
			if !spec.absolute_input_path(path) || slice.contains(cmd.read_grants[:i], path) {return false}
		}
		return true
	}
	related, ok := spec.rights_for(operands)
	if !ok || len(cmd.memory_refs) != 0 {return false}
	finalize := cmd.id == .finalize_media_upload && cmd.reader_account != ""
	if finalize {related.related[0], related.count = spec.secondary_right(.Media_Status), 1}
	if len(cmd.related) != int(related.count) {return false}
	attached := operands.attachments != nil
	for right in related.related[:related.count] {
		alias := cmd.account
		if right == spec.secondary_right(.Media_Status) {alias = cmd.reader_account}
		legacy := attached && !writer_dm(cmd.id) && cmd.credential == .OAuth1 && right != spec.secondary_right(.Media_Status)
		matches := 0
		for supplied in cmd.related {
			if supplied.right == right && auth.valid_name(supplied.account) &&
			   (supplied.account == alias || legacy) {matches += 1}
		}
		if matches != 1 {return false}
	}
	if (attached || finalize) && (!auth.valid_name(cmd.reader_account) || cmd.reader_account == cmd.account) {return false}
	if !attached && !finalize && related.actor == {} && cmd.reader_account != "" {return false}
	if mode == .Upload {
		if !media_operands_valid(cmd.operands) {return false}
		if attached {
			if len(cmd.read_grants) != len(operands.attachments) {return false}
			for file, i in operands.attachments {if cmd.read_grants[i] != file.ref.path {return false}}
		} else {
			ref, present := spec.value(operands, "filePath").(spec.File_Ref)
			if !present || len(cmd.read_grants) != 1 || cmd.read_grants[0] != ref.path {return false}
		}
	} else if cmd.id == .send_encrypted_chat_message {
		if !spec.absolute_input_path(cmd.protected_input.path) || len(cmd.read_grants) != 1 ||
		   cmd.read_grants[0] != cmd.protected_input.path {return false}
	} else if len(cmd.read_grants) != 0 || cmd.media_arguments != "" || cmd.protected_input != {} {return false}
	if cmd.output_path == "" {return len(cmd.create_grants) == 0 && !write_private_output(cmd.operands)}
	return (mode == .Write || mode == .Upload) && spec.absolute_input_path(cmd.output_path) &&
	       len(cmd.create_grants) == 1 && cmd.create_grants[0] == cmd.output_path &&
	       write_private_output(cmd.operands) && !slice.contains(cmd.read_grants, cmd.output_path)
}

@(private)
invocation_plan :: proc(op: ^Operation, ctx: ^soc.Context, preview: soc.Digest, phase: ^[1]soc.Phase,
                         media: ^Invocation_Media) -> (soc.Plan, soc.Category) {
	if op.command.id == .finalize_media_upload && len(op.command.related) == 1 {
		bound := invocation_media_bind(op, media)
		if bound != .Complete {return {}, bound}
		plan := prepare(op, preview, phase)
		recipe, ok := invocation_status_recipe(op, 1)
		if !ok {return {}, .Invalid}
		media.steps[0] = {1, recipe.phase.access, recipe.phase.authority, media.polls, time.Second, 5*time.Second}
		plan.materialize, plan.materialize_prefix = nil, invocation_finalize_prefix
		plan.processing = media.steps[:1]
		plan.build_check, plan.match_check, plan.check_delay = invocation_media_build_check,
			invocation_media_match_check, invocation_media_delay
		return plan, .Complete
	}
	if spec.get(op.command.id).effect != .Upload && op.command.operands.attachments == nil {
		return prepare(op, preview, phase), .Complete
	}
	bound := invocation_media_bind(op, media)
	if bound != .Complete {return {}, bound}
	if op.command.reconcile {return media_recovery_plan(op, ctx)}
	return invocation_media_plan(op, ctx, preview)
}

@(private)
invocation_publish_selected :: proc(op: ^Operation, ctx: ^soc.Context) -> soc.Category {
	parent, leaf, ok := file_parent(op.command.output_path)
	if !ok || !invocation_files_current(op) {return .Invalid}
	root, _, anchored := media_resolve_file(op.file_roots[:op.file_count], op.command.output_path)
	if !anchored || root < 0 {return .Denied}
	dir := open_file_root(parent)
	if dir < 0 {return .Denied}
	category := soc.Category.Denied
	if journal.private_directory(dir) {
		category = soc.publish_selected(ctx, op.main_access, dir, leaf, transmute([]u8)op.projected, WRITER_REPLY_BYTES)
	}
	if posix.close(dir) != .OK {return .Unknown}
	return category
}

@(private)
invocation_status_recipe :: proc(op: ^Operation, ordinal: u32) -> (Media_Status_Recipe, bool) {
	if !op.media.finalize {return media_status_recipe(&op.media.state, ordinal)}
	if ordinal != 1 {return {}, false}
	status := op.media.access[0]
	limits := transport.default_limits()
	limits.body = WRITER_REPLY_BYTES
	return {phase = {kind = .Status, right = spec.secondary_right(.Media_Status),
		access = status.access, authority = authority(op.command.origin)}, ordinal = 1,
		prefix = authorization_prefix(op), limits = limits}, true
}

@(private)
invocation_finalize_prefix :: proc(user: rawptr, ordinal: u32, phase: soc.Phase,
                                   prefix: []soc.Phase_Result, a: mem.Allocator) -> (soc.Wire, bool) {
	if len(prefix) != 0 {return {}, false}
	empty: soc.Outcome
	return materialize(user, ordinal, phase, &empty, a)
}

@(private)
invocation_capacity :: proc(env: ^sa.Env, role: sa.Profile, alias: string, a: mem.Allocator) -> (sa.Limits, bool) {
	summary, status := sa.observe(env, role, alias)
	if status != .Ok {return {}, false}
	defer auth.summary_destroy(&summary)
	policy, decoded := sa.policy_decode(summary.policy, env.owner, env.catalog, a)
	defer sa.policy_destroy(&policy, a)
	return policy.limits, decoded == .Ok
}

@(private)
invocation_media_cost :: proc(op: ^Operation) -> bool {
	m := op.media
	state := &m.state
	requests: [MAX_RELATED_RIGHTS+1]u32
	bytes: [MAX_RELATED_RIGHTS+1]u64
	// Use maximum-width provider IDs for the same request sizing that the
	// media preflight uses. The actual wire is checked again per phase.
	ids := [spec.MAX_ATTACHMENTS]string{"18446744073709551615", "18446744073709551614",
	                                    "18446744073709551613", "18446744073709551612"}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, op.allocator, op.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	for row in state.rows[:state.count] {
		defer mem.dynamic_arena_free_all(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		i := m.count
		limit := op.main.need.limits
		for binding, j in m.access[:m.count] {
			if row.access == binding.access {i, limit = j, m.rights[j].need.limits; break}
		}
		wire: soc.Wire
		valid: bool
		#partial switch row.kind {
		case .Standalone:
			wire, valid = state.standalone, true
		case .Publish:
			wire, valid = media_publish_wire(state, row, ids[:state.file_count], a)
		case:
			id := ids[0] if row.kind != .Initialize else ""
			wire, valid = media_upload_wire(state, row, id, a)
		}
		if !valid || requests[i] >= limit.requests {return false}
		requests[i] += 1
		cost := u64(len(wire.body))+u64(len(wire.prefix))+u64(len(wire.suffix))+wire.region.length
		if cost > limit.request_bytes-bytes[i] || u64(requests[i])*wire.limits.body > limit.response_bytes {return false}
		bytes[i] += cost
	}
	return true
}

@(private)
is_memory_command :: proc(cmd: ^Command) -> bool {
	return (cmd.id == .posts || cmd.id == .search_posts || cmd.id == .following_timeline) &&
	       len(cmd.related) == 1 && cmd.related[0] == (Related_Right{spec.secondary_right(.Memory_Read), cmd.account})
}

@(private)
invocation_policy_root :: proc(env: ^sa.Env, role: sa.Profile, alias, path: string,
                                a: mem.Allocator) -> (string, bool) {
	if !spec.absolute_input_path(path) {return "", false}
	summary, status := sa.observe(env, role, alias)
	if status != .Ok {return "", false}
	defer auth.summary_destroy(&summary)
	policy, decoded := sa.policy_decode(summary.policy, env.owner, env.catalog, a)
	defer sa.policy_destroy(&policy, a)
	if decoded != .Ok {return "", false}
	best := ""
	for root in policy.roots {
		if len(root) <= len(best) || len(root) >= len(path) {continue}
		if root == "/" || strings.has_prefix(path, root) && path[len(root)] == '/' {best = root}
	}
	if best == "" {return "", false}
	root, err := strings.clone(best, a)
	return root, err == nil
}

@(private)
invocation_close_resources :: proc(op: ^Operation) -> bool {
	media_closed := invocation_media_close(op)
	roots_closed := invocation_files_close(op)
	document_closed := protected_input_close(&op.protected)
	memory_closed := memory_close(op.memory)
	op.memory = nil
	return media_closed && roots_closed && document_closed && memory_closed
}

@(private)
invocation_media_right :: proc(op: ^Operation, need: sa.Need, legacy: bool) -> (sa.Binding, auth.Status) {
	binding: sa.Binding
	status: auth.Status
	if legacy {
		binding, status = account_bind_upload(op.env.account, need, &op.main, op.allocator)
	} else {
		binding, status = sa.bind(op.env.account, need, op.allocator)
	}
	if status != .Ok {return {}, status}
	identity, main := sa.binding_identity(&binding), sa.binding_identity(&op.main)
	if identity.subject != main.subject || identity.issuer != main.issuer {
		sa.binding_destroy(&binding)
		return {}, .Conflict
	}
	return binding, .Ok
}
