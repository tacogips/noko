package instagram_writer

import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:strings"
import ig ".."
import spec "../spec"
import soc "../../soceffects"
import secret "../../secret"

// The host obtains this from authenticated predecessor evidence and current
// status authority. Nothing in a provider response or operator argv is a grant.
Predecessor :: struct {
 intent: soc.Intent_ID,
 owner, generation: soc.Digest,
 operation: spec.ID,
 container, session: string,
 file: soc.File_Ref,
 acknowledged: u64,
 resumable, complete: bool,
}

Input :: struct {
 view: spec.Write,
 access: soc.Access,
 credential: soc.Credential,
 file: soc.File_Ref,
 pinned: ^soc.Checked_File,
 payload: []u8, // checked bytes from the pinned file for bounded JSON
 predecessor: Predecessor,
 scopes: string,
 features: Features,
 preview, primary_generation: soc.Digest,
}

// Owns only fixed storage and borrows its input and caller arena. Do not move
// while the plan borrows its phase, wire headers, references and callback state.
Prepared :: struct {
 plan: soc.Plan,
 phases: [1]soc.Phase,
 wire: soc.Wire,
 view: spec.Write,
 refs: [1]soc.File_Ref,
 handles: [1]^soc.Checked_File,
 fields: [3]soc.Field,
 target: [soc.MAX_TARGET]u8,
 offset, length: [32]u8,
 resumable: bool,
 required_features: Features,
 generation: soc.Digest,
 session: [4096]u8,
 session_len: int,
}

prepare :: proc(state: ^Prepared, input: Input, allocator: mem.Allocator) -> bool {
 if state == nil || state.plan.phases != nil || spec.validate(input.view.id, input.view) != .Ok ||
    input.access.family != .Instagram || input.access.operation != u16(input.view.id) ||
    input.access.owner == {} || input.access.rights == {} || input.access.generation == {} {return false}
 view := input.view
 row := spec.get(view.id)
 s := view.selection.values
 host := ig.graph_host(view.login)
 if view.id == .Upload {host = "rupload.facebook.com"}
 prefix := "OAuth " if view.id == .Upload else "Bearer "
 if input.credential.host != host || input.credential.header != "Authorization" ||
    input.credential.prefix != prefix {return false}
 if row.bounds.file_bytes != 0 {
  if input.pinned == nil || input.file.path != s[.Input] || input.file.digest == {} ||
     input.file.length == 0 || input.file.length > row.bounds.file_bytes || input.file.identity == {} {return false}
  if view.file != {} && (view.file.length != input.file.length || view.file.sha256 != input.file.digest) {
   return false
  }
  if view.id != .Upload {
   if u64(len(input.payload)) != input.file.length ||
      content_digest(input.payload) != input.file.digest {return false}
  } else if input.payload != nil {return false}
 } else if input.payload != nil || input.pinned != nil || input.file != {} {return false}
 if !predecessor_valid(input) {return false}
 state.view = view
 state.generation = input.primary_generation
 state.refs[0] = input.file
 state.handles[0] = input.pinned
 state.wire = {authority = host, method = .POST, credential = input.credential,
  limits = {body = row.bounds.reply_bytes}}
 dest := ig.Buffer{bytes = state.target[:]}
 if view.id == .Upload {
  path, valid := spec.upload_path(s[.Uri])
  if !valid {return false}
  ig.put(&dest, path)
  offset, _ := spec.decimal(s[.Offset])
  if offset >= input.file.length {return false}
  region := soc.Region{offset, input.file.length-offset}
  state.fields[0] = {"offset", fmt.bprintf(state.offset[:], "%d", offset)}
  state.fields[1] = {"file_size", fmt.bprintf(state.length[:], "%d", input.file.length)}
  state.fields[2] = {"Content-Type", "application/octet-stream"}
  state.wire.headers = state.fields[:]
  state.wire.region = region
  state.wire.file = input.pinned
  state.wire.correlation = s[.Creation_Id]
 } else {
  ig.graph_path(&dest, row, view.selection)
  bytes, content_type, ok := body(view, input.payload, input.scopes, input.features, allocator, &state.required_features)
  if !ok {return false}
  state.wire.body = bytes
  if content_type != "" {state.fields[0] = {"Content-Type", content_type}; state.wire.headers = state.fields[:1]}
  if row.method == "DELETE" {state.wire.method = .DELETE}
  if view.id == .Create {
   root, decoded := soc.decode_json(string(input.payload), soc.json_bounds(spec.JSON_LIMIT), allocator)
   if decoded != .Valid {return false}
   state.resumable = str(root, "upload_type") == "resumable"
  }
 }
 if dest.failed {return false}
 state.wire.target = ig.text(&dest)
 sealed, valid := soc.wire_digest(&state.wire)
 if !valid {return false}
 state.phases[0] = {mode = .Exact, wire = sealed, reply = ig.digest("noko.instagram.reply.v1", row.name)}
 target := s[.Target_Account]
 object := ig.resource(view.selection)
 if s[.Creation_Id] != "" {object = s[.Creation_Id]}
 if s[.Recipient_Igsid] != "" {object = s[.Recipient_Igsid]}
 state.plan = {
  access = input.access,
  resource = ig.digest("noko.instagram.resource.v1", target, object),
  action = ig.digest("noko.instagram.action.v1", row.name, target, object),
  operands = operand_digest(view, input.predecessor),
  preview = input.preview,
  phases = state.phases[:],
  user = state,
  materialize = materialize,
  match = match,
 }
 if input.pinned != nil {
  state.plan.files = state.refs[:]
  state.plan.pinned = state.handles[:]
 }
 return true
}

