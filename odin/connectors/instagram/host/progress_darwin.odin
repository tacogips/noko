package instagram_host

import "core:crypto"
import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import ig ".."
import spec "../spec"
import writer "../writer"
import sa "../../socialauth"
import soc "../../soceffects"

Progress_Mode :: enum {Current, Seal, Sealed, Recovery}

// The attempt and correlation come from the shared, locked inspection.
// Output may borrow the command, pinned file reference and caller's arena.
Progress_Input :: struct {
 command: spec.Command,
 file: soc.File_Ref,
 primary, auxiliary: soc.Digest,
 access: soc.Access,
 primary_generation: soc.Digest,
 attempt: soc.Attempt,
 correlation: string,
 mode: Progress_Mode,
 expected_proof, expected_metadata: soc.Digest,
}

Progress :: proc(user: rawptr, input: Progress_Input, allocator: mem.Allocator) ->
                 (writer.Predecessor, soc.Digest, soc.Digest, bool)
Progress_Signature :: proc(user: rawptr, signed: []u8) -> ([]u8, bool)

@(private)
Progress_Inspection :: struct {
 request: ^Request,
 input: Progress_Input,
 predecessor: writer.Predecessor,
 proof, metadata: soc.Digest,
}

@(private)
progress_inspect :: proc(user: rawptr, attempt: soc.Attempt, correlation: string, allocator: mem.Allocator) -> bool {
 check := (^Progress_Inspection)(user)
 env := check.request.env
 check.input.attempt, check.input.correlation = attempt, correlation
 ok: bool
 check.predecessor, check.proof, check.metadata, ok = env.progress(env.user, check.input, allocator)
 return ok && check.proof != {} && check.metadata != {} &&
        (check.input.expected_proof == {} || check.input.expected_proof == check.proof) &&
        (check.input.expected_metadata == {} || check.input.expected_metadata == check.metadata)
}

@(private)
inspect_progress :: proc(request: ^Request, id: soc.Intent_ID, file: soc.File_Ref, mode: Progress_Mode,
                         allocator: mem.Allocator) -> (Progress_Inspection, bool) {
 old, bound := prior_access(request, allocator)
 if !bound || spec.ID(old.operation) != .Upload || request.env.progress == nil ||
    !request.auxiliary.valid || !binding_current(request.env.auth_env, &request.auxiliary) {return {}, false}
 old.generation = request.access.generation
 active := request.access
 progress := Progress_Inspection{request = request, input = {
  command = request.command, file = file, access = active, primary_generation = request.primary_generation,
  primary = ig.binding_digest(sa.binding_snapshot(&request.primary)),
  auxiliary = ig.binding_digest(sa.binding_snapshot(&request.auxiliary)),
  mode = mode, expected_proof = request.tail_proof, expected_metadata = request.tail_metadata,
 }}
 request.access = old
 defer request.access = active
 // The prior lock is never held across acquisition of the successor lock.
 // The inspection authorizes current accounts but must not recurse into itself.
 inspect_ctx := request.effects
 inspect_ctx.authorize = authorize_base
 if !soc.inspect_upload(&inspect_ctx, old, id, &progress, progress_inspect, allocator) {return {}, false}
 return progress, true
}

@(private)
tail_seal :: proc(request: ^Request, state: ^writer.Prepared, previous: soc.Intent_ID) {
 previous := previous
 operands, action := state.plan.operands, state.plan.action
 h: hash.Context
 hash.init(&h, .SHA256)
 ig.frame_text(&h, "noko.instagram.tail-operands.v1")
 ig.frame(&h, operands[:])
 ig.frame(&h, request.tail_proof[:])
 ig.frame(&h, request.tail_metadata[:])
 state.plan.operands = ig.finish(&h)
 hash.init(&h, .SHA256)
 ig.frame_text(&h, "noko.instagram.tail.v1")
 ig.frame(&h, action[:])
 ig.frame(&h, previous[:])
 state.plan.action = ig.finish(&h)
}

