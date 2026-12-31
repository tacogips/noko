package x

import "core:crypto/hash"
import "core:strings"
import "core:mem"
import auth "../auth"
import store "../intentstore"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"
import transport "../transport"
import "spec"

// The account environment is owned by the host. The fixture fields are
// explicit callback and descriptor inputs, independent of ambient settings.
Environment :: struct {
	account: ^sa.Env,
	effects: soc.Context,
	origin: sa.Origin,
	credential: sa.Credential_Kind,
	invocation: ^Invocation,
	digest_fault: proc(user: rawptr, at: Digest_Cut) -> bool,
	cache_probe: Reader_Replace_Probe,
}

@(private)
Operation :: struct {
	env: ^Environment,
	command: Command,
	main, actor: sa.Binding,
	main_access, actor_access: soc.Access,
	main_lease, actor_lease: sa.Lease,
	signature: secret.Secret,
	wire, actor_wire: soc.Wire,
	seal, actor_seal: soc.Digest,
	expected_actor: string,
	projected: string,
	timeline: ^Timeline,
	allocator: mem.Allocator,
	media: ^Invocation_Media,
	file_roots: [2*MAX_FILE_RIGHTS]File_Root,
	file_bindings: [2*MAX_FILE_RIGHTS]sa.Binding,
	file_count: int,
	file_identities: [2*MAX_FILE_RIGHTS]Digest_Identity,
	protected: Protected_Input,
	memory: ^Memory_Invocation,
	memory_users: map[string]soc.JSON_Node,
}

@(private)
authority :: proc(origin: sa.Origin) -> string {
	#partial switch origin {
	case .X: return spec.ORIGIN
	case .Twitter: return spec.LEGACY_ORIGIN
	}
	return ""
}

@(private)
operation_close :: proc(op: ^Operation) {
	_ = invocation_close_resources(op)
	secret.destroy(&op.signature)
	sa.lease_destroy(&op.main_lease)
	sa.lease_destroy(&op.actor_lease)
	sa.binding_destroy(&op.actor)
	sa.binding_destroy(&op.main)
	op^ = {}
}

// Target selectors are public policy data. Multi-coordinate requests bind a
// domain-framed digest so separators in opaque identifiers cannot alias them.
target_selector :: proc(input: Command, allocator: mem.Allocator) -> (string, bool) {
	cmd := input
	if cmd.verb == .Status {return "", true}
	o := &cmd.operands
	if spec.get(o.id).effect == .Upload {return media_policy_target(o^, allocator)}
	if target, handled, valid := write_target(o^, allocator); handled {return target, valid}
	h: hash.Context
	composite := o.id == .posts || o.id == .search_posts || o.id == .create_direct_message_conversation ||
	             o.id == .add_list_member || o.id == .remove_list_member
	if composite {
		digest_init(&h, "noko.x.policy-target.v1")
		frame_number(&h, u64(o.id))
		#partial switch o.id {
		case .posts, .create_direct_message_conversation:
			list, _ := spec.value(o, "ids" if o.id == .posts else "participantIds").([]string)
			for item in list {frame(&h, item)}
		case .search_posts:
			frame(&h, param_text(o, "query"))
		case .add_list_member, .remove_list_member:
			frame(&h, param_text(o, "listId"))
			frame(&h, param_text(o, "userId"))
		}
		sum := finish(&h)
		constant: [64]u8
		digest_hex(sum, &constant)
		result, err := strings.concatenate({"sha256:", string(constant[:])}, allocator)
		return result, err == nil
	}
	for name in ([?]string{"postId", "replyToPostId", "quotedPostId", "targetUserId", "listId",
	                       "articleId", "participantId", "conversationId", "eventId"}) {
		if value := param_text(o, name); value != "" {return value, true}
	}
	return "", true
}

@(private)
right_of :: proc(id: spec.ID) -> sa.Right {
	right := spec.operation_right(id)
	return {sa.Operation(right.id), right.name}
}

@(private)
access :: proc(binding, second: ^sa.Binding, cmd: ^Command) -> soc.Access {
	h: hash.Context
	digest_init(&h, "noko.x.rights.v1")
	frame(&h, binding.need.right.name)
	frame(&h, binding.need.account)
	frame(&h, binding.need.target)
	frame(&h, cmd.target)
	if second != nil && second.valid {
		frame(&h, second.need.right.name)
		frame(&h, second.need.account)
	}
	return {.X, u16(binding.need.right.id), owner_digest(binding), finish(&h), generation_digest(binding, second)}
}