@(private)
content_digest :: proc(bytes: []u8) -> soc.Digest {
 h: hash.Context
 hash.init(&h, .SHA256)
 hash.update(&h, bytes)
 return ig.finish(&h)
}

@(private)
predecessor_valid :: proc(input: Input) -> bool {
 p := input.predecessor
 id := input.view.id
 if id != .Upload && id != .Publish {return p == {}}
 s := input.view.selection.values
 intent: soc.Intent_ID
 if !decode_hex(intent[:], s[.Predecessor]) || p.intent != intent || !p.complete ||
    p.owner != input.access.owner || p.container != s[.Creation_Id] || p.generation != input.primary_generation {
  return false
 }
 if id == .Publish {
  return (p.operation == .Create && !p.resumable) ||
         (p.operation == .Upload && p.resumable && p.file.length > 0 && p.acknowledged == p.file.length)
 }
 offset, _ := spec.decimal(s[.Offset])
 return p.resumable && p.session == s[.Uri] && p.acknowledged == offset && offset < input.file.length &&
        ((p.operation == .Create && offset == 0 && (p.file == {} || p.file == input.file)) ||
         (p.operation == .Upload && p.file == input.file))
}

decode_hex :: proc(out: []u8, encoded: string) -> bool {
 if !spec.hex_text(encoded, 2*len(out)) {return false}
 digit :: proc "contextless" (c: u8) -> u8 {return c-'0' if c <= '9' else c-'a'+10}
 for &item, i in out {item = digit(encoded[2*i])<<4 | digit(encoded[2*i+1])}
 return true
}

@(private)
operand_digest :: proc(view: spec.Write, previous: Predecessor) -> soc.Digest {
 h: hash.Context
 hash.init(&h, .SHA256)
 ig.frame_text(&h, "noko.instagram.operands.v1")
 op := spec.get(view.id)
 ig.frame_text(&h, op.name)
 ig.frame_text(&h, ig.graph_host(view.login))
 for key in spec.Key {
  ig.frame_text(&h, spec.KEY_NAMES[key])
  if key in view.selection.present {
   ig.frame_text(&h, "present")
   ig.frame_text(&h, view.selection.values[key])
  } else {ig.frame_text(&h, "absent")}
 }
 fields := view.selection.fields
 for field in fields[:view.selection.field_count] {ig.frame_text(&h, field)}
 p := previous
 ig.frame(&h, p.intent[:])
 ig.frame(&h, p.owner[:])
 ig.frame(&h, p.generation[:])
 ig.frame_text(&h, p.container)
 ig.frame_text(&h, p.session)
 return ig.finish(&h)
}

@(private)
materialize :: proc(user: rawptr, phase: u32, recipe: soc.Phase, predecessor: ^soc.Outcome,
                    allocator: mem.Allocator) -> (soc.Wire, bool) {
 state := (^Prepared)(user)
 if phase != 1 || recipe != state.phases[0] || predecessor == nil || predecessor.confirmed != 0 ||
    state.wire.credential == nil || state.wire.credential.?.value == nil {return {}, false}
 return state.wire, true
}

