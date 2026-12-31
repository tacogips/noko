package connector_registry

import "core:fmt"
import "base:runtime"
import spec "../x/spec"

@(private = "file")
X_Hosts := [?]string{spec.ORIGIN, spec.LEGACY_ORIGIN}

@(private = "file")
x_operations: [int(max(spec.ID)) + 1]Operation
@(private = "file")
x_social_operations: [int(max(spec.ID)) + 1]Social_Operation

@(private = "file")
X_Help_Storage :: struct {
	id: [128]u8,
	syntax: [516]u8,
	example, second: [516]u8,
	rights, limits: [2048]u8,
}
@(private = "file")
x_help: [int(max(spec.ID)) + 1]X_Help_Storage

@(private = "file")
X_Commands := [?]Social_Command{
	{words = {"auth"}},
	{words = {"capabilities", "list"}},
	{words = {"health"}},
	{words = {"version"}},
	{words = {"graphql"}},
	{words = {"sdk-query"}},
	{words = {"stream"}},
}

@(private = "file")
x_metadata := Social_Metadata{
	commands = X_Commands[:],
	guide = "X native connector\n" +
		"Use an owner-approved account policy for the exact role, origin, credential, operation, and target.\n" +
		"Use --arguments with the operation-specific JSON object and --select with exact comma-separated fields.\n" +
		"Effects use --plan, then repeat the operands with --apply ID --confirm DIGEST.\n" +
		"Use --status ID with the account and exact operation grant to reopen private receipt evidence.\n" +
		"The health command validates the local operation table. account_me is an authorized provider read.\n" +
		"Use graphql query DOCUMENT for checked reads or mutations, sdk-query for reader JSON on stdin, and stream sample or stream filtered for live events.\n" +
		"Rule validation uses rules.validate with dryRun:true and no approval.\n" +
		"Digest runs locally with an exact action grant. Collection takes a bounded JSON configuration.\n",
}

@(private = "file")
x_family := Family{id = "x", title = "X", hosts = X_Hosts[:], credential_hosts = X_Hosts[:],
	credential_header = "Authorization", credential_prefix = "Bearer ", social = &x_metadata}

@(init, private = "file")
register_x :: proc "contextless" () {
	context = runtime.default_context()
	_ = register_x_family()
}