@(private)
command_valid :: proc(cmd: ^Command) -> bool {
	if cmd == nil || !spec.routable(cmd.id) || !auth.valid_name(cmd.account) {return false}
	flat, valid_flat := command_operands(cmd.operands)
	if cmd.verb != .Status && !valid_flat {return false}
	required := spec.operation_right(cmd.id) if cmd.verb == .Status else spec.primary_right(&flat)
	if required == {} || (cmd.primary != required && !(cmd.primary == {} &&
	   cmd.id <= .publish_article && required == spec.operation_right(cmd.id))) {return false}
	row := spec.get(cmd.id)
	if cmd.verb == .Status {
		return len(cmd.related) == 0 && len(cmd.read_grants) == 0 && len(cmd.create_grants) == 0 &&
		       cmd.media_arguments == "" && cmd.output_path == "" && cmd.protected_input == {} && !cmd.reconcile && !cmd.describe_media && !cmd.protected_graphql && len(cmd.memory_refs) == 0 &&
		       (row.effect == .Write || row.effect == .Upload) && cmd.approval.id != {} && cmd.approval.confirm == {} &&
		       cmd.operands.id == .Invalid && cmd.operands.args == nil && cmd.operands.select_fields == {} &&
		       cmd.operands.timeout_ms == 0 && cmd.operands.correlation == "" &&
		       cmd.operands.projection.fields == nil && cmd.operands.projection.root_alias == "" &&
		       cmd.operands.local.source == nil && cmd.operands.local.mode == nil && cmd.operands.attachments == nil &&
		       cmd.target == "" && cmd.reader_account == "" && cmd.previous == {}
	}
	mode, valid := spec.effective(&flat)
	if !valid || cmd.operands.id != cmd.id || (cmd.target != "" && !spec.digits(cmd.target, 19)) {return false}
	actor_needed := spec.actor_required(cmd.id)
	if actor_needed {
		if !auth.valid_name(cmd.reader_account) || cmd.reader_account == cmd.account {return false}
	}
	if !invocation_rights_valid(cmd, &flat, mode) {return false}
	if cmd.previous != {} && (cmd.verb != .Plan && cmd.verb != .Apply || cmd.reconcile || cmd.operands.attachments != nil) {
		return false
	}
	if cmd.reconcile && (cmd.verb != .Apply ||
	   (cmd.operands.attachments == nil && (cmd.id != .finalize_media_upload || cmd.reader_account == ""))) {
		return false
	}
	switch cmd.verb {
	case .Invalid, .Status: return false
	case .Read: return (mode == .Read || mode == .Stream) && cmd.approval == {}
	case .Plan: return spec.needs_approval(&flat) && cmd.approval == {}
	case .Apply:
		return spec.needs_approval(&flat) && cmd.approval.id != {} &&
		       (cmd.reconcile == (cmd.approval.confirm == {}))
	}
	return false
}

