package youtube_spec

import "core:strings"

Mode :: enum u8 {Invalid, Get, Plan, Apply, Status, Reconcile}
Command :: struct {
	id: ID,
	operands: Operands,
	mode: Mode,
	account, reader, reader_grant, related, read_grant: string,
	intent, confirm, asserted_channel, asserted_privacy, correlation: string,
	snapshot, step: string,
}

parse :: proc(args: []string) -> (Command, bool) {
	if len(args) == 0 {return {}, false}
	cmd := Command{id = resolve(args[0])}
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
		case "--related-grant": cmd.related = value
		case "--read-grant": cmd.read_grant = value
		case "--expected-channel": channel = value
		case "--confirm-account": cmd.asserted_channel = value
		case "--confirm-status": cmd.asserted_privacy = value
		case "--confirm": cmd.confirm = value
		case "--snapshot": cmd.snapshot = value
		case "--step": cmd.step = value
		case "--correlation": cmd.correlation = value
		case "--apply", "--status", "--reconcile":
			if cmd.mode != .Invalid {return {}, false}
			switch flag {
			case "--apply": cmd.mode = .Apply
			case "--status": cmd.mode = .Status
			case "--reconcile": cmd.mode = .Reconcile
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
	if !identifier(cmd.account) || grant != row.name || cmd.mode == .Invalid {return {}, false}
	if (cmd.snapshot != "") != (cmd.step != "") {return {}, false}
	if cmd.snapshot != "" {
		return cmd, cmd.mode == .Plan && query == {} && channel == "" && id == "" && privacy == "" &&
			name == "" && language == "" && media == "" && file == "" && title == "" && description == "" &&
			scope == "" && cmd.confirm == "" && cmd.asserted_channel == "" && cmd.asserted_privacy == "" &&
			cmd.correlation == ""
	}
	if row.role == .Reader {
		if scope != "" || cmd.reader != "" || cmd.reader_grant != "" || cmd.related != "" || cmd.mode != .Get ||
		   channel != "" || id != "" || privacy != "" || name != "" || language != "" || media != "" ||
		   title != "" || description != "" || cmd.confirm != "" || cmd.asserted_channel != "" ||
		   cmd.asserted_privacy != "" || cmd.correlation != "" {return {}, false}
	} else {
		if scope != "force-ssl" || cmd.mode == .Get {return {}, false}
		if cmd.mode == .Status || cmd.mode == .Reconcile {
			return cmd, cmd.mode == .Status && channel == "" && id == "" && privacy == "" && name == "" &&
				language == "" && media == "" && title == "" && description == "" &&
				file == "" && cmd.read_grant == "" && cmd.confirm == "" && cmd.reader == "" &&
				cmd.reader_grant == "" && cmd.related == "" &&
				cmd.asserted_channel == "" && cmd.asserted_privacy == "" && cmd.correlation == ""
		}
		if !identifier(cmd.reader) || cmd.reader == cmd.account || cmd.reader_grant != "channels" {return {}, false}
		if cmd.id == .Video_Privacy || cmd.id == .Caption_Upload {
			right, _, account := strings.partition(cmd.related, "@")
			if right != "videos" || account != cmd.reader {return {}, false}
		} else if cmd.related != "" {return {}, false}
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
	case .Video_Upload: cmd.operands = Upload{channel, title, description, media, {path = file}}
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