// The compiled registry and the standalone fixture share this registration.
register_x_family :: proc() -> bool {
	if !spec.table_valid() || len(x_family.operations) != 0 {return false}
	count := 0
	for id in spec.ID {
		if !spec.routable(id) {continue}
		row := spec.get(id)
		help := &x_help[count]
		effect: Effect = .Read
		effects := bit_set[Social_Effect; u8]{.Network, .Reads_Profile}
		result := Social_Result.Json
		account, description, rights, mode := "xr", "Read selected X data.", "Exact X reader alias and operation grant.", ""
		if row.effect == .Stream {
			effects += {.Listens}
			result = .Stream
			description = "Read a foreground X stream and project complete events."
		}
		if row.effect == .Write || row.effect == .Upload {
			effect = .Write
			effects += {.Writes_Store}
			account, description, rights, mode = "xw", "One approved X mutation with a private durable receipt.", "Exact X writer alias and operation grant.", " --plan"
		}
		reader := ""
		if spec.actor_required(id) {
			rights = "Exact X writer operation grant and an independent account_me grant for the same provider subject."
			reader = " --reader-account xr --reader-grant account_me"
		}
		arg_options := " [--arguments JSON]"
		if len(row.parameters) == 0 {arg_options = ""}
		extras, extra_syntax := "", ""
		if row.effect == .Upload {
			extras, extra_syntax = " --read-grant /private/x/photo.png", " --read-grant PATH"
			rights = "Exact writer grant, bearer api.x.com and a policy root for the ordered private media file grant."
		}
		if id == .send_encrypted_chat_message {
			extras, extra_syntax = " --input /private/x/message.json --read-grant /private/x/message.json", " --input PATH --read-grant PATH"
			rights = "Exact writer grant and a private input document read grant for protected message fields."
		}
		if id == .collect {
			effects += {.Reads_Store, .Writes_Store}
			description = "Read one X collection. A cache write requires a private approval."
			rights = "Exact collect grant. Nonempty lookup also needs account_me and posts. Author scans need account_me and search_posts. Cache writes need each exact cache right pair."
			extra_syntax = " [--related-grant RIGHT@ALIAS] [--plan | --apply ID --confirm DIGEST]"
		}
		if id == .digest {
			effects = {.Reads_Local, .Reads_Store, .Writes_Store}
			description = "Run a local digest action. Persistence requires a private approval."
			rights = "Exact local digest grant and one digest action right for the same alias. State takes exact read and persistence also takes exact create grants."
			extras, extra_syntax = " --related-grant digest.no-digest-output@xr", " --related-grant RIGHT@ALIAS [--plan | --apply ID --confirm DIGEST]"
		}
		if id == .finalize_media_upload {
			extra_syntax = " [--reader-account ALIAS --reader-grant media.status]"
			rights = "Exact finalize grant. Add the same-subject media.status reader at preview to authorize read-only reconciliation."
		}
		if id == .update_stream_rules {
			rights = "Exact writer or application rule authority. Dry-run requires rules.validate instead of update_stream_rules and forbids approval."
		}
		arg_storage: [240]u8
		argument := x_help_arguments(id)
		args := fmt.bprintf(arg_storage[:], " --arguments '%s'", argument) if argument != "" else ""
		example_text := fmt.bprintf(help.example[:], "noko connector x %s --account %s --grant %s --select %s%s%s%s%s",
			row.name, account, row.name, x_help_field(id), args, reader, extras, mode)
		syntax := fmt.bprintf(help.syntax[:], "noko connector x %s --account ALIAS --grant %s --select FIELDS%s%s%s%s",
			row.name, row.name, arg_options,
			" --reader-account ALIAS --reader-grant account_me" if reader != "" else "", extra_syntax,
			" --plan | --apply ID --confirm DIGEST" if mode != "" else "")
		if len(args) == len(arg_storage) || len(syntax) == len(help.syntax) || len(example_text) == len(help.example) {return false}
		x_operations[count] = {id = row.name, effect = effect, scope = row.name}
		limits := "Typed arguments at most 262144 bytes. Responses at most 16 MiB."
		if id >= .create_direct_message && id <= .append_chat_media_upload {
			limits = "Typed arguments at most 262144 bytes and a response up to 1 MiB. Payload selection on OpenAPI and multipart routes requires private output."
		}
		if row.effect == .Upload {limits = "One nonempty file up to 512 MiB plus multipart framing under the policy byte limit."}
		if id == .collect || id == .digest {limits = "One JSON configuration at most 8,000,000 bytes. Exact file limits apply to private state."}
		if id == .search_posts {limits = "Search maxResults 10 to 100 with a 10 result default. Response at most 8 MiB."}
		if id == .following_timeline {limits = "At most 100 followed users, 100 posts per user and 16 MiB across requests."}
		if row.effect == .Stream {limits = "At most 1000 events, 86400 seconds and 1 MiB per complete frame."}
		example2 := ""
		if id == .update_stream_rules {
			example2 = `noko connector x update_stream_rules --account xw --grant rules.validate --arguments '{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true}' --select summary`
		}
		if id == .digest {
			example2 = `noko connector x digest --account xr --grant digest --related-grant digest.read-state@xr --read-grant /private/x/state.json --select payload --arguments '{"input":{"operation":"read-state"}}'`
		}
		if row.effect != .Local_Read {
			base := spec.writer_scope(id)
			scope_text := "User scopes tweet.read and users.read."
			if base != "" {
				scope_text = fmt.bprintf(help.second[:], "User scopes tweet.read, users.read and %s.", base)
			}
			rights = fmt.bprintf(help.rights[:], "%s %s", rights, scope_text)
			if len(rights) == len(help.rights) {return false}
		}
		details, help_ok := x_help_details(help.limits[:], row, limits)
		if !help_ok {return false}
		x_social_operations[count] = {
			id = fmt.bprintf(help.id[:], "noko.connector.x.%s", row.name),
			name = row.name, syntax = syntax, example = example_text, example2 = example2,
			effects = effects, effect = description, rights = rights,
			limits = details, result = result,
		}
		count += 1
	}
	if count != 65 {return false}
	x_family.operations = x_operations[:count]
	x_metadata.operations = x_social_operations[:count]
	add(&x_family)
	return true
}

