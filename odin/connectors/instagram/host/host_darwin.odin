package instagram_host

import "core:crypto"
import "core:crypto/hash"
import "core:mem"
import "core:sys/posix"
import ig ".."
import spec "../spec"
import reader "../reader"
import verifier "../verifier"
import writer "../writer"
import auth "../../auth"
import sa "../../socialauth"
import soc "../../soceffects"
import secret "../../secret"

Read_File :: proc(user: rawptr, root: posix.FD, ref: soc.File_Ref, out: []u8) -> bool
Prior :: proc(user: rawptr, command: spec.Command, access: soc.Access, generation: soc.Digest,
              intent: soc.Intent_ID) -> (writer.Predecessor, bool)
Capabilities :: struct {oembed: bool, messaging: writer.Features, digest: soc.Digest}

// This context is constructed by the owning host. Callbacks are synchronous.
// Feature, predecessor and challenge channels must come from independently
// trusted local policy or authenticated evidence.
Environment :: struct {
 auth_env: ^sa.Env,
 effects: ^soc.Context,
 root: posix.FD,
 root_name: string,
 user: rawptr,
 read_file: Read_File,
 prior: Prior,
 progress: Progress,
 verify_lease: proc(rawptr, ^sa.Binding, ^sa.Lease) -> bool,
 features: proc(rawptr, ^sa.Binding) -> Capabilities,
 challenge: proc(rawptr, ^sa.Binding) -> (string, secret.Secret, bool),
 private_challenge: proc(rawptr, spec.Command, ^sa.Binding) -> (string, secret.Secret, bool),
 private_login: sa.Private_Login,
}

Request :: struct {
 env: ^Environment,
 primary, auxiliary: sa.Binding,
 lease, extra: sa.Lease,
 access: soc.Access,
 primary_generation: soc.Digest,
 command: spec.Command,
 effects: soc.Context,
 host, target, input, method: string,
 expected_wire: soc.Digest,
 preview, launch: soc.Digest,
 feature_required: bool,
 feature: Capabilities,
 tail: soc.Intent_ID,
 tail_file: soc.File_Ref,
 tail_proof, tail_metadata: soc.Digest,
 tail_mode: Progress_Mode,
 upload_state: ^writer.Prepared,
 upload_intent: soc.Intent_ID,
 claim: soc.Attempt,
}

@(private)
right :: proc(id: spec.ID) -> sa.Right {
 return {sa.Operation(id), spec.get(id).name}
}

@(private)
need :: proc(command: spec.Command, p: sa.Profile, audience: sa.Origin, kind: sa.Credential_Kind,
             account, target, root: string) -> sa.Need {
 row := spec.get(command.operation)
 return {profile = p, origin = audience, credential = kind, account = account, right = right(row.id),
  grant = right(row.id), target = target, file_root = root,
  limits = {request_bytes = row.bounds.file_bytes, response_bytes = row.bounds.reply_bytes,
   file_bytes = row.bounds.file_bytes, requests = 1, seconds = 120}}
}