@(private)
init_operation :: proc(op: ^Operation, env: ^Environment, command: Command, allocator: mem.Allocator) -> (category: soc.Category) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.X_Admission, {0 = i64(command.verb), 1 = i64(command.id)})
		defer store.race_end(scope, i64(category))
	}
	if env == nil || env.account == nil || authority(env.origin) == "" {return .Denied}
	op.env, op.command, op.allocator = env, command, allocator
	if command.origin != env.origin || command.credential != env.credential {return .Denied}
	cmd := &op.command
	if !command_valid(cmd) {return .Invalid}

	if env.credential == .Application && cmd.target != "" {return .Invalid}
	if env.credential != .Bearer && env.credential != .OAuth1 && (env.credential != .Application || cmd.id != .update_stream_rules) {
		return .Denied
	}
	is_media := cmd.verb != .Status && (spec.get(cmd.id).effect == .Upload || cmd.operands.attachments != nil)
	if cmd.verb != .Status && (spec.get(cmd.id).effect == .Write || is_media) &&
	   !write_output_admitted(cmd.operands, cmd.output_path != "") {return .Denied}
	// Validate concrete JSON and request shape before inspecting an account.
	if cmd.verb != .Status {
		for parameter in spec.get(cmd.id).parameters {
			if raw, present := spec.value(&cmd.operands, parameter.name).(spec.Raw_JSON); present &&
			   preflight_input_json(string(raw), allocator) != .Valid {return .Invalid}
		}
	}
	if !is_media && cmd.protected_input.path == "" && cmd.verb != .Status && cmd.id != .following_timeline && spec.get(cmd.id).effect != .Stream {
		wire, valid := operation_wire(cmd, authority(env.origin), "1" if spec.actor_required(cmd.id) else "", allocator)
		if !valid {return .Invalid}
		_, sealed := soc.wire_digest(&wire)
		if !sealed {return .Invalid}
	}
	timeout := cmd.operands.timeout_ms if cmd.verb != .Status else 1000
	if cmd.protected_input.path != "" {
		if !protected_input_open(op, (timeout+999)/1000) {return .Denied}
	}
	policy_target, valid_target := target_selector(cmd^, allocator)
	if !valid_target {return .Invalid}
	request_bytes := u64(0)
	response_bytes := u64(0)
	if cmd.verb != .Status {
		request_bytes = u64(spec.MAX_DOCUMENT) if spec.get(cmd.id).effect == .Write else 0
		response_bytes = u64(8 * 1024 * 1024) if cmd.id == .search_posts else u64(spec.MAX_JSON_BYTES)
	}
	flat, _ := command_operands(cmd.operands)
	pair := spec.operation_right(cmd.id) if cmd.verb == .Status else spec.primary_right(&flat)
	right := sa.Right{sa.Operation(pair.id), pair.name}
	limits := sa.Limits{request_bytes = request_bytes, response_bytes = response_bytes,
		requests = 1, seconds = (timeout + 999) / 1000}
	if cmd.id >= .create_direct_message || cmd.primary == spec.secondary_right(.Rules_Validate) {
		if cmd.verb != .Status {limits.response_bytes = WRITER_REPLY_BYTES}
	}
	if is_media {
		capacity, admitted := invocation_capacity(env.account, profile(cmd.id, env.credential), cmd.account, allocator)
		if !admitted || capacity.file_bytes == 0 {return .Denied}
		limits.file_bytes = min(capacity.file_bytes, spec.MAX_FILE_BYTES)
		ceiling := u64(spec.MAX_DOCUMENT) if cmd.operands.attachments != nil else
		           u64(spec.MAX_FILE_BYTES + spec.MAX_DOCUMENT)
		limits.request_bytes = min(capacity.request_bytes, ceiling)
		limits.response_bytes = WRITER_REPLY_BYTES
	}
	if cmd.id == .following_timeline {limits.requests = u32(param_number(&cmd.operands, "maxUsers", 25)) + 2}
	if spec.get(cmd.id).effect == .Stream {
		event_limit := param_number(&cmd.operands, "maxEvents", 100)
		limits.seconds = u32(param_number(&cmd.operands, "durationSeconds", 30))
		limits.requests = 5 * u32(event_limit + 1)
		limits.response_bytes = 1024 * 1024 * 1024
	}
	grant := right
	if cmd.primary != {} {grant = {sa.Operation(cmd.primary.id), cmd.primary.name}}
	need := sa.Need{profile = profile(cmd.id, env.credential), origin = env.origin, credential = env.credential,
		account = cmd.account, right = right, grant = grant, target = policy_target, limits = limits}
	if is_media && cmd.operands.attachments == nil {
		root, found := invocation_policy_root(env.account, need.profile, cmd.account, cmd.read_grants[0], allocator)
		if !found {return .Denied}
		need.file_root = root
	}
	status: auth.Status
	when store.RACE_AUDIT {
		binding := store.race_begin(.Account_Bind, {0 = i64(need.right.id), 1 = i64(need.grant.id),
			2 = i64(need.origin), 3 = i64(need.credential)})
	}
	op.main, status = sa.bind(env.account, need, allocator)
	when store.RACE_AUDIT {store.race_end(binding, i64(status))}
	if status != .Ok {return .Denied}
	identity := sa.binding_identity(&op.main)
	if op.protected.binding.valid &&
	   generation_digest(&op.main, nil) != generation_digest(&op.protected.binding, nil) {return .Denied}
	if env.credential != .Application && (!spec.digits(identity.subject, 19) || (cmd.target != "" && cmd.target != identity.subject)) {
		return .Denied
	}
	op.expected_actor = identity.subject
	if cmd.verb != .Status && spec.actor_required(cmd.id) {
		reader_right := right_of(.account_me)
		op.actor, status = sa.bind(env.account, {profile = .X_Reader, origin = env.origin, credential = .Bearer,
			account = cmd.reader_account, right = reader_right, grant = reader_right,
			limits = {response_bytes = u64(spec.MAX_JSON_BYTES), requests = 1, seconds = limits.seconds}}, allocator)
		if status != .Ok {return .Denied}
		reader := sa.binding_identity(&op.actor)
		if reader.issuer != identity.issuer || reader.subject != identity.subject {return .Denied}
		op.actor_access = access(&op.actor, &op.main, cmd)
		op.actor_wire = {method = .GET, authority = authority(env.origin), target = "/2/users/me?user.fields=id",
			credential = soc.Credential{authority(env.origin), "Authorization", "Bearer ", nil}, limits = transport.default_limits()}
		op.actor_seal, _ = soc.wire_digest(&op.actor_wire)
		if op.actor_seal == {} {return .Invalid}
	}
	op.main_access = access(&op.main, &op.actor, cmd)
	if is_memory_command(cmd) {
		ready := memory_for_reader(op)
		if ready != .Complete {return ready}
	} else if !invocation_files_bind(op, limits) {return .Denied}
	if !is_media {invocation_extend_access(op)}
	if !is_media && cmd.verb != .Status && cmd.id != .following_timeline && spec.get(cmd.id).effect != .Stream {
		wire_allocator := allocator
		if op.protected.raw != nil {wire_allocator = mem.arena_allocator(&op.protected.arena)}
		wire, built := operation_wire(cmd, authority(env.origin), identity.subject, wire_allocator)
		if !built {return .Invalid}
		wire.credential = soc.Credential{wire.authority, "Authorization", authorization_prefix(op), nil}
		seal, sealed := soc.wire_digest(&wire)
		if !sealed {return .Invalid}
		op.wire, op.seal = wire, seal
	}
	return .Complete
}

