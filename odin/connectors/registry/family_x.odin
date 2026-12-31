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
	example: [516]u8,
}
@(private = "file")
x_help: [int(max(spec.ID)) + 1]X_Help_Storage

@(private = "file")
X_Commands := [?]Social_Command{
	{words = {"auth"}},
	{words = {"capabilities", "list"}},
	{words = {"health"}},
	{words = {"version"}},
}

@(private = "file")
x_metadata := Social_Metadata{
	commands = X_Commands[:],
	guide = "X native connector\n" +
		"Use an owner-approved account policy for the exact role, origin, credential, operation, and target.\n" +
		"Use --arguments with the operation-specific JSON object and --select with exact comma-separated fields.\n" +
		"Effects use --plan, then repeat the operands with --apply ID --confirm DIGEST.\n" +
		"Use --status ID with the account and exact operation grant to reopen private receipt evidence.\n" +
		"The health command validates the local operation table. account_me is an authorized provider read.\n",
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
		account, description, rights, mode := "xr", "Read selected X data.", "Exact X reader alias and operation grant.", ""
		if row.effect == .Stream {
			effects += {.Listens}
			description = "Read a foreground X stream and project complete events."
		}
		if row.effect == .Write {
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
		arg_storage: [240]u8
		argument := x_help_arguments(id)
		args := fmt.bprintf(arg_storage[:], " --arguments '%s'", argument) if argument != "" else ""
		example_text := fmt.bprintf(help.example[:], "noko connector x %s --account %s --grant %s --select %s%s%s%s",
			row.name, account, row.name, row.fields[0], args, reader, mode)
		syntax := fmt.bprintf(help.syntax[:], "noko connector x %s --account ALIAS --grant %s --select FIELDS%s%s%s",
			row.name, row.name, arg_options,
			" --reader-account ALIAS --reader-grant account_me" if reader != "" else "",
			" --plan | --apply ID --confirm DIGEST" if mode != "" else "")
		x_operations[count] = {id = row.name, effect = effect, scope = row.name}
		limits := "Typed arguments at most 262144 bytes. Responses at most 16 MiB."
		if id == .search_posts {limits = "Search maxResults 10 to 100 with a 10 result default. Response at most 8 MiB."}
		if id == .following_timeline {limits = "At most 100 followed users, 100 posts per user and 16 MiB across requests."}
		if row.effect == .Stream {limits = "At most 1000 events, 86400 seconds and 1 MiB per complete frame."}
		x_social_operations[count] = {
			id = fmt.bprintf(help.id[:], "noko.connector.x.%s", row.name),
			name = row.name, syntax = syntax, example = example_text,
			effects = effects, effect = description, rights = rights,
			limits = limits,
			result = .Json,
		}
		count += 1
	}
	if count == 0 {return false}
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
	}
	return ""
}