@(private)
open :: proc(request: ^Request, env: ^Environment, command: spec.Command, preview: soc.Digest,
            launch: soc.Digest, allocator: mem.Allocator) -> bool {
 if env == nil || env.auth_env == nil || env.effects == nil || request == nil {return false}
 row := spec.get(command.operation)
 id, login, selection, _ := spec.parts(command.operands)
 if row.id == .Invalid || id != row.id || login != command.login || command.account == "" ||
    (command.mode != .Status && spec.validate(id, command.operands) != .Ok) {return false}
 target := selection.values[.Target_Account]
 input := selection.values[.Input]
 if command.mode == .Status {
  if !spec.identifier(target) || selection.present != {.Target_Account} ||
     input != "" || row.effect != .Mutation {return false}
 }
 if input != "" {
  if env.root < 0 || env.root_name == "" ||
     (id == .Decode && (command.body_grant != input || command.read_grant != "")) ||
     (id != .Decode && (command.read_grant != input || command.body_grant != "")) {return false}
 } else if command.read_grant != "" || command.body_grant != "" {return false}
 if id == .OEmbed {
  if command.related_account == "" || command.related_account == command.account {return false}
 } else if command.related_account != "" {return false}
 if command.mode != .Status && (id == .Upload || id == .Publish) {
  if command.reader_account == "" ||
     !spec.predecessor_grant(id, command.reader_grant) {return false}
 } else if command.reader_account != "" || command.reader_grant != "" {return false}
 request.env, request.command, request.preview, request.launch = env, command, preview, launch
 request.input = input
 p := ig.profile(login, row.role)
 audience := ig.origin(login)
 kind := sa.Credential_Kind.Webhook_Secret if row.effect == .Verify else sa.Credential_Kind.Bearer
 root := env.root_name if input != "" else ""
 policy_target := target
 if command.mode != .Status && id != .Upload && id != .Publish {
  resource := ig.resource(selection)
  if resource != "" {policy_target = resource}
  if selection.values[.Recipient_Igsid] != "" {policy_target = selection.values[.Recipient_Igsid]}
 }
 request.primary, _ = sa.bind(env.auth_env, need(command, p, audience, kind, command.account, policy_target, root), allocator)
 if !request.primary.valid {return false}
 secondary: ^sa.Binding
 if id == .OEmbed {
  request.auxiliary, _ = sa.bind(env.auth_env, need(command, .Instagram_OEmbed, .Facebook, .Application,
    command.related_account, target, ""), allocator)
  secondary = &request.auxiliary
 } else if id == .Upload && command.mode != .Status {
  upload_account := selection.values[.Upload_Account]
  if upload_account == command.account {return false}
  request.auxiliary, _ = sa.bind(env.auth_env, need(command, p, .Instagram_Upload, .Bearer,
    upload_account, target, root), allocator)
  secondary = &request.auxiliary
 }
 rights := ig.digest("noko.instagram.rights.v1", row.name, command.account, target,
  command.read_grant, command.body_grant, command.related_account, command.reader_account, command.reader_grant)
 base, base_ok := ig.access_of(env.auth_env, id, command.account, login, selection, &request.primary, nil, rights)
 if !base_ok {return false}
 request.primary_generation = base.generation
 access, bound := ig.access_of(env.auth_env, id, command.account, login, selection, &request.primary, secondary, rights)
 if !bound {return false}
 request.access = access
 request.effects = env.effects^
 request.effects.user = request
 request.effects.authorize = authorize
 request.effects.wall_seconds = wall_seconds
 request.effects.live = live
 request.effects.fault = fault
 request.effects.post_claim = post_claim
 request.host = ig.graph_host(login)
 if secondary != nil {
  request.host = "graph.facebook.com" if id == .OEmbed else "rupload.facebook.com"
 }
 request.method = row.method
 return true
}

@(private)
close :: proc(request: ^Request) {
 sa.lease_destroy(&request.extra)
 sa.lease_destroy(&request.lease)
 sa.binding_destroy(&request.auxiliary)
 sa.binding_destroy(&request.primary)
 request^ = {}
}

@(private)
live :: proc(user: rawptr) -> bool {
 request := (^Request)(user)
 upstream := request.env.effects
 return upstream.live != nil && upstream.live(upstream.user)
}

@(private)
wall_seconds :: proc(user: rawptr) -> i64 {
 upstream := (^Request)(user).env.effects
 return upstream.wall_seconds(upstream.user) if upstream.wall_seconds != nil else 0
}

@(private)
fault :: proc(user: rawptr, cut: soc.Fault, ordinal: u32) -> bool {
 upstream := (^Request)(user).env.effects
 return upstream.fault == nil || upstream.fault(upstream.user, cut, ordinal)
}

@(private)
authorize_base :: proc(user: rawptr, a: soc.Authorization) -> bool {
 request := (^Request)(user)
 env := request.env
 if a.access != request.access || (a.file_path != "" && a.file_path != request.input) ||
    (a.http_authority != "" && (a.http_authority != request.host || a.http_target != request.target ||
      a.wire != request.expected_wire)) || (a.launch != {} && a.launch != request.launch) {
  return false
 }
 if env.effects.authorize == nil || !env.effects.authorize(env.effects.user, a) {return false}
 if !binding_current(env.auth_env, &request.primary) ||
    (request.auxiliary.valid && !binding_current(env.auth_env, &request.auxiliary)) {return false}
 if env.verify_lease != nil {
  if sa.lease_secret(&request.lease) != nil && !env.verify_lease(env.user, &request.primary, &request.lease) {return false}
  if sa.lease_secret(&request.extra) != nil && !env.verify_lease(env.user, &request.auxiliary, &request.extra) {return false}
 }
 return !request.feature_required || capabilities(request) == request.feature
}

