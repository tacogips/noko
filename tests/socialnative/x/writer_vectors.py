"""Wire and projection expectations from the frozen X writer and reviewed matrix."""
from dataclasses import dataclass, replace
from hashlib import sha256
import json


def compact(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def framed(*fields):
    digest = sha256()
    for item in fields:
        data = item.to_bytes(8, "little") if isinstance(item, int) else item.encode()
        digest.update(len(data).to_bytes(8, "little"))
        digest.update(data)
    return "sha256:" + digest.hexdigest()


@dataclass(frozen=True)
class Write:
    id: int
    name: str
    arguments: dict
    method: str
    path: str
    body: dict | None
    selected: dict
    provider: dict
    target: str = ""
    actor: bool = False
    optional: tuple = ()

    def argv(self, *, account="xw", grant=None, selection=None, arguments=None):
        result = [self.name, "--account", account, "--grant", grant or self.name,
                  "--arguments", compact(self.arguments if arguments is None else arguments),
                  "--select", selection or ",".join(self.selected)]
        if self.actor:
            result += ["--reader-account", "xr", "--reader-grant", "account_me"]
        return result


def old(id, name, arguments, method, path, body, selected, *, provider=None,
        target="", actor=False, optional=()):
    if provider is None:
        echo = {18: "text", 19: "text", 20: "text", 32: "name", 42: "title"}.get(id)
        data = dict(selected)
        if echo:
            data[echo] = arguments[echo]
        provider = {"data": data}
    return Write(id, name, arguments, method, "/2/" + path, body, selected,
                 provider, target, actor, optional)


def relationship(id, name, key, path, field, enabled, actor=True, list_member=False):
    args = {key: "42"}
    if list_member:
        args["listId"] = "a/b"
    body_key = {"postId": "tweet_id", "targetUserId": "target_user_id",
                "listId": "list_id", "userId": "user_id"}[key]
    replace = "a%2Fb" if key == "listId" else "42"
    target = "42"
    if list_member:
        target = framed("noko.x.policy-target.v1", id, "a/b", "42")
    elif key == "listId":
        args[key] = target = "a/b"
    return old(id, name, args, "POST" if enabled else "DELETE",
               path if enabled else f"{path}/{replace}",
               {body_key: args[key]} if enabled else None, {field: enabled},
               provider={"data": {{"isMember": "is_member", "reposted": "retweeted"}.get(field, field): enabled}},
               target=target, actor=actor)


def ext(id, name, args, method, path, body, coords=(), *, optional=(), response=None):
    # Stable target framing for fixture policies. The wire oracles below are
    # independent of the target digest and never produced by the connector.
    target = framed("noko.x.writer-target.v1", id, *coords) if coords else ""
    return old(id, name, args, method, path, body, {"ok": True},
               provider={} if response is None else response, target=target, optional=optional)


def dm(id, name, args, path, body, coordinates):
    return old(id, name, args, "POST", path, body, {"id": "81", "eventType": "MessageCreate"},
               provider={"data": {"dm_event_id": "81"}},
               target=framed("noko.x.writer-target.v1", id, *coordinates))


# The classic writer projects provider meta.sent only when it is a string.
# The preceding durable receipt establishes the confirmed mutation.
RULES_OMITTED = old(
    41, "update_stream_rules", {"addJSON": '[{"value":"synthetic"}]'}, "POST",
    "tweets/search/stream/rules", {"add": [{"value": "synthetic"}]}, {"sent": None},
    provider={"meta": {"summary": {"created": 1, "not_created": 0, "deleted": 0, "not_deleted": 0}}},
)

# These specialist fixtures do not add another operation to the inventory.
RULES_FALSE = old(
    41, "update_stream_rules", {"addJSON": '[{"value":"synthetic"}]', "dryRun": False}, "POST",
    "tweets/search/stream/rules?dry_run=false", {"add": [{"value": "synthetic"}]}, {"sent": None},
    provider=RULES_OMITTED.provider,
    optional=("dryRun",),
)
RULES_SENT = replace(
    RULES_OMITTED, selected={"sent": "now"},
    provider={"meta": RULES_OMITTED.provider["meta"] | {"sent": "now"}},
)
RULES_SENT_BOOLEAN_MUTATION = {"sent": True}

VECTORS = (
    old(18, "create_post", {"text": "Hi"}, "POST", "tweets", {"text": "Hi"}, {"id": "81"}),
    old(19, "reply_to_post", {"replyToPostId": "42", "text": "Hi"}, "POST", "tweets",
        {"text": "Hi", "reply": {"in_reply_to_tweet_id": "42"}}, {"id": "81"}, target="42"),
    old(20, "quote_post", {"quotedPostId": "42", "text": "Hi"}, "POST", "tweets",
        {"text": "Hi", "quote_tweet_id": "42"}, {"id": "81"}, target="42"),
    old(21, "delete_post", {"postId": "42"}, "DELETE", "tweets/42", None, {"deleted": True}, target="42"),
    relationship(22, "repost_post", "postId", "users/9/retweets", "reposted", True),
    relationship(23, "unrepost_post", "postId", "users/9/retweets", "reposted", False),
    relationship(24, "bookmark_post", "postId", "users/9/bookmarks", "bookmarked", True),
    relationship(25, "remove_bookmark", "postId", "users/9/bookmarks", "bookmarked", False),
    relationship(26, "like_post", "postId", "users/9/likes", "liked", True),
    relationship(27, "unlike_post", "postId", "users/9/likes", "liked", False),
    relationship(28, "follow_user", "targetUserId", "users/9/following", "following", True),
    relationship(29, "unfollow_user", "targetUserId", "users/9/following", "following", False),
    relationship(30, "mute_user", "targetUserId", "users/9/muting", "muting", True),
    relationship(31, "unmute_user", "targetUserId", "users/9/muting", "muting", False),
    old(32, "create_list", {"name": "A"}, "POST", "lists",
        {"name": "A", "private": False}, {"id": "81"}),
    old(33, "update_list", {"listId": "a/b", "private": False}, "PUT", "lists/a%2Fb",
        {"private": False}, {"updated": True}, target="a/b"),
    old(34, "delete_list", {"listId": "a/b"}, "DELETE", "lists/a%2Fb", None,
        {"deleted": True}, target="a/b"),
    relationship(35, "add_list_member", "userId", "lists/a%2Fb/members", "isMember", True, False, True),
    relationship(36, "remove_list_member", "userId", "lists/a%2Fb/members", "isMember", False, False, True),
    relationship(37, "follow_list", "listId", "users/9/followed_lists", "following", True),
    relationship(38, "unfollow_list", "listId", "users/9/followed_lists", "following", False),
    relationship(39, "pin_list", "listId", "users/9/pinned_lists", "pinned", True),
    relationship(40, "unpin_list", "listId", "users/9/pinned_lists", "pinned", False),
    RULES_OMITTED,
    old(42, "create_article_draft", {"title": "T", "text": "Body"}, "POST", "articles/draft",
        {"title": "T", "content_state": {"blocks": [{"key": "xgw0", "text": "Body", "type": "unstyled",
           "inline_style_ranges": [], "entity_ranges": [], "data": {}}], "entities": []}}, {"id": "81"}),
    old(43, "publish_article", {"articleId": "a/b"}, "POST", "articles/a%2Fb/publish",
        {}, {"postId": "81"}, provider={"data": {"post_id": "81"}}, target="a/b"),
    dm(44, "create_direct_message", {"participantId": "42", "text": "Hi"},
       "dm_conversations/with/42/messages", {"text": "Hi"}, (1, "42")),
    dm(45, "create_direct_message_in_conversation", {"conversationId": "9-42", "text": "Hi"},
       "dm_conversations/9-42/messages", {"text": "Hi"}, (1, "9-42")),
    dm(46, "create_direct_message_conversation", {"participantIds": ["42", "43"], "text": "Hi"},
       "dm_conversations", {"conversation_type": "Group", "participant_ids": ["42", "43"],
                            "message": {"text": "Hi"}}, (2, "42", "43")),
    old(47, "delete_direct_message", {"eventId": "81"}, "DELETE", "dm_events/81", None,
        {"id": "81", "deleted": True}, provider={"data": {}},
        target=framed("noko.x.writer-target.v1", 47, 1, "81")),
    ext(48, "hide_reply", {"postId": "42", "hidden": False}, "PUT", "tweets/42/hidden", {"hidden": False}, (1, "42")),
    ext(49, "block_direct_messages", {"userId": "42"}, "POST", "users/42/dm/block", None, (1, "42")),
    ext(50, "unblock_direct_messages", {"userId": "42"}, "POST", "users/42/dm/unblock", None, (1, "42")),
    ext(51, "delete_community_note", {"id": "n1"}, "DELETE", "notes/n1", None, (1, "n1")),
    ext(52, "delete_webhook", {"webhookId": "w1"}, "DELETE", "webhooks/w1", None, (1, "w1")),
    ext(53, "validate_webhook", {"webhookId": "w1"}, "PUT", "webhooks/w1", None, (1, "w1")),
    ext(54, "finalize_media_upload", {"mediaId": "71"}, "POST", "media/upload/71/finalize", None, (1, "71")),
    ext(55, "initialize_chat_conversation_keys", {"id": "c1"}, "POST", "chat/conversations/c1/keys", None, (1, "c1")),
    ext(56, "mark_chat_conversation_read", {"id": "c1"}, "POST", "chat/conversations/c1/read", None, (1, "c1")),
    ext(57, "send_chat_typing_indicator", {"id": "c1"}, "POST", "chat/conversations/c1/typing", None, (1, "c1")),
    ext(58, "create_compliance_job", {"type": "tweets", "name": "job", "resumable": False}, "POST",
        "compliance/jobs", {"type": "tweets", "name": "job", "resumable": False}, (1, "tweets", 1, "job"),
        optional=("resumable",)),
    ext(59, "create_community_note", {"postId": "42", "classification": "MISINFORMED_OR_POTENTIALLY_MISLEADING",
                                     "text": "Note"}, "POST", "notes",
        {"post_id": "42", "test_mode": True, "info": {
            "classification": "MISINFORMED_OR_POTENTIALLY_MISLEADING", "text": "Note"}}, (1, "42")),
    ext(60, "evaluate_community_note", {"postId": "42", "noteText": "Note"}, "POST",
        "evaluate_note", {"post_id": "42", "note_text": "Note"}, (1, "42")),
    ext(61, "create_media_metadata", {"mediaId": "71", "altText": "Blue"}, "POST",
        "media/metadata", {"id": "71", "metadata": {"alt_text": "Blue"}}, (1, "71")),
    ext(62, "delete_media_subtitles", {"mediaId": "71", "languageCode": "en"}, "DELETE",
        "media/subtitles", {"id": "71", "language_code": "en"}, (1, "71", 1, "en")),
    ext(63, "create_webhook", {"url": "https://fixture.invalid/events"}, "POST",
        "webhooks", {"url": "https://fixture.invalid/events"}, (1, "https://fixture.invalid/events")),
    ext(64, "replay_webhook", {"webhookId": "w1", "fromDate": "2026-01-01", "toDate": "2026-01-02"}, "POST",
        "webhooks/replay", {"webhook_id": "w1", "from_date": "2026-01-01", "to_date": "2026-01-02"},
        (1, "w1", 1, "2026-01-01", 1, "2026-01-02")),
    ext(65, "create_account_activity_subscription", {"webhookId": "w1"}, "POST",
        "account_activity/webhooks/w1/subscriptions/all", None, (1, "w1")),
    ext(66, "delete_account_activity_subscription", {"webhookId": "w1", "userId": "42"}, "DELETE",
        "account_activity/webhooks/w1/subscriptions/42/all", None, (1, "w1", 1, "42")),
    ext(67, "create_activity_subscription", {"eventType": "post", "filter": "sample", "tag": "t", "webhookId": "w1"},
        "POST", "activity/subscriptions", {"event_type": "post", "filter": "sample", "tag": "t", "webhook_id": "w1"},
        (1, "post", 1, "sample", 1, "w1"), optional=("tag", "webhookId")),
    ext(68, "update_activity_subscription", {"subscriptionId": "s1", "filter": "updated"},
        "PUT", "activity/subscriptions/s1", {"filter": "updated"}, (1, "s1"), optional=("filter",)),
    ext(69, "delete_activity_subscription", {"subscriptionId": "s1"}, "DELETE",
        "activity/subscriptions/s1", None, (1, "s1")),
    ext(70, "send_encrypted_chat_message", {"id": "c1", "messageId": "m1", "encodedMessageCreateEvent": "YQ=="},
        "POST", "chat/conversations/c1/messages", {"message_id": "m1", "encoded_message_create_event": "YQ=="},
        (1, "c1", 1, "m1"), response={"data": {"message_id": "m1", "conversation_id": "c1"}}),
    ext(71, "initialize_chat_group", {}, "POST", "chat/conversations/group/initialize", None),
)