@(private)
live :: proc(user: rawptr) -> (current: bool) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Liveness, {0 = 2})
		defer store.race_end(scope, i64(current))
	}
	op := cast(^Operation)user
	external := op.env.effects
	return external.live != nil && external.live(external.user)
}

@(private)
wall :: proc(user: rawptr) -> i64 {
	env := cast(^Operation)user
	callback := env.env.effects.wall_seconds
	return callback(env.env.effects.user) if callback != nil else 0
}

@(private)
fault :: proc(user: rawptr, point: soc.Fault, ordinal: u32) -> bool {
	external := (cast(^Operation)user).env.effects
	return external.fault == nil || external.fault(external.user, point, ordinal)
}

@(private)
authorize :: proc(user: rawptr, request: soc.Authorization) -> (admitted: bool) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.X_Authorization,
			{i64(request.point), i64(request.purpose), i64(request.phase),
			 i64(request.access.family), i64(request.access.operation), i64(request.method)})
		defer store.race_end(scope, i64(admitted))
		race_x_authorization(request)
	}
	op := cast(^Operation)user
	actor := op.actor.valid && request.access == op.actor_access
	point := request.purpose if request.purpose != .Invalid else request.point
	// The shared file inspector labels its digest read Preview, even while
	// rechecking the source on Apply. This grants only the exact file read.
	if op.media != nil && request.point == .Read && point == .Preview &&
	   request.file_path != "" && request.http_authority == "" {point = .Read}
	if actor {
		if point != .Read && point != .Publish && point != .Before_Send {return false}
	} else {
		if request.access != op.main_access {
			if op.media == nil || point != .Reconcile {return false}
			found := false
			for binding in op.media.access[:op.media.count] {
				if binding.access == request.access && request.access.operation == u16(spec.Secondary_Right.Media_Status) {
					found = true
					break
				}
			}
			if !found {return false}
		}
		#partial switch point {
		case .Read:
			if op.command.verb != .Read && !(request.file_path != "" &&
			   (op.command.verb == .Plan || op.command.verb == .Apply)) {return false}
		case .Reconcile: if op.media == nil || op.command.verb != .Apply {return false}
		case .Preview: if op.command.verb != .Plan {return false}
		case .Apply: if op.command.verb != .Apply {return false}
		case .Status: if op.command.verb != .Status && op.command.verb != .Apply {return false}
		case .Before_Send, .Publish:
			if op.command.verb != .Apply && op.command.verb != .Read {return false}
		case: return false
		}
	}
	if !invocation_file_allowed(op, request) {return false}
	if request.http_authority != "" {
		wire := &op.actor_wire if actor else &op.wire
		seal := op.actor_seal if actor else op.seal
		if !actor && op.media != nil && op.media.seal != {} {wire, seal = &op.media.sent, op.media.seal}
		if request.http_authority != wire.authority || request.http_target != wire.target ||
		   request.method != wire.method || request.wire != seal || request.x_upload != wire.x_upload {return false}
	}
	external := op.env.effects
	if external.authorize != nil && !race_x_check(33, external.authorize(external.user, request)) {return false}
	return memory_current(op.memory) && protected_input_current(op) && invocation_files_current(op) && invocation_media_current(op) &&
	       race_revalidate(op.env.account, &op.main, 1) == .Ok &&
	       (!op.actor.valid || race_revalidate(op.env.account, &op.actor, 2) == .Ok)
}

