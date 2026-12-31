package instagram_host

import "core:crypto"
import "core:crypto/hmac"
import "core:mem"
import ig ".."
import spec "../spec"
import writer "../writer"
import sa "../../socialauth"
import soc "../../soceffects"

@(private)
UPLOAD_METADATA_BYTES :: 32 * 1024

@(private)
Upload_Metadata :: struct {
 intent: soc.Intent_ID,
 plan, wire, owner, primary_generation, generation, primary, auxiliary: soc.Digest,
 writer_account, upload_account, login, target, container, session: string,
 predecessor: soc.Intent_ID,
 start: u64,
 file: soc.File_Ref,
}

@(private)
metadata_for :: proc(request: ^Request, state: ^writer.Prepared, intent: soc.Intent_ID) -> (Upload_Metadata, bool) {
 if request.command.operation != .Upload || len(state.plan.files) != 1 || intent == {} {return {}, false}
 digest, valid := soc.plan_digest(&state.plan)
 if !valid {return {}, false}
 s := state.view.selection.values
 predecessor: soc.Intent_ID
 if !writer.decode_hex(predecessor[:], s[.Predecessor]) || predecessor == {} || predecessor == intent {
  return {}, false
 }
 return {
  intent = intent, plan = digest, wire = state.phases[0].wire, owner = request.access.owner,
  primary_generation = request.primary_generation, generation = request.access.generation,
  primary = ig.binding_digest(sa.binding_snapshot(&request.primary)),
  auxiliary = ig.binding_digest(sa.binding_snapshot(&request.auxiliary)),
  writer_account = request.command.account, upload_account = s[.Upload_Account],
  login = ig.login_text(request.command.login), target = s[.Target_Account],
  container = s[.Creation_Id], session = s[.Uri], predecessor = predecessor,
  start = state.wire.region.offset, file = state.plan.files[0],
 }, true
}

@(private)
encode_metadata :: proc(value: Upload_Metadata, out: []u8) -> (int, bool) {
 value := value
 record := ig.Record_Encoder{bytes = out}
 ig.record_text(&record, "noko.instagram.upload.v1")
 ig.record_field(&record, value.intent[:])
 digests := [7]soc.Digest{value.plan, value.wire, value.owner, value.primary_generation,
                         value.generation, value.primary, value.auxiliary}
 for &digest in digests {
  ig.record_field(&record, digest[:])
 }
 for text in ([6]string{value.writer_account, value.upload_account, value.login, value.target,
                        value.container, value.session}) {
  ig.record_text(&record, text)
 }
 ig.record_field(&record, value.predecessor[:])
 ig.record_number(&record, value.start)
 ig.record_text(&record, value.file.path)
 ig.record_number(&record, value.file.length)
 ig.record_field(&record, value.file.digest[:])
 ig.record_field(&record, value.file.identity[:])
 return record.used, !record.failed
}

@(private)
take_intent :: proc(record: ^ig.Record_Decoder) -> soc.Intent_ID {
 id: soc.Intent_ID
 bytes := ig.take_field(record)
 if len(bytes) != len(id) {
  record.failed = true
  return {}
 }
 copy(id[:], bytes)
 if id == {} {record.failed = true}
 return id
}

@(private)
decode_metadata :: proc(bytes: []u8) -> (Upload_Metadata, bool) {
 record := ig.Record_Decoder{remaining = bytes}
 if string(ig.take_field(&record)) != "noko.instagram.upload.v1" {return {}, false}
 value: Upload_Metadata
 value.intent = take_intent(&record)
 value.plan = ig.take_digest(&record)
 value.wire = ig.take_digest(&record)
 value.owner = ig.take_digest(&record)
 value.primary_generation = ig.take_digest(&record)
 value.generation = ig.take_digest(&record)
 value.primary = ig.take_digest(&record)
 value.auxiliary = ig.take_digest(&record)
 value.writer_account = string(ig.take_field(&record))
 value.upload_account = string(ig.take_field(&record))
 value.login = string(ig.take_field(&record))
 value.target = string(ig.take_field(&record))
 value.container = string(ig.take_field(&record))
 value.session = string(ig.take_field(&record))
 value.predecessor = take_intent(&record)
 value.start = ig.take_number(&record)
 value.file.path = string(ig.take_field(&record))
 value.file.length = ig.take_number(&record)
 value.file.digest = ig.take_digest(&record)
 value.file.identity = ig.take_digest(&record)
 return value, ig.record_done(record) && value.predecessor != value.intent
}

@(private)
metadata_mac :: proc(key: ^soc.Digest, bytes: []u8) -> soc.Digest {
 mac: hmac.Context
 defer mem.zero_explicit(&mac, size_of(mac))
 hmac.init(&mac, .SHA256, key[:])
 hmac.update(&mac, bytes)
 tag: soc.Digest
 hmac.final(&mac, tag[:])
 return tag
}