@(private = "file")
x_help_arguments :: proc(id: spec.ID) -> string {
	#partial switch id {
	case .posts: return `{"ids":["42"]}`
	case .search_posts: return `{"query":"synthetic"}`
	case .create_post: return `{"text":"Synthetic"}`
	case .reply_to_post: return `{"replyToPostId":"42","text":"Synthetic"}`
	case .quote_post: return `{"quotedPostId":"42","text":"Synthetic"}`
	case .delete_post, .repost_post, .unrepost_post, .bookmark_post, .remove_bookmark, .like_post, .unlike_post:
		return `{"postId":"42"}`
	case .follow_user, .unfollow_user, .mute_user, .unmute_user: return `{"targetUserId":"42"}`
	case .create_list: return `{"name":"Synthetic"}`
	case .update_list: return `{"listId":"42","name":"Synthetic"}`
	case .delete_list, .follow_list, .unfollow_list, .pin_list, .unpin_list: return `{"listId":"42"}`
	case .add_list_member, .remove_list_member: return `{"listId":"42","userId":"9"}`
	case .update_stream_rules: return `{"addJSON":"[{\"value\":\"synthetic\"}]"}`
	case .create_article_draft: return `{"title":"Synthetic","text":"Synthetic"}`
	case .publish_article: return `{"articleId":"42"}`
	case .create_direct_message: return `{"participantId":"42","text":"Synthetic"}`
	case .create_direct_message_in_conversation: return `{"conversationId":"42-9","text":"Synthetic"}`
	case .create_direct_message_conversation: return `{"participantIds":["42","9"],"text":"Synthetic"}`
	case .delete_direct_message: return `{"eventId":"42"}`
	case .collect: return `{"input":{"options":{"mode":"lookup","ids":[]}}}`
	case .digest: return `{"input":{"operation":"no-digest-output","upstream":[{"output":{"payload":{"maxFetchedPostId":"42"}}}]}}`
	case .hide_reply: return `{"postId":"42","hidden":false}`
	case .block_direct_messages, .unblock_direct_messages: return `{"userId":"42"}`
	case .delete_community_note: return `{"id":"n1"}`
	case .delete_webhook, .validate_webhook, .create_account_activity_subscription: return `{"webhookId":"w1"}`
	case .finalize_media_upload: return `{"mediaId":"71"}`
	case .initialize_chat_conversation_keys, .mark_chat_conversation_read, .send_chat_typing_indicator: return `{"id":"c1"}`
	case .create_compliance_job: return `{"type":"tweets","name":"job","resumable":false}`
	case .create_community_note: return `{"postId":"42","classification":"MISINFORMED_OR_POTENTIALLY_MISLEADING","text":"Note"}`
	case .evaluate_community_note: return `{"postId":"42","noteText":"Note"}`
	case .create_media_metadata: return `{"mediaId":"71","altText":"Blue"}`
	case .delete_media_subtitles: return `{"mediaId":"71","languageCode":"en"}`
	case .create_webhook: return `{"url":"https://fixture.invalid/events"}`
	case .replay_webhook: return `{"webhookId":"w1","fromDate":"2026-01-01","toDate":"2026-01-02"}`
	case .delete_account_activity_subscription: return `{"webhookId":"w1","userId":"42"}`
	case .create_activity_subscription: return `{"eventType":"post","filter":"sample","tag":"t","webhookId":"w1"}`
	case .update_activity_subscription: return `{"subscriptionId":"s1","filter":"updated"}`
	case .delete_activity_subscription: return `{"subscriptionId":"s1"}`
	case .upload_media: return `{"filePath":"/private/x/photo.png","mediaCategory":"tweet_image","shared":false,"additionalOwners":["42"]}`
	case .append_media_upload: return `{"filePath":"/private/x/photo.png","mediaId":"71","segmentIndex":0}`
	case .append_chat_media_upload: return `{"filePath":"/private/x/photo.png","id":"71","conversationId":"9-42","mediaHashKey":"synthetic","segmentIndex":0}`

	}
	return ""
}

@(private = "file")
x_help_field :: proc(id: spec.ID) -> string {
	return "ok" if spec.get(id).effect == .Upload else spec.get(id).fields[0]
}

@(private = "file")
x_help_details :: proc(storage: []u8, row: spec.Row, limits: string) -> (string, bool) {
	n := copy(storage, limits)
	title := " Select "
	if len(title) > len(storage)-n {return "", false}
	n += copy(storage[n:], title)
	for field, i in row.fields {
		if len(field)+1 > len(storage)-n {return "", false}
		if i != 0 {n += copy(storage[n:], ",")}
		n += copy(storage[n:], field)
	}
	n += copy(storage[n:], ".")
	if len(row.parameters) != 0 {
		title = " Arguments "
		if len(title) > len(storage)-n {return "", false}
		n += copy(storage[n:], title)
		for parameter, i in row.parameters {
			if len(parameter.name)+4 > len(storage)-n {return "", false}
			if i != 0 {n += copy(storage[n:], ", ")}
			if !parameter.required {n += copy(storage[n:], "[")}
			n += copy(storage[n:], parameter.name)
			if !parameter.required {n += copy(storage[n:], "]")}
		}
		n += copy(storage[n:], ".")
	}
	return string(storage[:n]), n < len(storage)
}