// Called only from the local host's progress callback under inspect_upload.
// The returned session and path borrow the caller arena.
local_progress :: proc(ctx: ^soc.Context, input: Progress_Input, now: i64, user: rawptr,
                       verify: Progress_Signature, allocator: mem.Allocator) -> (writer.Predecessor, soc.Digest, soc.Digest, bool) {
 command := input.command
 if ctx == nil || verify == nil || now <= 0 || command.operation != .Upload ||
    command.reader_grant != "upload" || command.reader_account != command.account {return {}, {}, {}, false}
 attempt := input.attempt
 if attempt.family != .Instagram || attempt.operation != u16(spec.ID.Upload) ||
    attempt.ordinal != 1 || attempt.owner != input.access.owner ||
    attempt.generation != input.access.generation {return {}, {}, {}, false}
 a := soc.attempt_digest(attempt)
 if a == {} {return {}, {}, {}, false}
 _, _, selected, _ := spec.parts(command.operands)
 values := selected.values
 prior: soc.Intent_ID
 offset, decimal := spec.decimal(values[.Offset])
 if !writer.decode_hex(prior[:], values[.Predecessor]) || prior != attempt.intent ||
    !decimal || offset == 0 || offset >= input.file.length ||
    input.correlation != values[.Creation_Id] {return {}, {}, {}, false}
 uri := values[.Uri]
 if _, valid := spec.upload_path(uri); !valid {return {}, {}, {}, false}
 stored: [UPLOAD_METADATA_BYTES]u8
 leaf: [65]u8
 bytes, read := ig.read_private(ctx.dir, ig.record_leaf(leaf[:], "upload-v1-", prior[:]), stored[:], true)
 if !read {return {}, {}, {}, false}
 payload, authenticated := authenticated_tuple(ctx.key, bytes)
 if !authenticated {return {}, {}, {}, false}
 m, decoded := decode_metadata(payload)
 if !decoded || m.intent != prior || m.plan != attempt.plan || m.wire != attempt.wire ||
    m.owner != attempt.owner || m.primary_generation != input.primary_generation ||
    m.generation != attempt.generation || m.primary != input.primary || m.auxiliary != input.auxiliary ||
    m.writer_account != command.account || m.upload_account != values[.Upload_Account] ||
    m.login != ig.login_text(command.login) || m.target != values[.Target_Account] ||
    m.container != input.correlation || m.session != uri || m.file != input.file ||
    m.start >= offset {return {}, {}, {}, false}
 metadata := ig.sha256(payload)
 if (input.expected_metadata != {} && metadata != input.expected_metadata) ||
    !claim_current(ctx, metadata, attempt) {return {}, {}, {}, false}
 proof, ok := verified_prefix(ctx, input, user, verify, a, metadata, offset, now)
 if !ok {return {}, {}, {}, false}
 session, copied := strings.clone(uri, allocator)
 if copied != nil {return {}, {}, {}, false}
 file := input.file
 file.path, copied = strings.clone(file.path, allocator)
 if copied != nil {
  delete(session, allocator)
  return {}, {}, {}, false
 }
 return {
  intent = prior, owner = m.owner, generation = m.primary_generation, operation = .Upload,
  container = values[.Creation_Id], session = session, file = file,
  acknowledged = offset, resumable = true, complete = true,
 }, proof, metadata, true
}

@(private)
read_prefix :: proc(ctx: ^soc.Context, directory: cstring, claim: soc.Digest, out: []u8) -> ([]u8, bool) {
 claim := claim
 dir := ig.private_dir(ctx.dir, directory)
 if dir < 0 {return nil, false}
 leaf: [65]u8
 bytes, read := ig.read_private(dir, ig.record_leaf(leaf[:], "", claim[:]), out, directory == "settled")
 attached := ig.directory_current(ctx.dir, dir, directory)
 if posix.close(dir) != .OK || !attached || !read {return nil, false}
 return bytes, true
}

@(private)
verified_prefix :: proc(ctx: ^soc.Context, input: Progress_Input, user: rawptr,
                         verify: Progress_Signature, claim, metadata: soc.Digest,
                         offset: u64, now: i64) -> (soc.Digest, bool) {
 claim := claim
 record, retained: [1024]u8
 directory: cstring = "settled" if input.mode == .Recovery || input.mode == .Sealed else "progress"
 bytes, read := read_prefix(ctx, directory, claim, record[:])
 if !read {return {}, false}
 payload, signed := verify(user, bytes)
 if !signed {return {}, false}
 decoder := ig.Record_Decoder{remaining = payload}
 if string(ig.take_field(&decoder)) != "noko.instagram.progress.v1" ||
    ig.take_digest(&decoder) != claim || ig.take_digest(&decoder) != metadata ||
    ig.take_number(&decoder) != offset || string(ig.take_field(&decoder)) != "settledPrefix" ||
    ig.take_digest(&decoder) == {} {return {}, false}
 issued := ig.take_number(&decoder)
 expires := ig.take_number(&decoder)
 digest := ig.sha256(bytes)
 if !ig.record_done(decoder) || issued == 0 || issued > u64(now) || expires <= issued ||
    expires-issued > u64(soc.APPROVAL_SECONDS) || expires > u64(max(i64)) ||
    (input.mode != .Recovery && expires <= u64(now)) ||
    (input.expected_proof != {} && digest != input.expected_proof) {return {}, false}
 if input.mode == .Sealed {
  fresh, available := read_prefix(ctx, "progress", claim, retained[:])
  if !available || len(fresh) != len(bytes) || crypto.compare_constant_time(bytes, fresh) != 1 {return {}, false}
 }
 if input.mode == .Seal {
  dir := ig.private_dir(ctx.dir, "settled", true)
  if dir < 0 {return {}, false}
  leaf: [65]u8
  kept := ig.retain_private(dir, ig.record_leaf(leaf[:], "", claim[:]), bytes, retained[:]) &&
          ig.directory_current(ctx.dir, dir, "settled")
  if posix.close(dir) != .OK || !kept {return {}, false}
 }
 if input.mode == .Current {
  // A sealed proof wins forever. A different currently signed statement
  // cannot issue another usable approval for this predecessor.
  dir_info: posix.stat_t
  if posix.fstatat(ctx.dir, "settled", &dir_info, {.SYMLINK_NOFOLLOW}) == .OK {
   dir := ig.private_dir(ctx.dir, "settled")
   if dir < 0 {return {}, false}
   leaf: [65]u8
   name := ig.record_leaf(leaf[:], "", claim[:])
   absent := posix.fstatat(dir, name, &dir_info, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
   current := ig.directory_current(ctx.dir, dir, "settled")
   if posix.close(dir) != .OK || !current {return {}, false}
   if !absent {
    previously, found := read_prefix(ctx, "settled", claim, retained[:])
    if !found || len(previously) != len(bytes) || crypto.compare_constant_time(bytes, previously) != 1 {
     return {}, false
    }
   }
  } else if posix.errno() != .ENOENT {return {}, false}
 }
 return digest, true
}