@(private)
authenticated_tuple :: proc(key: ^soc.Digest, bytes: []u8) -> ([]u8, bool) {
 if key == nil || key^ == {} || len(bytes) <= len(soc.Digest{}) {return nil, false}
 payload := bytes[:len(bytes)-len(soc.Digest{})]
 tag := metadata_mac(key, payload)
 return payload, crypto.compare_constant_time(tag[:], bytes[len(payload):]) == 1
}

@(private)
write_upload_metadata :: proc(request: ^Request, state: ^writer.Prepared, intent: soc.Intent_ID,
                              create: bool) -> (soc.Digest, bool) {
 intent := intent
 value, valid := metadata_for(request, state, intent)
 ctx := &request.effects
 if !valid || ctx.key == nil || ctx.key^ == {} {return {}, false}
 expected, actual: [UPLOAD_METADATA_BYTES]u8
 n, encoded := encode_metadata(value, expected[:len(expected)-len(soc.Digest{})])
 if !encoded {return {}, false}
 tag := metadata_mac(ctx.key, expected[:n])
 end := n + copy(expected[n:], tag[:])
 name: [64]u8
 leaf := ig.record_leaf(name[:], "upload-v1-", intent[:])
 if create {
  if !ig.retain_private(ctx.dir, leaf, expected[:end], actual[:]) {return {}, false}
 } else {
  bytes, read := ig.read_private(ctx.dir, leaf, actual[:], true)
  if !read || len(bytes) != end || crypto.compare_constant_time(bytes, expected[:end]) != 1 {
   return {}, false
  }
 }
 return ig.sha256(expected[:n]), true
}

@(private)
claim_tuple :: proc(key: ^soc.Digest, metadata: soc.Digest, attempt: soc.Attempt, out: []u8) -> ([]u8, bool) {
 if key == nil || key^ == {} || metadata == {} || len(out) <= len(soc.Digest{}) ||
    attempt.family != .Instagram || attempt.operation != u16(spec.ID.Upload) || attempt.ordinal != 1 {
  return nil, false
 }
 metadata := metadata
 claim: [soc.ATTEMPT_BYTES]u8
 n, valid := soc.attempt_encode(claim[:], attempt)
 if !valid {return nil, false}
 record := ig.Record_Encoder{bytes = out[:len(out)-len(soc.Digest{})]}
 ig.record_text(&record, "noko.instagram.upload-claim.v1")
 ig.record_field(&record, metadata[:])
 ig.record_field(&record, claim[:n])
 if record.failed {return nil, false}
 tag := metadata_mac(key, out[:record.used])
 end := record.used + copy(out[record.used:], tag[:])
 return out[:end], true
}

@(private)
post_claim :: proc(user: rawptr, attempt: soc.Attempt) -> bool {
 attempt := attempt
 request := (^Request)(user)
 if request.upload_state == nil || attempt.intent != request.upload_intent ||
    attempt.owner != request.access.owner || attempt.generation != request.access.generation ||
    attempt.wire != request.expected_wire || attempt.launch != request.launch {return false}
 metadata, valid := write_upload_metadata(request, request.upload_state, attempt.intent, false)
 digest, planned := soc.plan_digest(&request.upload_state.plan)
 if !valid || !planned || attempt.plan != digest {return false}
 expected, actual: [soc.ATTEMPT_BYTES+128]u8
 bytes, encoded := claim_tuple(request.effects.key, metadata, attempt, expected[:])
 if !encoded {return false}
 name: [64]u8
 leaf := ig.record_leaf(name[:], "upload-claim-v1-", attempt.intent[:])
 if !ig.retain_private(request.effects.dir, leaf, bytes, actual[:]) {return false}
 request.claim = attempt
 return true
}

@(private)
upload_claim_current :: proc(request: ^Request) -> bool {
 metadata, valid := write_upload_metadata(request, request.upload_state, request.claim.intent, false)
 return valid && claim_current(&request.effects, metadata, request.claim)
}

@(private)
claim_current :: proc(ctx: ^soc.Context, metadata: soc.Digest, attempt: soc.Attempt) -> bool {
 attempt := attempt
 expected, stored: [soc.ATTEMPT_BYTES+128]u8
 encoded, valid := claim_tuple(ctx.key, metadata, attempt, expected[:])
 if !valid {return false}
 name: [64]u8
 bytes, checked := ig.read_private(ctx.dir,
  ig.record_leaf(name[:], "upload-claim-v1-", attempt.intent[:]), stored[:], true)
 return checked && len(bytes) == len(encoded) && crypto.compare_constant_time(bytes, encoded) == 1
}
