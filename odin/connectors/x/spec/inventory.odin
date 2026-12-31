// Frozen X operation identities. Existing numeric IDs are never reassigned.
package x_spec

VERSION :: 1
FAMILY :: "x"
ORIGIN :: "api.x.com"
LEGACY_ORIGIN :: "api.twitter.com"

ID :: enum u16 {
	Invalid = 0,
	account_me = 1,
	posts = 2,
	search_posts = 3,
	following_timeline = 4,
	lists_get = 5,
	lists_members = 6,
	lists_posts = 7,
	articles_get = 8,
	users_get = 9,
	collect = 10,
	digest_read_state = 11,
	digest_normalize_fetched_posts = 12,
	digest_validate_summary_output = 13,
	digest_persist_state = 14,
	digest_no_digest_output = 15,
	stream_sample = 16,
	stream_filtered = 17,
	create_post = 18,
	reply_to_post = 19,
	quote_post = 20,
	delete_post = 21,
	repost_post = 22,
	unrepost_post = 23,
	bookmark_post = 24,
	remove_bookmark = 25,
	like_post = 26,
	unlike_post = 27,
	follow_user = 28,
	unfollow_user = 29,
	mute_user = 30,
	unmute_user = 31,
	create_list = 32,
	update_list = 33,
	delete_list = 34,
	add_list_member = 35,
	remove_list_member = 36,
	follow_list = 37,
	unfollow_list = 38,
	pin_list = 39,
	unpin_list = 40,
	update_stream_rules = 41,
	create_article_draft = 42,
	publish_article = 43,
	create_direct_message = 44,
	create_direct_message_in_conversation = 45,
	create_direct_message_conversation = 46,
	delete_direct_message = 47,
	hide_reply = 48,
	block_direct_messages = 49,
	unblock_direct_messages = 50,
	delete_community_note = 51,
	delete_webhook = 52,
	validate_webhook = 53,
	finalize_media_upload = 54,
	initialize_chat_conversation_keys = 55,
	mark_chat_conversation_read = 56,
	send_chat_typing_indicator = 57,
	create_compliance_job = 58,
	create_community_note = 59,
	evaluate_community_note = 60,
	create_media_metadata = 61,
	delete_media_subtitles = 62,
	create_webhook = 63,
	replay_webhook = 64,
	create_account_activity_subscription = 65,
	delete_account_activity_subscription = 66,
	create_activity_subscription = 67,
	update_activity_subscription = 68,
	delete_activity_subscription = 69,
	send_encrypted_chat_message = 70,
	initialize_chat_group = 71,
	upload_media = 72,
	append_media_upload = 73,
	append_chat_media_upload = 74,
}

Role :: enum u8 {Invalid, Reader, Writer}
Effect :: enum u8 {Unavailable, Read, Write, Upload, Stream, Local_Read, Local_Write}
Phase :: enum u8 {Invalid, Identity, Request, Init, Append, Finalize, Poll, Metadata, Publish}
Method :: enum u8 {None, GET, POST, PUT, DELETE}
Kind :: enum u8 {Invalid, Text, ID, Path, Conversation, Cursor, Bool, Int, IDs, JSON, File}
Parameter :: struct {name: string, kind: Kind, required: bool}
File_Ref :: struct {path: string, length: u64, sha256: [32]u8}
Bounds :: struct {input, result: int, fields, depth: int}
Selection :: struct {
	fields: [256]string,
	count: u16,
}
Row :: struct {
	id: ID,
	name, root: string,
	role: Role,
	effect: Effect,
	method: Method,
	path: string,
	parameters: []Parameter,
	fields: []string,
}