@(private)
authorize :: proc(user: rawptr, a: soc.Authorization) -> bool {
 request := (^Request)(user)
 if !authorize_base(user, a) {return false}
 if request.tail != {} && a.point != .Status && request.tail_mode != .Recovery {
  scratch: mem.Dynamic_Arena
  mem.dynamic_arena_init(&scratch)
  defer mem.dynamic_arena_destroy(&scratch)
  _, checked := inspect_progress(request, request.tail, request.tail_file, request.tail_mode,
                                 mem.dynamic_arena_allocator(&scratch))
  if !checked {return false}
 }
 if request.claim != (soc.Attempt{}) && a.http_authority != "" &&
    (a.point == .Before_Send || a.point == .Publish) {
  return upload_claim_current(request)
 }
 return true
}

@(private)
binding_current :: proc(env: ^sa.Env, original: ^sa.Binding) -> bool {
 checked, status := sa.bind(env, original.need, context.allocator)
 defer sa.binding_destroy(&checked)
 if status != .Ok || sa.binding_snapshot(&checked) != sa.binding_snapshot(original) {return false}
 expires := checked.summary.expires_at
 return expires == 0 || expires > env.now(env.clock_ctx)
}

@(private)
lease :: proc(request: ^Request) -> bool {
 st: auth.Status
 request.lease, st = sa.lease(request.env.auth_env, &request.primary)
 if st != .Ok || !check_lease(request, &request.primary, &request.lease) {return false}
 if request.auxiliary.valid {
  request.extra, st = sa.lease(request.env.auth_env, &request.auxiliary)
  if st != .Ok || !check_lease(request, &request.auxiliary, &request.extra) {return false}
  primary := secret.expose(sa.lease_secret(&request.lease))
  other := secret.expose(sa.lease_secret(&request.extra))
  if request.command.operation == .OEmbed && len(primary) == len(other) &&
     crypto.compare_constant_time(transmute([]u8)primary, transmute([]u8)other) == 1 {return false}
 }
 return true
}

@(private)
check_lease :: proc(request: ^Request, binding: ^sa.Binding, value: ^sa.Lease) -> bool {
 env := request.env
 return env.verify_lease == nil || env.verify_lease(env.user, binding, value)
}

@(private)
credential :: proc(request: ^Request) -> soc.Credential {
 value := sa.lease_secret(&request.extra) if request.auxiliary.valid else sa.lease_secret(&request.lease)
 return {request.host, "Authorization", "OAuth " if request.command.operation == .Upload else "Bearer ", value}
}

@(private)
capabilities :: proc(request: ^Request) -> Capabilities {
 env := request.env
 if env.features == nil {return {}}
 return env.features(env.user, &request.primary)
}

@(private)
payload :: proc(request: ^Request, file: soc.File_Ref, allocator: mem.Allocator) -> ([]u8, bool) {
 if request.env.read_file == nil || file.length > spec.WEBHOOK_LIMIT {return nil, false}
 bytes, err := make([]u8, int(file.length), allocator)
 if err != nil {return nil, false}
 if !request.env.read_file(request.env.user, request.env.root, file, bytes) {return nil, false}
 hash_state: hash.Context
 hash.init(&hash_state, .SHA256)
 hash.update(&hash_state, bytes)
 return bytes, ig.finish(&hash_state) == file.digest
}

@(private)
pin :: proc(request: ^Request, pinned: ^soc.Checked_File, allocator: mem.Allocator) -> (soc.File_Ref, bool) {
 if request.input == "" {return {}, true}
 limit := spec.get(request.command.operation).bounds.file_bytes
 ref, seen := soc.file_preview(&request.effects, request.access, request.env.root, request.input, limit, allocator)
 if seen != .Complete {return {}, false}
 _, _, _, expected := spec.parts(request.command.operands)
 if expected != {} && (expected.path != ref.path || expected.sha256 != ref.digest || expected.length != ref.length) {
  return {}, false
 }
 return ref, soc.file_pin(&request.effects, request.access, request.env.root, ref, limit, pinned, allocator) == .Complete
}

