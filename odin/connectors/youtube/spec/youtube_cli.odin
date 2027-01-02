package youtube_spec

import "core:strings"

Mode :: enum u8 {Invalid, Get, Plan, Apply, Status}
Command :: struct {
	id: ID,
	operands: Operands,
	mode: Mode,
	account, reader, reader_grant, related_operation, related_account, read_grant: string,
	intent, confirm, asserted_channel, asserted_privacy, correlation: string,
	snapshot, step: string,
}

parse :: proc(args: []string) -> (Command, bool) {
	if len(args) == 0 {return {}, false}
	local := "subscriptions" if args[0] == "list" else args[0]
	cmd := Command{id = resolve(local)}
	row := get(cmd.id)
	if row.id == .Invalid {return {}, false}
	if row.effect == .Read {cmd.mode = .Get}
	grant, scope: string
	query: Query
	channel, id, privacy, name, language, media, file, title, description: string
	seen: [64]string
	count := 0
	for i := 1; i < len(args); {
		flag := args[i]
		i += 1
		if !strings.has_prefix(flag, "--") || count == len(seen) {return {}, false}
		for other in seen[:count] {
			if other == flag {return {}, false}
		}
		seen[count] = flag
		count += 1
		if flag == "--plan" {
			if cmd.mode != .Invalid && cmd.mode != .Get {return {}, false}
			cmd.mode = .Plan
			continue
		}
		if i == len(args) {return {}, false}
		value := args[i]
		i += 1
		if value == "" || strings.has_prefix(value, "--") {return {}, false}
		switch flag {
		case "--account": cmd.account = value
		case "--grant": grant = value
		case "--scope": scope = value
		case "--reader-account": cmd.reader = value
		case "--reader-grant": cmd.reader_grant = value
		case "--related-grant":
			cmd.related_operation, _, cmd.related_account = strings.partition(value, "@")
			if cmd.related_operation != "videos" || !account_name(cmd.related_account) {return {}, false}
		case "--read-grant": cmd.read_grant = value
		case "--expected-channel": channel = value
		case "--confirm-account": cmd.asserted_channel = value
		case "--confirm-status": cmd.asserted_privacy = value
		case "--confirm": cmd.confirm = value
		case "--snapshot": cmd.snapshot = value
		case "--step": cmd.step = value
		case "--correlation": cmd.correlation = value
		case "--apply", "--status":
			if cmd.mode != .Invalid {return {}, false}
			switch flag {
			case "--apply": cmd.mode = .Apply
			case "--status": cmd.mode = .Status
			}
			cmd.intent = value
		case "--channel-id":
			if cmd.id != .Insert {return {}, false}
			id = value
		case "--subscription-id":
			if cmd.id != .Delete {return {}, false}
			id = value
		case "--video-id":
			if cmd.id != .Video_Privacy && cmd.id != .Caption_Upload {return {}, false}
			id = value
		case "--privacy": privacy = value
		case "--name": name = value
		case "--language": language = value
		case "--media-type": media = value
		case "--input": file = value
		case "--title": title = value
		case "--description": description = value
		case:
			if row.role != .Reader || int(query.count) == len(query.pairs) ||
			   !query_key(cmd.id, flag[2:]) || cmd.id == .Collect {return {}, false}
			query.pairs[query.count] = {flag[2:], value}
			query.count += 1
		}
	}
	if !account_name(cmd.account) || grant != row.name || cmd.mode == .Invalid {return {}, false}
	if (cmd.snapshot != "") != (cmd.step != "") {return {}, false}
	if cmd.snapshot != "" {
		return cmd, cmd.mode == .Plan && query == {} && channel == "" && id == "" && privacy == "" &&
			name == "" && language == "" && media == "" && file == "" && title == "" && description == "" &&
			scope == "" && cmd.confirm == "" && cmd.asserted_channel == "" && cmd.asserted_privacy == "" &&
			cmd.correlation == ""
	}
	if row.role == .Reader {
		if scope != "" || cmd.reader != "" || cmd.reader_grant != "" || (cmd.related_operation != "" || cmd.related_account != "") || cmd.mode != .Get ||
		   channel != "" || id != "" || privacy != "" || name != "" || language != "" || media != "" ||
		   title != "" || description != "" || cmd.confirm != "" || cmd.asserted_channel != "" ||
		   cmd.asserted_privacy != "" || cmd.correlation != "" {return {}, false}
	} else {
		if scope != "force-ssl" || cmd.mode == .Get {return {}, false}
		if cmd.mode == .Status {
			return cmd, channel == "" && id == "" && privacy == "" && name == "" &&
				language == "" && media == "" && title == "" && description == "" &&
				file == "" && cmd.read_grant == "" && cmd.confirm == "" && cmd.reader == "" &&
				cmd.reader_grant == "" && cmd.related_operation == "" && cmd.related_account == "" &&
				cmd.asserted_channel == "" && cmd.asserted_privacy == "" && cmd.correlation == ""
		}
		if !account_name(cmd.reader) || cmd.reader == cmd.account || cmd.reader_grant != "channels" {return {}, false}
		if cmd.id == .Video_Privacy || cmd.id == .Caption_Upload {
			if cmd.related_operation != "videos" || cmd.related_account != cmd.reader {return {}, false}
		} else if (cmd.related_operation != "" || cmd.related_account != "") {return {}, false}
		if cmd.id == .Video_Upload {
			if !identifier(cmd.correlation) {return {}, false}
		} else if cmd.correlation != "" {return {}, false}
		if cmd.mode == .Apply {
			if cmd.confirm == "" || cmd.asserted_channel != channel ||
			   cmd.asserted_privacy != privacy {return {}, false}
		} else if cmd.confirm != "" || cmd.asserted_channel != "" || cmd.asserted_privacy != "" {return {}, false}
	}
	if file != cmd.read_grant || (file != "") != (row.bounds.file != 0) ||
	   (privacy != "" && cmd.id != .Video_Privacy) ||
	   ((name != "" || language != "") && cmd.id != .Caption_Upload) ||
	   (media != "" && cmd.id != .Caption_Upload && cmd.id != .Video_Upload) ||
	   ((title != "" || description != "") && cmd.id != .Video_Upload) {return {}, false}
	switch cmd.id {
	case .Invalid: return {}, false
	case .List, .Videos, .Channels, .Playlist_Items, .Captions: cmd.operands = query
	case .Collect: cmd.operands = Collect{{path = file}}
	case .Insert: cmd.operands = Insert{channel, id}
	case .Delete: cmd.operands = Delete{channel, id}
	case .Video_Privacy: cmd.operands = Privacy{channel, id, privacy}
	case .Caption_Upload: cmd.operands = Caption{channel, id, name, language, media, {path = file}}
	case .Video_Upload: cmd.operands = Upload{channel, title, description, media, cmd.correlation, {path = file}}
	}
	return cmd, validate(cmd.id, cmd.operands) == .OK
}