@(private)
ROWS := [ID]Row{
	.Invalid = {},
	.account_me = {.account_me, "account_me", "accountMe", .Reader, .Read, .GET, "/2/users/me", []Parameter{}, []string{"id", "username", "name", "createdAt", "description", "location", "url", "verified", "profileImageUrl", "metrics"}},
	.posts = {.posts, "posts", "posts", .Reader, .Read, .GET, "/2/tweets", []Parameter{{"ids", .IDs, true}}, []string{"id", "text", "authorId", "createdAt", "lang", "metrics", "author", "urls", "media", "references", "availability", "promotionStatus"}},
	.search_posts = {.search_posts, "search_posts", "searchPosts", .Reader, .Read, .GET, "/2/tweets/search/recent", []Parameter{{"query", .Text, true}, {"maxResults", .Int, false}, {"sinceId", .ID, false}, {"nextToken", .Cursor, false}, {"startTime", .Text, false}, {"endTime", .Text, false}}, []string{"id", "text", "authorId", "createdAt", "lang", "metrics", "author", "urls", "media", "references", "availability", "promotionStatus"}},
	.following_timeline = {.following_timeline, "following_timeline", "followingTimeline", .Reader, .Read, .GET, "/2/users/me", []Parameter{{"maxResults", .Int, false}, {"maxUsers", .Int, false}, {"maxResultsPerUser", .Int, false}, {"includePromoted", .Bool, false}}, []string{"id", "text", "authorId", "createdAt", "lang", "metrics", "author", "urls", "media", "references", "availability", "promotionStatus"}},
	.lists_get = {.lists_get, "lists.get", "", .Reader, .Unavailable, .GET, "/2/lists/{listId}", []Parameter{{"listId", .Path, true}}, []string{"id", "name"}},
	.lists_members = {.lists_members, "lists.members", "", .Reader, .Unavailable, .GET, "/2/lists/{listId}/members", []Parameter{{"listId", .Path, true}}, []string{"id", "username"}},
	.lists_posts = {.lists_posts, "lists.posts", "", .Reader, .Unavailable, .GET, "/2/lists/{listId}/tweets", []Parameter{{"listId", .Path, true}}, []string{"id", "text"}},
	.articles_get = {.articles_get, "articles.get", "", .Reader, .Unavailable, .GET, "", []Parameter{{"articleId", .Path, true}}, []string{"id", "title"}},
	.users_get = {.users_get, "users.get", "", .Reader, .Unavailable, .GET, "/2/users/{userId}", []Parameter{{"userId", .ID, true}}, []string{"id", "username"}},
	.collect = {.collect, "collect", "", .Reader, .Local_Write, .None, "", []Parameter{{"input", .JSON, true}}, []string{"payload"}},
	.digest_read_state = {.digest_read_state, "digest.read-state", "", .Reader, .Local_Read, .None, "", []Parameter{{"input", .JSON, true}}, []string{"payload"}},
	.digest_normalize_fetched_posts = {.digest_normalize_fetched_posts, "digest.normalize-fetched-posts", "", .Reader, .Local_Read, .None, "", []Parameter{{"input", .JSON, true}}, []string{"payload"}},
	.digest_validate_summary_output = {.digest_validate_summary_output, "digest.validate-summary-output", "", .Reader, .Local_Read, .None, "", []Parameter{{"input", .JSON, true}}, []string{"payload"}},
	.digest_persist_state = {.digest_persist_state, "digest.persist-state", "", .Reader, .Local_Write, .None, "", []Parameter{{"input", .JSON, true}}, []string{"payload"}},
	.digest_no_digest_output = {.digest_no_digest_output, "digest.no-digest-output", "", .Reader, .Local_Read, .None, "", []Parameter{{"input", .JSON, true}}, []string{"payload"}},
	.stream_sample = {.stream_sample, "stream.sample", "", .Reader, .Stream, .GET, "/2/tweets/sample/stream", []Parameter{{"maxEvents", .Int, false}, {"durationSeconds", .Int, false}}, []string{"id", "text", "authorId", "createdAt", "lang", "metrics"}},
	.stream_filtered = {.stream_filtered, "stream.filtered", "", .Reader, .Stream, .GET, "/2/tweets/search/stream", []Parameter{{"maxEvents", .Int, false}, {"durationSeconds", .Int, false}}, []string{"id", "text", "authorId", "createdAt", "lang", "metrics"}},
	.create_post = {.create_post, "create_post", "createPost", .Writer, .Write, .POST, "/2/tweets", []Parameter{{"text", .Text, true}}, []string{"id", "text"}},
	.reply_to_post = {.reply_to_post, "reply_to_post", "replyToPost", .Writer, .Write, .POST, "/2/tweets", []Parameter{{"replyToPostId", .ID, true}, {"text", .Text, true}}, []string{"id", "text"}},
	.quote_post = {.quote_post, "quote_post", "quotePost", .Writer, .Write, .POST, "/2/tweets", []Parameter{{"quotedPostId", .ID, true}, {"text", .Text, true}}, []string{"id", "text"}},
	.delete_post = {.delete_post, "delete_post", "deletePost", .Writer, .Write, .DELETE, "/2/tweets/{postId}", []Parameter{{"postId", .ID, true}}, []string{"deleted"}},
	.repost_post = {.repost_post, "repost_post", "repostPost", .Writer, .Write, .POST, "/2/users/{actor}/retweets", []Parameter{{"postId", .ID, true}}, []string{"reposted"}},
	.unrepost_post = {.unrepost_post, "unrepost_post", "unrepostPost", .Writer, .Write, .DELETE, "/2/users/{actor}/retweets/{postId}", []Parameter{{"postId", .ID, true}}, []string{"reposted"}},
	.bookmark_post = {.bookmark_post, "bookmark_post", "bookmarkPost", .Writer, .Write, .POST, "/2/users/{actor}/bookmarks", []Parameter{{"postId", .ID, true}}, []string{"bookmarked"}},
	.remove_bookmark = {.remove_bookmark, "remove_bookmark", "removeBookmark", .Writer, .Write, .DELETE, "/2/users/{actor}/bookmarks/{postId}", []Parameter{{"postId", .ID, true}}, []string{"bookmarked"}},
	.like_post = {.like_post, "like_post", "likePost", .Writer, .Write, .POST, "/2/users/{actor}/likes", []Parameter{{"postId", .ID, true}}, []string{"liked"}},
	.unlike_post = {.unlike_post, "unlike_post", "unlikePost", .Writer, .Write, .DELETE, "/2/users/{actor}/likes/{postId}", []Parameter{{"postId", .ID, true}}, []string{"liked"}},
	.follow_user = {.follow_user, "follow_user", "followUser", .Writer, .Write, .POST, "/2/users/{actor}/following", []Parameter{{"targetUserId", .ID, true}}, []string{"following"}},
	.unfollow_user = {.unfollow_user, "unfollow_user", "unfollowUser", .Writer, .Write, .DELETE, "/2/users/{actor}/following/{targetUserId}", []Parameter{{"targetUserId", .ID, true}}, []string{"following"}},
	.mute_user = {.mute_user, "mute_user", "muteUser", .Writer, .Write, .POST, "/2/users/{actor}/muting", []Parameter{{"targetUserId", .ID, true}}, []string{"muting"}},
	.unmute_user = {.unmute_user, "unmute_user", "unmuteUser", .Writer, .Write, .DELETE, "/2/users/{actor}/muting/{targetUserId}", []Parameter{{"targetUserId", .ID, true}}, []string{"muting"}},
	.create_list = {.create_list, "create_list", "createList", .Writer, .Write, .POST, "/2/lists", []Parameter{{"name", .Text, true}, {"description", .Text, false}, {"private", .Bool, false}}, []string{"id", "name", "description", "private"}},
	.update_list = {.update_list, "update_list", "updateList", .Writer, .Write, .PUT, "/2/lists/{listId}", []Parameter{{"listId", .Path, true}, {"name", .Text, false}, {"description", .Text, false}, {"private", .Bool, false}}, []string{"id", "updated"}},
	.delete_list = {.delete_list, "delete_list", "deleteList", .Writer, .Write, .DELETE, "/2/lists/{listId}", []Parameter{{"listId", .Path, true}}, []string{"id", "deleted"}},
	.add_list_member = {.add_list_member, "add_list_member", "addListMember", .Writer, .Write, .POST, "/2/lists/{listId}/members", []Parameter{{"listId", .Path, true}, {"userId", .Path, true}}, []string{"id", "isMember"}},
	.remove_list_member = {.remove_list_member, "remove_list_member", "removeListMember", .Writer, .Write, .DELETE, "/2/lists/{listId}/members/{userId}", []Parameter{{"listId", .Path, true}, {"userId", .Path, true}}, []string{"id", "isMember"}},
	.follow_list = {.follow_list, "follow_list", "followList", .Writer, .Write, .POST, "/2/users/{actor}/followed_lists", []Parameter{{"listId", .Path, true}}, []string{"id", "following"}},
	.unfollow_list = {.unfollow_list, "unfollow_list", "unfollowList", .Writer, .Write, .DELETE, "/2/users/{actor}/followed_lists/{listId}", []Parameter{{"listId", .Path, true}}, []string{"id", "following"}},
	.pin_list = {.pin_list, "pin_list", "pinList", .Writer, .Write, .POST, "/2/users/{actor}/pinned_lists", []Parameter{{"listId", .Path, true}}, []string{"id", "pinned"}},
	.unpin_list = {.unpin_list, "unpin_list", "unpinList", .Writer, .Write, .DELETE, "/2/users/{actor}/pinned_lists/{listId}", []Parameter{{"listId", .Path, true}}, []string{"id", "pinned"}},
	.update_stream_rules = {.update_stream_rules, "update_stream_rules", "updateStreamRules", .Writer, .Write, .POST, "/2/tweets/search/stream/rules", []Parameter{{"addJSON", .JSON, false}, {"deleteJSON", .JSON, false}, {"dryRun", .Bool, false}, {"deleteAll", .Bool, false}}, []string{"rules", "pageInfo", "sent", "summary", "errors"}},
	.create_article_draft = {.create_article_draft, "create_article_draft", "createArticleDraft", .Writer, .Write, .POST, "/2/articles/draft", []Parameter{{"title", .Text, true}, {"text", .Text, false}, {"contentStateJSON", .JSON, false}}, []string{"id", "title"}},
	.publish_article = {.publish_article, "publish_article", "publishArticle", .Writer, .Write, .POST, "/2/articles/{articleId}/publish", []Parameter{{"articleId", .Path, true}}, []string{"postId"}},
	.create_direct_message = {.create_direct_message, "create_direct_message", "createDirectMessage", .Writer, .Write, .POST, "/2/dm_conversations/with/{participantId}/messages", []Parameter{{"participantId", .ID, true}, {"text", .Text, true}}, []string{"id", "eventType", "text", "createdAt", "conversationId", "senderId", "participantIds", "referencedPostIds", "attachmentMediaKeys", "attachmentCardIds"}},
	.create_direct_message_in_conversation = {.create_direct_message_in_conversation, "create_direct_message_in_conversation", "createDirectMessageInConversation", .Writer, .Write, .POST, "/2/dm_conversations/{conversationId}/messages", []Parameter{{"conversationId", .Conversation, true}, {"text", .Text, true}}, []string{"id", "eventType", "text", "createdAt", "conversationId", "senderId", "participantIds", "referencedPostIds", "attachmentMediaKeys", "attachmentCardIds"}},
	.create_direct_message_conversation = {.create_direct_message_conversation, "create_direct_message_conversation", "createDirectMessageConversation", .Writer, .Write, .POST, "/2/dm_conversations", []Parameter{{"participantIds", .IDs, true}, {"text", .Text, true}}, []string{"id", "eventType", "text", "createdAt", "conversationId", "senderId", "participantIds", "referencedPostIds", "attachmentMediaKeys", "attachmentCardIds"}},
	.delete_direct_message = {.delete_direct_message, "delete_direct_message", "deleteDirectMessage", .Writer, .Write, .DELETE, "/2/dm_events/{eventId}", []Parameter{{"eventId", .ID, true}}, []string{"id", "deleted"}},
	.hide_reply = {.hide_reply, "hide_reply", "hideReply", .Writer, .Write, .PUT, "/2/tweets/{postId}/hidden", []Parameter{{"postId", .Path, true}, {"hidden", .Bool, true}}, []string{"ok", "payload"}},
	.block_direct_messages = {.block_direct_messages, "block_direct_messages", "blockDirectMessages", .Writer, .Write, .POST, "/2/users/{userId}/dm/block", []Parameter{{"userId", .Path, true}}, []string{"ok", "payload"}},
	.unblock_direct_messages = {.unblock_direct_messages, "unblock_direct_messages", "unblockDirectMessages", .Writer, .Write, .POST, "/2/users/{userId}/dm/unblock", []Parameter{{"userId", .Path, true}}, []string{"ok", "payload"}},
	.delete_community_note = {.delete_community_note, "delete_community_note", "deleteCommunityNote", .Writer, .Write, .DELETE, "/2/notes/{id}", []Parameter{{"id", .Path, true}}, []string{"ok", "payload"}},
	.delete_webhook = {.delete_webhook, "delete_webhook", "deleteWebhook", .Writer, .Write, .DELETE, "/2/webhooks/{webhookId}", []Parameter{{"webhookId", .Path, true}}, []string{"ok", "payload"}},
	.validate_webhook = {.validate_webhook, "validate_webhook", "validateWebhook", .Writer, .Write, .PUT, "/2/webhooks/{webhookId}", []Parameter{{"webhookId", .Path, true}}, []string{"ok", "payload"}},
	.finalize_media_upload = {.finalize_media_upload, "finalize_media_upload", "finalizeMediaUpload", .Writer, .Write, .POST, "/2/media/upload/{mediaId}/finalize", []Parameter{{"mediaId", .Path, true}}, []string{"ok", "payload"}},
	.initialize_chat_conversation_keys = {.initialize_chat_conversation_keys, "initialize_chat_conversation_keys", "initializeChatConversationKeys", .Writer, .Write, .POST, "/2/chat/conversations/{id}/keys", []Parameter{{"id", .Path, true}}, []string{"ok", "payload"}},
	.mark_chat_conversation_read = {.mark_chat_conversation_read, "mark_chat_conversation_read", "markChatConversationRead", .Writer, .Write, .POST, "/2/chat/conversations/{id}/read", []Parameter{{"id", .Path, true}}, []string{"ok", "payload"}},
	.send_chat_typing_indicator = {.send_chat_typing_indicator, "send_chat_typing_indicator", "sendChatTypingIndicator", .Writer, .Write, .POST, "/2/chat/conversations/{id}/typing", []Parameter{{"id", .Path, true}}, []string{"ok", "payload"}},
	.create_compliance_job = {.create_compliance_job, "create_compliance_job", "createComplianceJob", .Writer, .Write, .POST, "/2/compliance/jobs", []Parameter{{"type", .Text, true}, {"name", .Text, true}, {"resumable", .Bool, false}}, []string{"ok", "payload"}},
	.create_community_note = {.create_community_note, "create_community_note", "createCommunityNote", .Writer, .Write, .POST, "/2/notes", []Parameter{{"postId", .Text, true}, {"classification", .Text, true}, {"text", .Text, true}, {"testMode", .Bool, false}}, []string{"ok", "payload"}},
	.evaluate_community_note = {.evaluate_community_note, "evaluate_community_note", "evaluateCommunityNote", .Writer, .Write, .POST, "/2/evaluate_note", []Parameter{{"postId", .Text, true}, {"noteText", .Text, true}}, []string{"ok", "payload"}},
	.create_media_metadata = {.create_media_metadata, "create_media_metadata", "createMediaMetadata", .Writer, .Write, .POST, "/2/media/metadata", []Parameter{{"mediaId", .Text, true}, {"altText", .Text, true}}, []string{"ok", "payload"}},
	.delete_media_subtitles = {.delete_media_subtitles, "delete_media_subtitles", "deleteMediaSubtitles", .Writer, .Write, .DELETE, "/2/media/subtitles", []Parameter{{"mediaId", .Text, true}, {"languageCode", .Text, true}}, []string{"ok", "payload"}},
	.create_webhook = {.create_webhook, "create_webhook", "createWebhook", .Writer, .Write, .POST, "/2/webhooks", []Parameter{{"url", .Text, true}}, []string{"ok", "payload"}},
	.replay_webhook = {.replay_webhook, "replay_webhook", "replayWebhook", .Writer, .Write, .POST, "/2/webhooks/replay", []Parameter{{"webhookId", .Text, true}, {"fromDate", .Text, true}, {"toDate", .Text, true}}, []string{"ok", "payload"}},
	.create_account_activity_subscription = {.create_account_activity_subscription, "create_account_activity_subscription", "createAccountActivitySubscription", .Writer, .Write, .POST, "/2/account_activity/webhooks/{webhookId}/subscriptions/all", []Parameter{{"webhookId", .Path, true}}, []string{"ok", "payload"}},
	.delete_account_activity_subscription = {.delete_account_activity_subscription, "delete_account_activity_subscription", "deleteAccountActivitySubscription", .Writer, .Write, .DELETE, "/2/account_activity/webhooks/{webhookId}/subscriptions/{userId}/all", []Parameter{{"webhookId", .Path, true}, {"userId", .Path, true}}, []string{"ok", "payload"}},
	.create_activity_subscription = {.create_activity_subscription, "create_activity_subscription", "createActivitySubscription", .Writer, .Write, .POST, "/2/activity/subscriptions", []Parameter{{"eventType", .Text, true}, {"filter", .Text, true}, {"tag", .Text, false}, {"webhookId", .Text, false}}, []string{"ok", "payload"}},
	.update_activity_subscription = {.update_activity_subscription, "update_activity_subscription", "updateActivitySubscription", .Writer, .Write, .PUT, "/2/activity/subscriptions/{subscriptionId}", []Parameter{{"subscriptionId", .Path, true}, {"eventType", .Text, false}, {"filter", .Text, false}, {"tag", .Text, false}, {"webhookId", .Text, false}}, []string{"ok", "payload"}},
	.delete_activity_subscription = {.delete_activity_subscription, "delete_activity_subscription", "deleteActivitySubscription", .Writer, .Write, .DELETE, "/2/activity/subscriptions/{subscriptionId}", []Parameter{{"subscriptionId", .Path, true}}, []string{"ok", "payload"}},
	.send_encrypted_chat_message = {.send_encrypted_chat_message, "send_encrypted_chat_message", "sendEncryptedChatMessage", .Writer, .Write, .POST, "/2/chat/conversations/{id}/messages", []Parameter{{"id", .Path, true}, {"messageId", .Text, true}, {"encodedMessageCreateEvent", .Text, true}, {"encodedMessageEventSignature", .Text, false}, {"conversationToken", .Text, false}}, []string{"ok", "payload"}},
	.initialize_chat_group = {.initialize_chat_group, "initialize_chat_group", "initializeChatGroup", .Writer, .Write, .POST, "/2/chat/conversations/group/initialize", []Parameter{}, []string{"ok", "payload"}},
	.upload_media = {.upload_media, "upload_media", "uploadMedia", .Writer, .Upload, .POST, "/2/media/upload", []Parameter{{"filePath", .File, true}, {"mediaCategory", .Text, true}, {"mediaType", .Text, false}, {"shared", .Bool, false}, {"additionalOwners", .IDs, false}}, []string{"id", "mediaKey"}},
	.append_media_upload = {.append_media_upload, "append_media_upload", "appendMediaUpload", .Writer, .Upload, .POST, "/2/media/upload/{mediaId}/append", []Parameter{{"filePath", .File, true}, {"mediaId", .Path, true}, {"segmentIndex", .Int, true}}, []string{"id"}},
	.append_chat_media_upload = {.append_chat_media_upload, "append_chat_media_upload", "appendChatMediaUpload", .Writer, .Upload, .POST, "/2/chat/media/upload/{id}/append", []Parameter{{"filePath", .File, true}, {"id", .Path, true}, {"conversationId", .Text, true}, {"mediaHashKey", .Text, true}, {"segmentIndex", .Int, true}}, []string{"id"}},
}

get :: proc "contextless" (id: ID) -> Row {
	if u16(id) >= len(ROWS) {return {}}
	return ROWS[id]
}

resolve :: proc "contextless" (name: string) -> ID {
	if name == "" {return .Invalid}
	for row in ROWS {
		if row.name == name {return row.id}
	}
	return .Invalid
}

resolve_root :: proc "contextless" (name: string) -> ID {
	if name == "" {return .Invalid}
	for row in ROWS {
		if row.root == name {return row.id}
	}
	return .Invalid
}

table_valid :: proc "contextless" () -> bool {
	for row, index in ROWS {
		if index == .Invalid {continue}
		if row.id != index || row.name == "" || row.role == .Invalid {return false}
		for j in 0..<int(index) {
			prior := ROWS[ID(j)]
			if prior.name == row.name || (row.root != "" && prior.root == row.root) {return false}
		}
		for parameter, number in row.parameters {
			if parameter.name == "" || parameter.kind == .Invalid {return false}
			for prior in row.parameters[:number] {
				if parameter.name == prior.name {return false}
			}
		}
	}
	return true
}
