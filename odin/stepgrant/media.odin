package stepgrant

import "core:crypto/sha2"

Media_Authority :: enum u8 {Video_Frames, Audio_Segments, Speech_To_Text, Text_To_Speech}
Media_Needs :: bit_set[Media_Authority; u8]
MEDIA_VERSION :: u8(1)
MEDIA_ALL :: Media_Needs{.Video_Frames, .Audio_Segments, .Speech_To_Text, .Text_To_Speech}

valid_media_needs :: proc "contextless" (needs: Media_Needs) -> bool {
	raw := transmute(u8)needs
	return raw != 0 && raw & ~transmute(u8)MEDIA_ALL == 0
}

media_bits :: proc "contextless" (needs: Media_Needs) -> ([2]u8, bool) {
	if !valid_media_needs(needs) {return {}, false}
	return {MEDIA_VERSION, transmute(u8)needs}, true
}

media_from_bits :: proc "contextless" (encoded: [2]u8) -> (Media_Needs, bool) {
	needs := transmute(Media_Needs)encoded[1]
	if encoded[0] != MEDIA_VERSION || !valid_media_needs(needs) {return {}, false}
	return needs, true
}

admit_media :: proc "contextless" (required, requested, resolved: Media_Needs) -> bool {
	return valid_media_needs(required) && required == requested && required == resolved
}

// identity is a bounded canonical serialization supplied by the media host.
media_seal :: proc(legacy, manifest: [32]u8, needs: Media_Needs, identity: string) -> (digest: [32]u8, ok: bool) {
	encoded, valid := media_bits(needs)
	if !valid || len(identity) == 0 || len(identity) > 65536 {return {}, false}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	put_field(&ctx, "noko-media-grant-1")
	sha2.update(&ctx, encoded[:])
	prior := legacy
	sha2.update(&ctx, prior[:])
	put_field(&ctx, identity)
	content := manifest
	sha2.update(&ctx, content[:])
	sha2.final(&ctx, digest[:])
	return digest, true
}