@(private)
approval :: proc(ctx: ^soc.Context, command: spec.Command) -> (soc.Approval, bool) {
 value := soc.Approval{issued = command.issued, expires = command.expires}
 if value.issued == 0 && value.expires == 0 {
  ok: bool
  value.issued, value.expires, ok = approval_times(ctx.dir, command.intent)
  if !ok {return {}, false}
 }
 if !writer.decode_hex(value.id[:], command.intent) || !writer.decode_hex(value.confirm[:], command.confirm) ||
    value.issued <= 0 || value.expires <= value.issued || value.expires-value.issued != soc.APPROVAL_SECONDS {
  return {}, false
 }
 return value, true
}

@(private)
prepare :: proc(request: ^Request, state: ^writer.Prepared, pinned: ^soc.Checked_File,
                allocator: mem.Allocator) -> bool {
 command := request.command
 view, ok := command.operands.(spec.Write)
 if !ok {return false}
 ref, pinned_ok := pin(request, pinned, allocator)
 if !pinned_ok {return false}
 bytes: []u8
 if request.input != "" && command.operation != .Upload {
  bytes, ok = payload(request, ref, allocator)
  if !ok {return false}
 }
 previous: writer.Predecessor
 if command.operation == .Upload || command.operation == .Publish {
  token := view.selection.values[.Predecessor]
  id: soc.Intent_ID
  if !writer.decode_hex(id[:], token) {return false}
  if command.operation == .Upload && command.reader_grant == "upload" && request.env.progress != nil {
   progress, verified := inspect_progress(request, id, ref, request.tail_mode, allocator)
   if !verified {return false}
   previous, ok = progress.predecessor, true
   request.tail, request.tail_file = id, ref
   request.tail_proof, request.tail_metadata = progress.proof, progress.metadata
  } else if request.env.prior != nil {
   previous, ok = request.env.prior(request.env.user, command, request.access, request.primary_generation, id)
  } else {
   previous, ok = reopen_prior(request, id, allocator)
  }
  if !ok {return false}
 }
 caps := capabilities(request)
 input := writer.Input{
  view = view, access = request.access, credential = credential(request), file = ref,
  pinned = pinned if request.input != "" else nil, payload = bytes, predecessor = previous,
  scopes = sa.binding_identity(&request.primary).scopes, features = caps.messaging,
  preview = request.preview, primary_generation = request.primary_generation,
 }
 if !writer.prepare(state, input, allocator) {return false}
 if state.required_features != (writer.Features{}) {
  if caps.digest == {} {return false}
  request.feature_required, request.feature = true, caps
  operands := state.plan.operands
  h: hash.Context
  hash.init(&h, .SHA256)
  ig.frame_text(&h, "noko.instagram.feature-operands.v1")
  ig.frame(&h, operands[:])
  ig.frame(&h, caps.digest[:])
  state.plan.operands = ig.finish(&h)
 }
 if request.tail != {} {tail_seal(request, state, request.tail)}
 request.target = state.wire.target
 request.expected_wire = state.phases[0].wire
 return true
}

Result :: struct {code, written: int, outcome: soc.Outcome}