@(private)
effects_context :: proc(op: ^Operation) -> soc.Context {
	ctx := op.env.effects
	ctx.user, ctx.live, ctx.authorize, ctx.wall_seconds, ctx.fault = op, live, authorize, wall, fault
	return ctx
}

@(private)
actor_build :: proc(user: rawptr, cursor: string, allocator: mem.Allocator) -> (soc.Wire, bool) {
	_ = allocator
	op := cast(^Operation)user
	return op.actor_wire, cursor == ""
}

@(private)
actor_decode :: proc(user: rawptr, response: ^soc.Response, allocator: mem.Allocator) -> (soc.Page, bool) {
	op := cast(^Operation)user
	root, valid := reply_object(response, allocator)
	data, has_data := member_kind(root, "data", .Object)
	id, has_id := member_kind(data, "id", .String)
	return {items = 1}, valid && has_data && has_id && !provider_errors(root) && id.text == op.expected_actor
}

@(private)
verify_actor :: proc(op: ^Operation) -> bool {
	if !op.actor.valid {return true}
	if !live(op) {return false}
	status: auth.Status
	op.actor_lease, status = sa.lease(op.env.account, &op.actor)
	if status != .Ok {return false}
	token := sa.lease_secret(&op.actor_lease)
	op.actor_wire.credential = soc.Credential{op.actor_wire.authority, "Authorization", "Bearer ", token}
	ctx := effects_context(op)
	got, count := soc.read_pages(&ctx, op.actor_access, "", {1, spec.MAX_JSON_BYTES, 1, spec.MAX_CURSOR_BYTES},
		actor_build, actor_decode, op.allocator)
	op.actor_wire.credential = soc.Credential{op.actor_wire.authority, "Authorization", "Bearer ", nil}
	sa.lease_destroy(&op.actor_lease)
	return got.category == .Complete && count == 1
}

@(private)
materialize :: proc(user: rawptr, ordinal: u32, recipe: soc.Phase, previous: ^soc.Outcome,
                    allocator: mem.Allocator) -> (soc.Wire, bool) {
	_ = allocator
	op := cast(^Operation)user
	if ordinal != 1 || recipe.mode != .Exact || recipe.wire != op.seal || previous.confirmed != 0 ||
	   !verify_actor(op) {return {}, false}
	status: auth.Status
	when store.RACE_AUDIT {
		leasing := store.race_begin(.Account_Lease, {0 = i64(ordinal)})
	}
	op.main_lease, status = sa.lease(op.env.account, &op.main)
	when store.RACE_AUDIT {store.race_end(leasing, i64(status))}
	if status != .Ok {return {}, false}
	wire := op.wire
	if !attach_credential(op, &wire) {return {}, false}
	return wire, true
}

@(private)
match_phase :: proc(user: rawptr, ordinal: u32, recipe: soc.Phase, wire: ^soc.Wire, reply: ^soc.Response,
                    allocator: mem.Allocator) -> soc.Receipt {
	op := cast(^Operation)user
	if ordinal != 1 || recipe.wire != op.seal || wire.target != op.wire.target {return {}}
	receipt, projection := match_bound_write(op.command.operands, op.seal, wire, reply,
		{actor = op.expected_actor, private_output = op.command.output_path != "",
		 forbidden = {secret.expose(sa.lease_secret(&op.main_lease)), secret.expose(op.signature)}}, allocator)
	if projection != "" {
		bytes, err := make([]u8, len(projection), op.allocator)
		if err != nil {return {}}
		copy(bytes, projection)
		op.projected = string(bytes)
	}
	return receipt
}

@(private)
prepare :: proc(op: ^Operation, preview: soc.Digest, phase: ^[1]soc.Phase) -> soc.Plan {
	h: hash.Context
	digest_init(&h, "noko.x.resource.v1")
	frame(&h, op.main.need.target)
	// Resource uses the operation so that two unrelated submissions do not
	// share an accidental target solely because their IDs have equal spelling.
	frame_number(&h, u64(op.command.id))
	resource := finish(&h)
	digest_init(&h, "noko.x.action.v1")
	frame_bytes(&h, resource[:])
	frame(&h, op.command.operands.correlation)
	action := finish(&h)
	digest_init(&h, "noko.x.operands.v1")
	frame_bytes(&h, op.seal[:])
	frame_number(&h, u64(op.command.operands.timeout_ms))
	for field in op.command.operands.select_fields.fields[:op.command.operands.select_fields.count] {
		frame(&h, field)
	}
	if op.protected.raw != nil {
		frame(&h, "noko.x.protected-input.v1")
		frame(&h, op.command.protected_input.path)
		frame_bytes(&h, op.protected.digest[:])
		frame_number(&h, u64(op.protected.identity.device))
		frame_number(&h, u64(op.protected.identity.inode))
	}
	if op.command.operands.projection.fields != nil {
		projected, ok := write_projection_digest(op.command.operands)
		if !ok {return {}}
		frame_bytes(&h, projected[:])
	}
	operands := finish(&h)
	digest_init(&h, "noko.x.reply.v1")
	frame_number(&h, u64(op.command.id))
	phase[0] = {mode = .Exact, wire = op.seal, reply = finish(&h)}
	return {access = op.main_access, resource = resource, action = action, operands = operands,
		previous = op.command.previous, preview = preview, phases = phase[:1], user = op, materialize = materialize, match = match_phase}
}