@(private)
match :: proc(user: rawptr, phase: u32, recipe: soc.Phase, wire: ^soc.Wire,
              response: ^soc.Response, allocator: mem.Allocator) -> soc.Receipt {
 state := (^Prepared)(user)
 if phase != 1 || recipe != state.phases[0] || wire == nil || response == nil {return {category = .Unknown}}
 root, decoded := soc.decode_json(string(response.body), soc.json_bounds(int(wire.limits.body)), allocator)
 if decoded != .Valid || root.kind != .Object {return {category = .Unknown}}
 if response.status < 200 || response.status >= 300 {
  graph_error, found := member(root, "error")
  code, has_code := member(graph_error, "code")
  if found && graph_error.kind == .Object && has_code && code.kind == .Number &&
     (response.status == 400 || response.status == 401 || response.status == 403) {
   if code.text == "100" || code.text == "190" || code.text == "200" {
    return {.Rejected, wire.correlation, content_digest(response.body), 0}
   }
  }
  return {category = .Unknown}
 }
 if has(root, "error") {return {category = .Unknown}}
 id := str(root, "id")
 category := soc.Category.Complete
 correlation := id
 acknowledged: u64
 evidence := content_digest(response.body)
 #partial switch state.view.id {
 case .Upload:
  success, _ := member(root, "success")
  if success.kind != .Bool || !success.flag || (id != "" && id != wire.correlation) {return {category = .Unknown}}
  correlation = wire.correlation
  acknowledged = wire.region.offset + wire.region.length
  evidence = predecessor_evidence(.Upload, state.generation, state.view.selection.values[.Target_Account],
                                  correlation, "", acknowledged)
 case .Create:
  if !spec.identifier(id) {return {category = .Unknown}}
  if state.resumable {
   uri := str(root, "uri")
   path, good := spec.upload_path(uri)
   if !good || len(path) <= len(id) || !strings.has_suffix(path, id) || path[len(path)-len(id)-1] != '/' {return {category = .Unknown}}
   if auth_value, attached := wire.credential.?; attached {
    token := secret.expose(auth_value.value)
    if token != "" && strings.contains(uri, token) {return {category = .Unknown}}
   }
   evidence = predecessor_evidence(.Create, state.generation, state.view.selection.values[.Target_Account], id, uri, 0)
   state.session_len = copy(state.session[:], uri)
  } else {
   evidence = predecessor_evidence(.Create, state.generation, state.view.selection.values[.Target_Account], id, "", 0)
  }
 case .Publish, .Reply:
  if !spec.identifier(id) {return {category = .Unknown}}
 case .Send, .Quick_Replies, .Button:
  recipient := str(root, "recipient_id")
  if recipient != state.view.selection.values[.Recipient_Igsid] || !spec.identifier(str(root, "message_id")) {
   return {category = .Unknown}
  }
  correlation = str(root, "message_id")
 case:
  success, _ := member(root, "success")
  if success.kind != .Bool || !success.flag {return {category = .Unknown}}
  correlation = ""
 }
 if credential, present := wire.credential.?; present {
  exposed := secret.expose(credential.value)
  if exposed != "" && strings.contains(correlation, exposed) {return {category = .Unknown}}
 }
 return {category, correlation, evidence, acknowledged}
}

// The authenticated receipt must name the original primary credential
// generation before it can authorize a separate operation on the container.
predecessor_evidence :: proc(id: spec.ID, generation: soc.Digest, account, container, session: string,
                             acknowledged: u64) -> soc.Digest {
 h: hash.Context
 hash.init(&h, .SHA256)
 ig.frame_text(&h, "noko.instagram.predecessor.v1")
 stamp := generation
 extent := u64le(acknowledged)
 ig.frame(&h, stamp[:])
 ig.frame_text(&h, spec.get(id).name)
 ig.frame_text(&h, account)
 ig.frame_text(&h, container)
 ig.frame_text(&h, session)
 ig.frame(&h, ([^]u8)(&extent)[:size_of(extent)])
 return ig.finish(&h)
}
