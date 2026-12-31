#+build darwin
package main

import "core:crypto/sha2"
import gd "../../connectors/googledocs"
import transport "../../connectors/transport"

@(private)
drive_sink_live :: proc(ctx: rawptr, sink: gd.Sink) -> bool {
	work := (^Drive_Work)(ctx)
	return drive_work_live(ctx) && gd.saved_sink_live(&work.sink, sink, {ctx, drive_work_active})
}

@(private)
drive_sink_commit :: proc(ctx: rawptr, sink: gd.Sink, bytes: []u8) -> transport.Save_Result {
	work := (^Drive_Work)(ctx)
	physical := office_review_physical(work.dispatch.connector)
	result := gd.saved_sink_commit(&work.sink, sink, bytes, &work.reviews, work.subject,
	                                physical, {ctx, drive_work_live})
	work.published = result == .Ok || result == .Unsynced
	return result
}

@(private)
drive_hash :: proc(bytes: []u8) -> [32]u8 {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, bytes)
	digest: [32]u8
	sha2.final(&h, digest[:])
	return digest
}

@(private)
drive_hex :: proc(bytes, dest: []u8) -> []u8 {
	if len(bytes) > len(dest)/2 {return nil}
	alphabet := "0123456789abcdef"
	for b, i in bytes {
		dest[i*2] = alphabet[b >> 4]
		dest[i*2+1] = alphabet[b & 15]
	}
	return dest[:len(bytes)*2]
}