@(private)
exit_code :: proc(result: soc.Category) -> int {
	#partial switch result {
	case .Complete: return 0
	case .Invalid, .Denied: return 2
	}
	return 1
}

@(private)
read_build :: proc(user: rawptr, cursor: string, allocator: mem.Allocator) -> (soc.Wire, bool) {
	_ = allocator
	op := cast(^Operation)user
	return op.wire, cursor == ""
}

@(private)
read_decode :: proc(user: rawptr, response: ^soc.Response, allocator: mem.Allocator) -> (soc.Page, bool) {
	op := cast(^Operation)user
	if op.command.primary == spec.secondary_right(.Rules_Validate) {
		page, projection, ok := rule_validation_reply(op.command.operands, op.command.primary, response,
			{forbidden = {secret.expose(sa.lease_secret(&op.main_lease)), secret.expose(op.signature)}}, allocator)
		if !ok {return {}, false}
		owned, err := strings.clone(projection, op.allocator)
		if err != nil {return {}, false}
		op.projected = owned
		return page, true
	}
	root, ok := reply_object(response, allocator)
	if !ok {return {}, false}
	o := &op.command.operands
	data, _ := soc.json_member(root, "data")
	includes, _ := soc.json_member(root, "includes")
	read_fields := o.select_fields.fields[:o.select_fields.count]
	out := buffer_start(spec.MAX_JSON_BYTES, op.allocator)
	count := 1
	partial := provider_errors(root)
	if o.id == .account_me {
		id, valid_id := member_kind(data, "id", .String)
		owner, valid_owner := member_kind(data, "username", .String)
		if partial || !valid_id || !valid_owner || owner.text == "" || id.text != op.expected_actor ||
		   !project_item(&out, data, includes, read_fields, true) {return {}, false}
	} else {
		meta, has_meta := member_kind(root, "meta", .Object)
		if data.kind == .Null && (has_meta || partial) {data.kind = .Array}
		if data.kind != .Array {return {}, false}
		expected, _ := spec.value(o, "ids").([]string)
		count = len(data.items)
		if count > 100 || (o.id == .posts && count > len(expected)) {return {}, false}
		put(&out, "{\"posts\":[")
		for post, index in data.items {
			id, valid_id := member_kind(post, "id", .String)
			if !valid_id || !spec.digits(id.text, 19) {return {}, false}
			for prior in data.items[:index] {
				previous, _ := soc.json_member(prior, "id")
				if previous.text == id.text {return {}, false}
			}
			if o.id == .posts {
				requested := false
				for value in expected {if value == id.text {requested = true; break}}
				if !requested {return {}, false}
			}
			if index != 0 {put(&out, ",")}
			merged := Reader_Includes{raw = includes, memory = op.memory_users}
			if !project_item(&out, post, includes, read_fields, false, &merged) {return {}, false}
		}
		if o.id == .posts && count != len(expected) {partial = true}
		token, present := soc.json_member(meta, "next_token")
		if present && (token.kind != .String || !spec.clean(token.text, spec.MAX_CURSOR_BYTES)) {return {}, false}
		if current := param_text(o, "nextToken"); current != "" && present && token.text == current {return {}, false}
		put(&out, "],\"pageInfo\":")
		page_info(&out, meta, count)
		put(&out, ",\"complete\":")
		write_value(&out, !partial)
		put(&out, "}")
	}
	if out.failed {return {}, false}
	op.projected = buffer_text(&out)
	return {items = u64(count), partial = partial}, true
}

