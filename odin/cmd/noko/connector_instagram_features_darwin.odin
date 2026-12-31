package main

import "core:sys/posix"
import ig "../../connectors/instagram"
import host "../../connectors/instagram/host"
import spec "../../connectors/instagram/spec"
import sa "../../connectors/socialauth"

@(private)
instagram_local_features :: proc(user: rawptr, binding: ^sa.Binding) -> host.Capabilities {
 h := (^Instagram_Local)(user)
 if !binding.valid {return {}}
 operation := spec.ID(binding.need.right.id)
 if operation != .OEmbed && operation != .Send {return {}}
 k := ig.binding_digest(sa.binding_snapshot(binding))
 if k == {} {return {}}
 dir := ig.private_dir(h.dir, "features")
 if dir < 0 {return {}}
 leaf: [65]u8
 buffer: [512]u8
 bytes, read := ig.read_private(dir, ig.record_leaf(leaf[:], "", k[:]), buffer[:])
 attached := ig.directory_current(h.dir, dir, "features")
 if posix.close(dir) != .OK || !attached || !read {return {}}
 payload, signed := instagram_signed(h, .Features, bytes)
 if !signed {return {}}
 decoder := ig.Record_Decoder{remaining = payload}
 if string(ig.take_field(&decoder)) != "noko.instagram.features.v1" ||
    ig.take_digest(&decoder) != k {return {}}
 oembed := ig.take_number(&decoder)
 human_agent := ig.take_number(&decoder)
 owned_media := ig.take_number(&decoder)
 issued := ig.take_number(&decoder)
 expires := ig.take_number(&decoder)
 now := h.auth_env.now(h.auth_env.clock_ctx)
 if !ig.record_done(decoder) || oembed > 1 || human_agent > 1 || owned_media > 1 ||
    now <= 0 || issued == 0 || issued > u64(now) || expires <= u64(now) ||
    expires > u64(max(i64)) {return {}}
 return {
  oembed = oembed == 1 && operation == .OEmbed,
  messaging = {human_agent == 1 && operation == .Send, owned_media == 1 && operation == .Send},
  digest = ig.sha256(bytes),
 }
}
