package x_spec

// Base writer scope for a routed API operation. Product entitlement still
// comes from the exact attested right and cannot be inferred from a scope.
writer_scope :: proc "contextless" (id: ID) -> string {
	#partial switch id {
	case .bookmark_post, .remove_bookmark: return "bookmark.write"
	case .like_post, .unlike_post: return "like.write"
	case .follow_user, .unfollow_user: return "follows.write"
	case .mute_user, .unmute_user: return "mute.write"
	case .create_list, .update_list, .delete_list, .add_list_member, .remove_list_member,
	     .follow_list, .unfollow_list, .pin_list, .unpin_list: return "list.write"
	case .create_direct_message, .create_direct_message_in_conversation, .create_direct_message_conversation,
	     .delete_direct_message, .block_direct_messages, .unblock_direct_messages,
	     .initialize_chat_conversation_keys, .mark_chat_conversation_read, .send_chat_typing_indicator,
	     .send_encrypted_chat_message, .initialize_chat_group, .append_chat_media_upload:
		return "dm.write"
	case .create_post, .reply_to_post, .quote_post, .delete_post, .repost_post, .unrepost_post,
	     .create_article_draft, .publish_article, .hide_reply,
	     .delete_community_note, .create_community_note, .evaluate_community_note,
	     .delete_webhook, .validate_webhook, .create_webhook, .replay_webhook,
	     .create_account_activity_subscription, .delete_account_activity_subscription,
	     .create_activity_subscription, .update_activity_subscription, .delete_activity_subscription,
	     .create_compliance_job, .finalize_media_upload, .create_media_metadata, .delete_media_subtitles,
	     .upload_media, .append_media_upload:
		return "tweet.write"
	}
	return ""
}
