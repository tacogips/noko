package x

import "core:crypto/hash"
import "core:strings"
import sa "../socialauth"
import soc "../soceffects"
import "spec"

profile :: proc(id: spec.ID, credential: sa.Credential_Kind) -> sa.Profile {
	if id == .update_stream_rules && credential == .Application {return .X_App}
	#partial switch spec.get(id).role {
	case .Reader: return .X_Reader
	case .Writer: return .X_Writer
	}
	return .Invalid
}

catalog :: proc(approval_profile: sa.Profile, origin: sa.Origin, right: sa.Right) -> bool {
	row := spec.get(spec.ID(right.id))
	if !spec.routable(row.id) || row.name != right.name || (origin != .X && origin != .Twitter) {return false}
	if approval_profile == .X_App {return row.id == .update_stream_rules}
	return approval_profile == profile(row.id, .Bearer)
}

@(private)
scope :: proc(scopes, want: string) -> bool {
	for rest := scopes; rest != ""; {
		this, _, next := strings.partition(rest, " ")
		if this == want {return true}
		rest = next
	}
	return false
}

scopes_allow :: proc(p: sa.Profile, origin: sa.Origin, credential: sa.Credential_Kind, right: sa.Right, scopes: string) -> bool {
	if !catalog(p, origin, right) {return false}
	if p == .X_App {return credential == .Application && scope(scopes, "tweet.write")}
	if (credential != .Bearer && credential != .OAuth1) || !scope(scopes, "tweet.read") || !scope(scopes, "users.read") {return false}
	id := spec.ID(right.id)
	#partial switch id {
	case .account_me, .posts, .search_posts, .following_timeline, .stream_sample, .stream_filtered: return true
	case .bookmark_post, .remove_bookmark: return scope(scopes, "bookmark.write")
	case .like_post, .unlike_post: return scope(scopes, "like.write")
	case .follow_user, .unfollow_user: return scope(scopes, "follows.write")
	case .mute_user, .unmute_user: return scope(scopes, "mute.write")
	case .create_list, .update_list, .delete_list, .add_list_member, .remove_list_member,
	     .follow_list, .unfollow_list, .pin_list, .unpin_list: return scope(scopes, "list.write")
	case .create_direct_message, .create_direct_message_in_conversation, .create_direct_message_conversation, .delete_direct_message:
		return scope(scopes, "dm.write")
	}
	return scope(scopes, "tweet.write")
}

@(private)
digest_init :: proc(h: ^hash.Context, domain: string) {
	hash.init(h, .SHA256)
	frame(h, domain)
}

@(private)
frame_bytes :: proc(h: ^hash.Context, bytes: []u8) {
	size := u64le(len(bytes))
	hash.update(h, (cast(^[8]u8)&size)[:])
	hash.update(h, bytes)
}

@(private)
frame :: proc(h: ^hash.Context, text: string) {
	frame_bytes(h, transmute([]u8)text)
}

@(private)
frame_number :: proc(h: ^hash.Context, number: u64) {
	n := u64le(number)
	frame_bytes(h, (cast(^[8]u8)&n)[:])
}

@(private)
finish :: proc(h: ^hash.Context) -> soc.Digest {
	out: soc.Digest
	hash.final(h, out[:])
	return out
}

@(private)
owner_digest :: proc(binding: ^sa.Binding) -> soc.Digest {
	h: hash.Context
	digest_init(&h, "noko.x.owner.v1")
	identity := sa.binding_identity(binding)
	frame(&h, identity.issuer)
	frame(&h, identity.subject)
	frame(&h, identity.client)
	frame(&h, binding.need.account)
	frame_number(&h, u64(binding.need.profile))
	return finish(&h)
}

@(private)
generation_digest :: proc(binding, secondary: ^sa.Binding) -> soc.Digest {
	h: hash.Context
	digest_init(&h, "noko.x.policy.v1")
	for entry in ([?]^sa.Binding{binding, secondary}) {
		frame_number(&h, u64(entry != nil && entry.valid))
		if entry == nil || !entry.valid {continue}
		snapshot := sa.binding_snapshot(entry)
		frame(&h, snapshot.subject)
		frame(&h, snapshot.policy)
		login := ([16]u8)(snapshot.login)
		frame_bytes(&h, login[:])
		frame_number(&h, snapshot.generation)
	}
	return finish(&h)
}

@(private)
digest_hex :: proc(digest: soc.Digest, target: ^[64]u8) {
	encoded := "0123456789abcdef"
	for value, i in digest {
		target[2*i] = encoded[value >> 4]
		target[2*i+1] = encoded[value & 15]
	}
}