@(private)
read_operation :: proc(op: ^Operation, ctx: ^soc.Context, out: []u8) -> (int, soc.Outcome) {
	if !live(op) {return 2, {category = .Denied}}
	status: auth.Status
	op.main_lease, status = sa.lease(op.env.account, &op.main)
	if status != .Ok {return 2, {category = .Denied}}
	if !attach_credential(op, &op.wire) {return 2, {category = .Denied}}
	validation := op.command.primary == spec.secondary_right(.Rules_Validate)
	bounds := soc.Read_Bounds{1, op.wire.limits.body, 1 if validation else 100, spec.MAX_CURSOR_BYTES}
	pages, items := soc.read_pages(ctx, op.main_access, "", bounds,
		read_build, read_decode, op.allocator)
	result := pages
	if validation {
		// The accepted page and its summary item are read evidence. A
		// validation POST never confirms a mutation phase.
		result.confirmed = 0
		if pages.confirmed == 0 || items == 0 {return exit_code(result.category), result}
	}
	if result.category != .Complete && result.category != .Partial {return exit_code(result.category), result}
	if len(op.projected) == 0 || len(op.projected) > len(out) {return 1, result}
	result.written = copy(out, op.projected)
	return exit_code(result.category), result
}

// Inputs and callbacks remain borrowed through this synchronous call.
execute :: proc(env: ^Environment, command: Command, out: []u8,
                allocator: mem.Allocator, preview: soc.Digest = {}, launch: soc.Digest = {}) -> (int, soc.Outcome) {
	if len(out) < 512 || (command.verb == .Apply && !race_x_check(1, (preview == {}) == (launch == {}))) ||
	   (command.verb != .Apply && launch != {}) {return 2, {category = .Invalid}}
	if command.id == .digest {return local_digest_execute(env, command, out, preview, launch, allocator)}
	if command.id == .collect {return invocation_collect_execute(env, command, out, preview, launch, allocator)}
	if command.verb == .Read && command.operands.projection.fields != nil &&
	   spec.get(command.id).effect == .Read {
		return reader_execute(env, command, .Fail, out, allocator, false)
	}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, allocator, allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	op: Operation
	defer operation_close(&op)
	categorized := init_operation(&op, env, command, mem.dynamic_arena_allocator(&scratch))
	if categorized != .Complete {return exit_code(categorized), {category = categorized}}
	ctx := effects_context(&op)
	switch command.verb {
	case .Invalid: return 2, {category = .Invalid}
	case .Status:
		return soc.status(&ctx, op.main_access, command.approval.id, out, allocator)
	case .Read:
		if spec.get(command.id).effect == .Stream {return 2, {category = .Invalid}}
		code, result := 0, soc.Outcome{}
		if command.id == .following_timeline {
			code, result = timeline_run(&op, &ctx, out)
		} else {code, result = read_operation(&op, &ctx, out)}
		if !invocation_close_resources(&op) {return 1, {category = .Unsent}}
		return code, result
	case .Plan, .Apply:
		phase: [1]soc.Phase
		media: Invocation_Media
		defer invocation_media_close(&op)
		plan, prepared := invocation_plan(&op, &ctx, preview, &phase, &media)
		when store.RACE_AUDIT {store.race_point(.Plan_Preparation, i64(prepared))}
		if prepared != .Complete {return exit_code(prepared), {category = prepared}}
		if command.verb == .Plan {
			if !verify_actor(&op) {return 2, {category = .Denied}}
			approval, result := soc.issue(&ctx, &plan)
			if result != .Complete {return exit_code(result), {category = result}}
			if !save_clock(ctx.dir, approval) || !media_recovery_save(&op, command, &ctx, &plan, approval.id) {
				return 1, {category = .Unsent}
			}
			n, rendered := soc.render_approval(out, approval)
			if !rendered {return 1, {category = .Unsent}}
			n, rendered = invocation_preview_metadata(&op, &plan, out, n)
			if !rendered {return 1, {category = .Unsent, intent = approval.id}}
			if !invocation_close_resources(&op) {return 1, {category = .Unsent, intent = approval.id}}
			return 0, {category = .Complete, intent = approval.id, written = n, durable = true}
		}
		approval := command.approval
		if command.reconcile {
			if preview != {} || launch != {} {return 2, {category = .Invalid}}
			out_code, outcome := soc.reconcile_processing(&ctx, &plan, approval.id, out, allocator)
			return (out_code if invocation_close_resources(&op) else 1), outcome
		}
		if !load_clock(ctx.dir, &approval) {return 2, {category = .Denied}}
		receipt: [256]u8
		code, result := soc.execute(&ctx, &plan, approval, launch, receipt[:], allocator)
		if launch != {} && result.category == .Complete && op.projected == "" {
			// A reopened family receipt never substitutes for a missing
			// saved host result.
			return 1, {category = .Unknown, intent = command.approval.id}
		}
		n := result.written
		if n > len(out) {return 1, result}
		if race_x_check(29, op.projected != "" && result.durable && (result.category == .Complete || result.category == .Partial)) {
			if !authorize(&op, {point = .Publish, purpose = .Apply, access = op.main_access, intent = command.approval.id, launch = launch}) {
				return 1, {category = .Unknown, intent = command.approval.id}
			}
			if op.command.output_path != "" {
				published := invocation_publish_selected(&op, &ctx)
				if published != .Complete {result.written = 0; return 1, result}
				op.projected = ""
			}
			if op.projected != "" && len(op.projected) > len(out) - n - 1 {result.written = 0; return 1, result}
			if op.projected != "" {
				copy(out[n:], op.projected)
				out[n + len(op.projected)] = '\n'
				result.written += len(op.projected) + 1
			}
		}
		copy(out, receipt[:n])
		if !invocation_close_resources(&op) {return 1, result}
		return code, result
	}
	return 2, {category = .Invalid}
}

