package x

import sa "../socialauth"
import "spec"

// The extension is for exact upload-phase rights on the dedicated audience.
// A legacy upload alias cannot authorize a general X API operation.
account_upload_catalog :: proc(p: sa.Profile, origin: sa.Origin, right: sa.Right) -> bool {
	if origin != .X_Legacy_Upload || !spec.right_valid({u16(right.id), right.name}) {return false}
	if p == .X_Reader {return right.id == sa.Operation(spec.Secondary_Right.Media_Status)}
	if p != .X_Writer {return false}
	#partial switch spec.ID(right.id) {
	case .upload_media, .append_media_upload, .finalize_media_upload, .create_media_metadata: return true
	}
	return right.id == sa.Operation(spec.Secondary_Right.Media_Initialize)
}

// Use these Env hooks for account management and upload aliases. The public
// command catalog still owns ordinary routing and remains unchanged here.
account_catalog :: proc(p: sa.Profile, origin: sa.Origin, right: sa.Right) -> bool {
	return account_upload_catalog(p, origin, right) if origin == .X_Legacy_Upload else catalog(p, origin, right)
}

account_scopes_allow :: proc(p: sa.Profile, origin: sa.Origin, credential: sa.Credential_Kind,
                             right: sa.Right, scopes: string) -> bool {
	return account_catalog(p, origin, right) && account_scope_requirements(p, origin, credential, right, scopes)
}

// Call after the family catalog checks exact role, audience and right.
// Product access is a separately verified right in the attested policy.
// These are the base OAuth scopes. Unknown operations are denied.
account_scope_requirements :: proc(p: sa.Profile, origin: sa.Origin, credential: sa.Credential_Kind,
                                   right: sa.Right, scopes: string) -> bool {
	if !spec.right_valid({u16(right.id), right.name}) {return false}
	if origin == .X_Legacy_Upload {
		if credential != .OAuth1 || !account_upload_catalog(p, origin, right) {return false}
	} else if origin != .X && origin != .Twitter {return false}
	id := spec.ID(right.id)
	rules := id == .update_stream_rules || right.id == sa.Operation(spec.Secondary_Right.Rules_Validate)
	if p == .X_App {return rules && credential == .Application && scope(scopes, "tweet.write")}
	if (p != .X_Reader && p != .X_Writer) || (credential != .Bearer && credential != .OAuth1) ||
	   !scope(scopes, "tweet.read") || !scope(scopes, "users.read") {return false}
	if right.id == sa.Operation(spec.Secondary_Right.Media_Status) {return p == .X_Reader}
	if right.id == sa.Operation(spec.Secondary_Right.Media_Initialize) || rules {
		return p == .X_Writer && scope(scopes, "tweet.write")
	}
	if p == .X_Reader {
		#partial switch id {
		case .account_me, .posts, .search_posts, .following_timeline, .stream_sample, .stream_filtered, .collect: return true
		}
		#partial switch spec.Secondary_Right(right.id) {
		case .Cache_Author_Read, .Cache_Author_Write, .Cache_Usage_Read, .Cache_Usage_Write, .Memory_Read: return true
		}
		return false
	}
	#partial switch id {
	case .bookmark_post, .remove_bookmark: return scope(scopes, "bookmark.write")
	case .like_post, .unlike_post: return scope(scopes, "like.write")
	case .follow_user, .unfollow_user: return scope(scopes, "follows.write")
	case .mute_user, .unmute_user: return scope(scopes, "mute.write")
	case .create_list, .update_list, .delete_list, .add_list_member, .remove_list_member,
	     .follow_list, .unfollow_list, .pin_list, .unpin_list: return scope(scopes, "list.write")
	case .create_direct_message, .create_direct_message_in_conversation, .create_direct_message_conversation,
	     .delete_direct_message, .block_direct_messages, .unblock_direct_messages,
	     .initialize_chat_conversation_keys, .mark_chat_conversation_read, .send_chat_typing_indicator,
	     .send_encrypted_chat_message, .initialize_chat_group, .append_chat_media_upload:
		return scope(scopes, "dm.write")
	case .create_post, .reply_to_post, .quote_post, .delete_post, .repost_post, .unrepost_post,
	     .create_article_draft, .publish_article, .hide_reply,
	     .delete_community_note, .create_community_note, .evaluate_community_note,
	     .delete_webhook, .validate_webhook, .create_webhook, .replay_webhook,
	     .create_account_activity_subscription, .delete_account_activity_subscription,
	     .create_activity_subscription, .update_activity_subscription, .delete_activity_subscription,
	     .create_compliance_job, .finalize_media_upload, .create_media_metadata, .delete_media_subtitles,
	     .upload_media, .append_media_upload:
		return scope(scopes, "tweet.write")
	}
	return false
}