execute :: proc(env: ^Environment, command: spec.Command, preview, launch: soc.Digest,
                 out: []u8, allocator: mem.Allocator) -> Result {
 if command.mode == .Apply && !command.yes {return {code = 2}}
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena, allocator, allocator)
 defer mem.dynamic_arena_destroy(&arena)
 scratch := mem.dynamic_arena_allocator(&arena)
 request: Request
 defer close(&request)
 if !open(&request, env, command, preview, launch, scratch) {return {code = 4}}
 if command.mode == .Status {
  id: soc.Intent_ID
  if !writer.decode_hex(id[:], command.intent) {return {code = 2}}
  code, outcome := soc.status(&request.effects, request.access, id, nil, scratch)
  return render_receipt(code, outcome, "", out)
 }
 switch command.mode {
 case .Read:
  if command.operation == .OEmbed {
   request.feature = capabilities(&request)
   request.feature_required = true
   if !request.feature.oembed {return {code = 4}}
  }
  if !lease(&request) {return {code = 4}}
  return read(&request, out, scratch)
 case .Verify:
  if (command.operation == .Challenge && (preview != {} || launch != {} ||
      (env.challenge == nil && env.private_challenge == nil))) || !lease(&request) {
   return {code = 4}
  }
  return verify(&request, out, scratch)
 case .Preview, .Apply:
  pinned: soc.Checked_File
  state: writer.Prepared
  prepared := prepare(&request, &state, &pinned, scratch)
  result := Result{code = 2}
  if prepared {
   if command.mode == .Preview {
    yes, category := soc.issue(&request.effects, &state.plan)
    metadata_ok := true
    if category == .Complete && command.operation == .Upload {
     _, metadata_ok = write_upload_metadata(&request, &state, yes.id, true)
    }
    if category == .Complete && metadata_ok && save_times(&request.effects, yes) {
     n, good := render_preview(out, yes, &state)
     result = {code = 0 if good else 1, written = n}
    } else {result = {code = 1, outcome = {category = category}}}
   } else {
    yes, parsed := approval(&request.effects, command)
    if parsed && admit_apply(&request, &state, yes, scratch) && lease(&request) {
     state.wire.credential = credential(&request)
     status, outcome := soc.execute(&request.effects, &state.plan, yes, launch, nil, scratch)
     session := ""
     if outcome.category == .Complete && outcome.durable && state.session_len != 0 &&
        outcome.correlation_len != 0 &&
        outcome.evidence == writer.predecessor_evidence(.Create, request.primary_generation,
         state.view.selection.values[.Target_Account], string(outcome.correlation[:outcome.correlation_len]),
         string(state.session[:state.session_len]), 0) {
      session = string(state.session[:state.session_len])
     }
     result = render_receipt(status, outcome, session, out)
    }
   }
  }
  closed := soc.file_close(&pinned)
  if !closed {
   result.code = 1
   result.written = 0
  }
  return result
 case .Invalid, .Status, .Snapshot, .Config, .Doctor: return {code = 2}
 }
 return {code = 2}
}

@(private)
admit_apply :: proc(request: ^Request, state: ^writer.Prepared, yes: soc.Approval,
                    allocator: mem.Allocator) -> bool {
 if request.command.operation != .Upload {return true}
 if _, metadata := write_upload_metadata(request, state, yes.id, false); !metadata {return false}
 if request.tail != {} {
  if _, valid := soc.check_approval(&request.effects, &state.plan, yes, request.launch, true); valid {
   if _, sealed := inspect_progress(request, request.tail, request.tail_file, .Seal, allocator); !sealed {return false}
  }
  // An invalid or already consumed approval cannot create a sealed record.
  // Shared execution still checks the exact ID, confirmation and launch.
  request.tail_mode = .Sealed
 }
 request.upload_state, request.upload_intent = state, yes.id
 return true
}

@(private)
read :: proc(request: ^Request, out: []u8, allocator: mem.Allocator) -> Result {
 view, ok := request.command.operands.(spec.Read)
 if !ok {return {code = 4}}
 store: [soc.MAX_TARGET]u8
 path, built := reader.target(view, store[:])
 if !built {return {code = 2}}
 request.target = path
 defer request.target = ""
 auth_value := credential(request)
 wire := soc.Wire{method = .GET, authority = auth_value.host, target = path,
  credential = auth_value, limits = {body = spec.REPLY_LIMIT}}
 request.expected_wire, built = soc.wire_digest(&wire)
 if !built {return {code = 2}}
 n, result := reader.execute(&request.effects, request.access, view, auth_value, out, allocator)
 return {0 if result.category == .Complete else 5, n, result}
}

@(private)
verify :: proc(request: ^Request, out: []u8, allocator: mem.Allocator) -> Result {
 view, ok := request.command.operands.(spec.Verify)
 if !ok {return {code = 2}}
 if view.id == .Challenge {
  value: string
  supplied: secret.Secret
  available: bool
  if request.env.private_challenge != nil {
   value, supplied, available = request.env.private_challenge(request.env.user, request.command, &request.primary)
  } else if request.env.challenge != nil {
   value, supplied, available = request.env.challenge(request.env.user, &request.primary)
  }
  defer secret.destroy(&supplied)
  if !available {return {code = 4}}
  checked, granted := verifier.challenge(request.command.challenge_mode, value, sa.lease_secret(&request.lease), supplied)
  if !granted || !authorize(request, {point = .Publish, access = request.access}) {return {code = 4}}
  if len(checked) > len(out) {return {code = 1}}
  return {code = 0, written = copy(out, checked), outcome = {category = .Complete}}
 }
 if view.id != .Decode {return {code = 2}}
 pinned: soc.Checked_File
 ref, pinned_ok := pin(request, &pinned, allocator)
 result := Result{code = 5}
 if pinned_ok {
  raw, read_ok := payload(request, ref, allocator)
  if read_ok {
   n, verified := verifier.decode(raw, view.selection.values[.Signature], sa.lease_secret(&request.lease), out, allocator)
   if verified && authorize(request, {point = .Publish, access = request.access}) {
    result = {code = 0, written = n, outcome = {category = .Complete}}
   }
  }
 }
 if !soc.file_close(&pinned) {return {code = 1}}
 return result
}