// Saved identity construction performs account metadata inspection only.
// An omitted launch is recovered only from the authenticated consumed record.
bind_workflow :: proc(env: ^Environment, command: Command, preview, launch: soc.Digest, fresh: bool,
                      allocator: mem.Allocator) -> (soc.Digest, bool) {
	if preview == {} || (command.verb != .Apply && command.verb != .Read) {return {}, false}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, allocator, allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	op: Operation
	defer operation_close(&op)
	if spec.get(command.id).effect == .Stream {
		return saved_stream_binding(env, command, preview, mem.dynamic_arena_allocator(&scratch))
	}
	if command.id == .digest {
		return local_digest_binding(env, command, preview, launch, fresh, mem.dynamic_arena_allocator(&scratch))
	}
	if command.id == .collect {
		return collection_workflow_binding(env, command, preview, fresh, mem.dynamic_arena_allocator(&scratch))
	}
	if init_operation(&op, env, command, mem.dynamic_arena_allocator(&scratch)) != .Complete {return {}, false}
	h: hash.Context
	digest_init(&h, "noko.x.workflow.v1")
	preview_copy := preview
	frame_bytes(&h, preview_copy[:])
	frame_bytes(&h, op.main_access.rights[:])
	frame_bytes(&h, op.main_access.generation[:])
	#partial switch command.verb {
	case .Read:
		frame_bytes(&h, op.seal[:])
		frame_number(&h, u64(command.id))
		operands := command.operands
		for field in operands.select_fields.fields[:operands.select_fields.count] {frame(&h, field)}
		for parameter in spec.get(command.id).parameters {
			v := spec.value(&operands, parameter.name)
			frame_number(&h, u64(v != nil))
			if v == nil {continue}
			buf := buffer_start(spec.MAX_DOCUMENT, op.allocator)
			write_value(&buf, v)
			if buf.failed {return {}, false}
			frame(&h, buffer_text(&buf))
		}
		frame_number(&h, u64(operands.timeout_ms))
		if operands.projection.fields != nil {
			frame(&h, "noko.x.read-projection.v1")
			frame(&h, operands.projection.root_alias)
			for field in operands.projection.fields {
				frame(&h, field.field)
				frame(&h, field.alias)
				frame_number(&h, u64(field.parent))
			}
		}
	case .Apply:
		phases: [1]soc.Phase
		media: Invocation_Media
		defer invocation_media_close(&op)
		approval := command.approval
		ctx := effects_context(&op)
		plan, prepared := invocation_plan(&op, &ctx, preview, &phases, &media)
		if prepared != .Complete {return {}, false}
		if !load_clock(ctx.dir, &approval) {return {}, false}
		identity, checked := soc.check_workflow_binding(&ctx, &plan, approval, launch, fresh)
		if !checked {return {}, false}
		if op.media != nil {
			frame_bytes(&h, op.main_access.rights[:])
			frame_bytes(&h, op.main_access.generation[:])
		}
		frame_bytes(&h, identity[:])
		frame_bytes(&h, approval.id[:])
		frame_bytes(&h, approval.confirm[:])
		if !invocation_close_resources(&op) {return {}, false}
	}
	sealed := finish(&h)
	return sealed, invocation_close_resources(&op)
}


@(private)
authorization_prefix :: proc(op: ^Operation) -> string {
	return "OAuth " if op.env.credential == .OAuth1 else "Bearer "
}

@(private)
attach_credential :: proc(op: ^Operation, wire: ^soc.Wire) -> bool {
	token := sa.lease_secret(&op.main_lease)
	if token == nil {return false}
	if op.env.credential == .OAuth1 {
		secret.destroy(&op.signature)
		signed: bool
		op.signature, signed = sign_oauth1(wire, token, wall(op), context.allocator)
		if !signed {return false}
		token = op.signature
	}
	wire.credential = soc.Credential{wire.authority, "Authorization", authorization_prefix(op), token}
	return true
}