file_of :: proc(value: Operands) -> FileRef {
	#partial switch v in value {
	case Collect: return v.file
	case Caption: return v.file
	case Upload: return v.file
	}
	return {}
}

channel_of :: proc(value: Operands) -> string {
	#partial switch v in value {
	case Insert: return v.expected_channel
	case Delete: return v.expected_channel
	case Privacy: return v.expected_channel
	case Caption: return v.expected_channel
	case Upload: return v.expected_channel
	}
	return ""
}

target_of :: proc(value: Operands) -> string {
	#partial switch v in value {
	case Query:
		for i in 0..<int(v.count) {
			pair := v.pairs[i]
			if pair.key == "id" || pair.key == "videoId" || pair.key == "playlistId" ||
			   pair.key == "channelId" || pair.key == "forChannelId" || pair.key == "forHandle" ||
			   pair.key == "forUsername" {return pair.value}
		}
	case Insert: return v.channel_id
	case Delete: return v.subscription_id
	case Privacy: return v.video_id
	case Caption: return v.video_id
	}
	return ""
}

account_name :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > 64 {return false}
	for c, i in transmute([]byte)value {
		if c >= 'a' && c <= 'z' || c >= '0' && c <= '9' {continue}
		if i == 0 || c != '-' && c != '_' {return false}
	}
	return true
}

