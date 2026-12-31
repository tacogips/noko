package main

import "core:mem"
import host "../../connectors/instagram/host"
import writer "../../connectors/instagram/writer"
import soc "../../connectors/soceffects"

@(private)
instagram_progress_signature :: proc(user: rawptr, signed: []u8) -> ([]u8, bool) {
 return instagram_signed((^Instagram_Local)(user), .Progress, signed)
}

@(private)
instagram_local_progress :: proc(user: rawptr, input: host.Progress_Input, allocator: mem.Allocator) ->
                                 (writer.Predecessor, soc.Digest, soc.Digest, bool) {
 h := (^Instagram_Local)(user)
 return host.local_progress(&h.effects, input, h.auth_env.now(h.auth_env.clock_ctx), h, instagram_progress_signature, allocator)
}
