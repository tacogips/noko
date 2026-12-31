package flowplan

import youtube "../connectors/youtube/spec"

youtube_workflow_lookup :: proc(local: string) -> Social_Row {
	return youtube_workflow_row(youtube.resolve(local))
}

youtube_workflow_row :: proc(id: youtube.ID) -> Social_Row {
	row := youtube.get(id)
	if row.id == .Invalid {return {}}
	return {u16(row.id), row.name, .Required if row.effect == .Mutation else .None}
}

// The cursor borrows the compiler's checked tape. Decode strings and bytes
// directly from the checked pool and keep only closed, allocation-free values.
youtube_workflow_decode :: proc(id: youtube.ID, value: Social_Literal) -> (youtube.Operands, bool) {
	if int(value.index) >= len(value.tape) {return {}, false}
	object := value.tape[value.index]
	if object.kind != .Object || object.next > u32(len(value.tape)) || object.next <= value.index {return {}, false}
	row := youtube.get(id)
	if row.id == .Invalid {return {}, false}
	query: youtube.Query
	channel, target, privacy, name, language, media, title, description, correlation: string
	input: youtube.FileRef
	seen: [16]string
	count := 0
	for i := value.index+1; i < object.next; {
		if i+1 >= object.next || value.tape[i].kind != .Key || count == len(seen) {return {}, false}
		key := youtube_literal_text(value, i)
		for previous in seen[:count] {if key == previous {return {}, false}}
		seen[count] = key
		count += 1
		arg := value.tape[i+1]
		if arg.next <= i+1 || arg.next > object.next {return {}, false}
		if row.role == .Reader && id != .Collect {
			if arg.kind != .Text || !youtube.query_key(id, key) {return {}, false}
			query.pairs[query.count] = {key, youtube_literal_text(value, i+1)}
			query.count += 1
		} else if key == "input" {
			if row.bounds.file == 0 {return {}, false}
			ok: bool
			input, ok = youtube_literal_file(value, i+1, row.bounds.file)
			if !ok {return {}, false}
		} else {
			if arg.kind != .Text || id == .Collect {return {}, false}
			text := youtube_literal_text(value, i+1)
			switch key {
			case "expectedChannel": channel = text
			case "channelId":
				if id != .Insert {return {}, false}
				target = text
			case "subscriptionId":
				if id != .Delete {return {}, false}
				target = text
			case "videoId":
				if id != .Caption_Upload && id != .Video_Privacy {return {}, false}
				target = text
			case "privacy":
				if id != .Video_Privacy {return {}, false}
				privacy = text
			case "name":
				if id != .Caption_Upload {return {}, false}
				name = text
			case "language":
				if id != .Caption_Upload {return {}, false}
				language = text
			case "mediaType":
				if id != .Caption_Upload && id != .Video_Upload {return {}, false}
				media = text
			case "title":
				if id != .Video_Upload {return {}, false}
				title = text
			case "description":
				if id != .Video_Upload {return {}, false}
				description = text
			case "correlation":
				if id != .Video_Upload {return {}, false}
				correlation = text
			case: return {}, false
			}
		}
		i = arg.next
	}
	decoded: youtube.Operands
	switch id {
	case .Invalid: return {}, false
	case .List, .Videos, .Channels, .Playlist_Items, .Captions: decoded = query
	case .Collect: decoded = youtube.Collect{input}
	case .Insert: decoded = youtube.Insert{channel, target}
	case .Delete: decoded = youtube.Delete{channel, target}
	case .Video_Privacy: decoded = youtube.Privacy{channel, target, privacy}
	case .Caption_Upload: decoded = youtube.Caption{channel, target, name, language, media, input}
	case .Video_Upload: decoded = youtube.Upload{channel, title, description, media, correlation, input}
	}
	return decoded, youtube.validate(id, decoded) == .OK
}

@(private)
youtube_literal_text :: proc(value: Social_Literal, index: u32) -> string {
	t := value.tape[index]
	if t.offset > u32(len(value.pool)) || t.size > u32(len(value.pool))-t.offset {return ""}
	return string(value.pool[t.offset:t.offset+t.size])
}

@(private)
youtube_literal_file :: proc(value: Social_Literal, index: u32, limit: u64) -> (youtube.FileRef, bool) {
	object := value.tape[index]
	if object.kind != .Object || object.next > u32(len(value.tape)) {return {}, false}
	file: youtube.FileRef
	for i := index+1; i < object.next; {
		if i+1 >= object.next || value.tape[i].kind != .Key {return {}, false}
		arg := value.tape[i+1]
		if arg.next != i+2 {return {}, false}
		switch youtube_literal_text(value, i) {
		case "path":
			if file.path != "" || arg.kind != .Text {return {}, false}
			file.path = youtube_literal_text(value, i+1)
			if file.path == "" {return {}, false}
		case "length":
			if file.length != 0 || arg.kind != .Number || arg.start >= arg.end || arg.end > u32(len(value.source)) {
				return {}, false
			}
			for c in value.source[arg.start:arg.end] {
				if c < '0' || c > '9' || u64(c-'0') > limit || file.length > (limit-u64(c-'0'))/10 {
					return {}, false
				}
				file.length = file.length*10+u64(c-'0')
			}
			if file.length == 0 {return {}, false}
		case "sha256":
			text := youtube_literal_text(value, i+1)
			if file.sha256 != {} || arg.kind != .Text || len(text) != 64 {return {}, false}
			for &b, j in &file.sha256 {
				hi, a := hex_nibble(text[2*j])
				lo, z := hex_nibble(text[2*j+1])
				if !a || !z {return {}, false}
				b = hi<<4 | lo
			}
			if file.sha256 == {} {return {}, false}
		case: return {}, false
		}
		i = arg.next
	}
	return file, file.length != 0 && youtube.file_valid(file, limit)
}