AUTH_HELP :: `noko connector youtube auth login --account ALIAS --role reader|writer --scope readonly|force-ssl --policy LEAF
  Choose --oauth-client-file LEAF for interactive consent. The command prints the consent URL for manual opening.
  Or import using --access-token-file LEAF --expires-at UNIX_SECONDS, --token-json-file LEAF, or --saved-token-file LEAF.
  Login accepts --no-open and --timeout SECONDS (1–600). All leaves are private files in the Noko app root.
noko connector youtube auth status|refresh|logout --account ALIAS --role reader|writer
  Status and logout operate on the local grant. Refresh contacts Google and fences any old approvals.
`

GUIDE :: `YouTube Data API v3

Use separate reader and writer aliases with owner-approved policies. Reader operations require readonly.
Writes require --scope force-ssl, --expected-channel ID, --reader-account ALIAS and --reader-grant channels.
Caption and privacy also require --related-grant videos@ALIAS for the same reader.
Input files use paths relative to the private Noko app root and require an exact --read-grant PATH.

Preview with --plan. Apply the same operands with --apply ID --confirm DIGEST --confirm-account ID.
Video privacy additionally requires --confirm-status private|unlisted|public. Upload starts private and uses an explicit --correlation ID.
Inspect local evidence using OP --account ALIAS --grant OP --scope force-ssl --status ID. Status authority requires the empty policy target and root.
After an uncertain delivery use status before authorizing any further work.
` + AUTH_HELP

// Recheck typed callers at the adapter boundary, including saved dispatch.
command_valid :: proc(cmd: Command) -> bool {
	row := get(cmd.id)
	if row.id == .Invalid || !account_name(cmd.account) || cmd.snapshot != "" || cmd.step != "" {return false}
	if cmd.mode == .Status {
		return row.role == .Writer && len(cmd.intent) == 32 && cmd.confirm == "" && cmd.reader == "" &&
		       cmd.reader_grant == "" && cmd.related_operation == "" && cmd.related_account == "" && cmd.read_grant == "" &&
		       cmd.asserted_channel == "" && cmd.asserted_privacy == "" && cmd.correlation == ""
	}
	if validate(cmd.id, cmd.operands) != .OK || file_of(cmd.operands).path != cmd.read_grant {return false}
	if row.role == .Reader {
		return cmd.mode == .Get && cmd.intent == "" && cmd.confirm == "" && cmd.reader == "" &&
		       cmd.reader_grant == "" && cmd.related_operation == "" && cmd.related_account == "" && cmd.asserted_channel == "" &&
		       cmd.asserted_privacy == "" && cmd.correlation == ""
	}
	if cmd.mode != .Apply && cmd.mode != .Plan || !account_name(cmd.reader) ||
	   cmd.reader == cmd.account || cmd.reader_grant != "channels" {return false}
	if cmd.id == .Video_Privacy || cmd.id == .Caption_Upload {
		if cmd.related_operation != "videos" || cmd.related_account != cmd.reader {return false}
	} else if (cmd.related_operation != "" || cmd.related_account != "") {return false}
	if cmd.id == .Video_Upload {
		upload, typed := cmd.operands.(Upload)
		if !typed || cmd.correlation != upload.correlation {return false}
	} else if cmd.correlation != "" {return false}
	if cmd.mode == .Plan {
		return cmd.intent == "" && cmd.confirm == "" && cmd.asserted_channel == "" && cmd.asserted_privacy == ""
	}
	privacy := ""
	if value, ok := cmd.operands.(Privacy); ok {privacy = value.privacy}
	return len(cmd.intent) == 32 && len(cmd.confirm) == 64 &&
	       cmd.asserted_channel == channel_of(cmd.operands) && cmd.asserted_privacy == privacy
}