bind :: proc(env: ^Environment, command: spec.Command, preview: soc.Digest, fresh: bool,
             allocator: mem.Allocator) -> (soc.Digest, bool) {
 return bind_impl(env, command, preview, fresh, false, allocator)
}

// The saved host binds the actual launch separately from the family policy
// sample. Only that host can supply the physical launch for execution.
bind_physical :: proc(env: ^Environment, command: spec.Command, preview: soc.Digest, fresh: bool,
                      allocator: mem.Allocator) -> (soc.Digest, bool) {
 return bind_impl(env, command, preview, fresh, true, allocator)
}

@(private)
bind_impl :: proc(env: ^Environment, command: spec.Command, preview: soc.Digest, fresh, physical_launch: bool,
                  allocator: mem.Allocator) -> (soc.Digest, bool) {
 if preview == {} {return {}, false}
 preview := preview
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena, allocator, allocator)
 defer mem.dynamic_arena_destroy(&arena)
 scratch := mem.dynamic_arena_allocator(&arena)
 request: Request
 defer close(&request)
 if !open(&request, env, command, preview, {}, scratch) {return {}, false}
 if command.mode != .Apply {
  h: hash.Context
  hash.init(&h, .SHA256)
  ig.frame_text(&h, "noko.instagram.saved-read.v1")
  ig.frame(&h, preview[:])
  ig.frame(&h, request.access.owner[:])
  ig.frame(&h, request.access.generation[:])
  ig.frame(&h, request.access.rights[:])
  _, login, selection, file := spec.parts(command.operands)
  ig.frame_text(&h, ig.graph_host(login))
  for key in spec.Key {ig.frame_text(&h, selection.values[key])}
  ig.frame(&h, file.sha256[:])
  return ig.finish(&h), true
 }
 yes, parsed := approval(&request.effects, command)
 if !parsed || !command.yes {return {}, false}
 pinned: soc.Checked_File
 state: writer.Prepared
 valid := prepare(&request, &state, &pinned, scratch)
 if !valid && !fresh && command.operation == .Upload && command.reader_grant == "upload" && env.progress != nil {
  if !soc.file_close(&pinned) {return {}, false}
  state = {}
  request.tail, request.tail_proof, request.tail_metadata = {}, {}, {}
  request.tail_mode = .Recovery
  valid = prepare(&request, &state, &pinned, scratch)
 }
 if valid && command.operation == .Upload {
  _, valid = write_upload_metadata(&request, &state, yes.id, false)
 }
 launch: soc.Digest
 if valid {
  h: hash.Context
  hash.init(&h, .SHA256)
  ig.frame_text(&h, "noko.instagram.saved-effect.v1")
  ig.frame(&h, preview[:])
  ig.frame(&h, request.access.owner[:])
  ig.frame(&h, request.access.generation[:])
  ig.frame(&h, request.access.rights[:])
  ig.frame(&h, state.plan.operands[:])
  ig.frame(&h, state.phases[0].wire[:])
  ig.frame(&h, yes.id[:])
  ig.frame(&h, yes.confirm[:])
  launch = ig.finish(&h)
  if !physical_launch {request.launch = launch}
  valid = false
  if request.tail_mode != .Recovery {
   _, valid = soc.check_approval(&request.effects, &state.plan, yes, request.launch, true)
  }
  if !valid && !fresh {
   recovery := true
   if request.tail != {} && request.tail_mode != .Recovery {
    _, recovery = inspect_progress(&request, request.tail, request.tail_file, .Recovery, scratch)
    request.tail_mode = .Recovery
   }
   if recovery {
    if physical_launch {request.launch = soc.workflow_consumed_launch(&request.effects, &state.plan, yes)}
    _, valid = soc.check_approval(&request.effects, &state.plan, yes, request.launch, false)
   }
  }
 }
 closed := soc.file_close(&pinned)
 return (launch if valid && closed else {}), valid && closed
}
