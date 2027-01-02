#+build darwin
package statestephost

import statestep ".."
import policy "../../cachepolicy"
import mr "../../memoryrecords"
import store "../../memoryrecords/store"
import "core:strings"
import "core:time"

DEFAULT_MEMORY :: "chat-memory"
// Entries of a tag, id, pattern or file list, as in Rust.
MAX_LIST :: 100

@(private)
memory_reason :: proc(e: store.Error) -> statestep.Reason {
	switch e {
	case .None: return .None
	case .Invalid: return .Config
	case .Not_Found, .Link: return .Missing
	case .Unsafe, .Foreign, .Owner: return .Unsafe
	case .Exhausted, .Limit: return .Limit
	case .Resource: return .Out_Of_Memory
	case .Busy: return .Busy
	case .Io: return .Storage
	case .Corrupt: return .Corrupt
	case .Conflict: return .Conflict
	case .Scope: return .Denied
	}
	return .Storage
}

@(private)
memory_definite :: proc(e: store.Error) -> bool {
	#partial switch e {
	case .Invalid, .Not_Found, .Unsafe, .Foreign, .Owner, .Link, .Exhausted, .Limit, .Busy, .Conflict, .Scope:
		return true
	}
	return false
}

// A list of at most MAX_LIST non-empty strings; absent is empty.
@(private)
string_list :: proc(w: ^Work, v: policy.Value, present: bool) -> ([]string, statestep.Reason) {
	if !present {return nil, .None}
	if v.kind != .Array || len(v.items) > MAX_LIST {return nil, .Config}
	out, err := make([]string, len(v.items), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for item, i in v.items {
		if item.kind != .String || item.text == "" || len(item.text) > 1024 {return nil, .Config}
		out[i] = item.text
	}
	return out, .None
}

// `tags`, else the one `tag`.
@(private)
one_or_many :: proc(w: ^Work, many, one: string) -> ([]string, statestep.Reason) {
	// The config before the input, in either spelling: an earlier result that
	// carries an empty list must not hide an authored value.
	for source in ([2]policy.Value{w.config, w.input}) {
		if v, found := policy.member(source, many); found {return string_list(w, v, true)}
		v, found := policy.member(source, one)
		if !found || v.kind != .String {continue}
		out, err := make([]string, 1, w.a)
		if err != nil {return nil, .Out_Of_Memory}
		out[0] = v.text
		return out, .None
	}
	return nil, .None
}

@(private)
record_ids :: proc(w: ^Work) -> ([]i64, statestep.Reason) {
	items: []policy.Value
	for source in ([2]policy.Value{w.config, w.input}) {
		if many, found := policy.member(source, "relatedRecordIds"); found {
			if many.kind != .Array || len(many.items) > MAX_LIST {return nil, .Config}
			items = many.items
			break
		}
		if one, found := policy.member(source, "relatedRecordId"); found {
			single, err := make([]policy.Value, 1, w.a)
			if err != nil {return nil, .Out_Of_Memory}
			single[0] = one
			items = single
			break
		}
	}
	if len(items) == 0 {return nil, .None}
	out, err := make([]i64, len(items), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for item, i in items {
		n, ok := policy.integer(item)
		if !ok || n <= 0 {return nil, .Config}
		out[i] = n
	}
	return out, .None
}

// A member of the config or input, else of one of the nested inputs that Rust
// also searches.
@(private)
nested_input :: proc(w: ^Work, name: string) -> (policy.Value, bool) {
	PATHS := [?]string{"workflowInput", "event/input", "event/input/payload", "input"}
	for path in PATHS {
		if holder, found := at_path(w.input, path); found {
			if v, has := policy.member(holder, name); has {return v, true}
		}
	}
	return {}, false
}

// One path string, or an object whose only member names a path.
@(private)
file_path_of :: proc(w: ^Work, entry: policy.Value, authored: bool) -> (string, statestep.Reason) {
	value := entry
	if value.kind == .Object {
		if len(value.members) != 1 {return "", .Unsupported}
		switch value.members[0].key {
		case "path", "localPath", "imagePath", "downloadPath":
		case: return "", .Unsupported
		}
		value = value.members[0].value
	}
	// Only authored paths are templates.
	if authored {
		budget := 4096
		rendered, ok := render_value(w, value, &budget)
		if !ok {return "", .Template}
		value = rendered
	}
	if value.kind != .String || value.text == "" {return "", .Config}
	for c in transmute([]u8)value.text {
		if c < 0x20 || c == 0x7f {return "", .Config}
	}
	rest := value.text
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." {return "", .Config}
	}
	return value.text, .None
}

// The files of a save or update: nil with .Keep leaves the stored ones.
@(private)
memory_files :: proc(w: ^Work, update: bool) -> (files: []string, mode: mr.Files_Mode, reason: statestep.Reason) {
	if v, found := field(w, "clearFiles"); found && v.kind == .Bool && v.boolean {
		return nil, .Clear if update else .Replace, .None
	}
	list: policy.Value
	present, authored := false, false
	// The Rust order. attachments and imagePaths are read from the input only.
	for name in ([?]string{"files", "attachments", "filePaths", "imagePaths"}) {
		if v, found := policy.member(w.config, name); found {
			list, present, authored = v, true, true
		} else if v, found = policy.member(w.input, name); found {
			list, present = v, true
		} else if name != "filePaths" {
			list, present = nested_input(w, name)
		}
		if present {break}
	}
	if !present {
		for name in ([?]string{"filePath", "imagePath"}) {
			v, found := policy.member(w.config, name)
			authored = found
			if !found {v, found = policy.member(w.input, name)}
			if !found {continue}
			one, err := make([]string, 1, w.a)
			if err != nil {return nil, .Keep, .Out_Of_Memory}
			one[0], reason = file_path_of(w, v, authored)
			return one, .Replace, reason
		}
		return nil, .Keep if update else .Replace, .None
	}
	if list.kind != .Array || len(list.items) > MAX_LIST {return nil, .Keep, .Config}
	out, err := make([]string, len(list.items), w.a)
	if err != nil {return nil, .Keep, .Out_Of_Memory}
	n := 0
	for entry in list.items {
		if entry.kind == .Null {continue}
		out[n], reason = file_path_of(w, entry, authored)
		if reason != .None {return nil, .Keep, reason}
		n += 1
	}
	if n == 0 && update {return nil, .Keep, .None}
	return out[:n], .Replace, .None
}

@(private)
memory_payload :: proc(w: ^Work) -> (string, statestep.Reason) {
	value, found := field(w, "payload")
	// payloadTemplate is read from the rendered config or the input.
	if template, has := field(w, "payloadTemplate"); has {
		value, found = template, true
	}
	if !found {
		source := "input"
		if v, has := field(w, "payloadSource"); has {
			if v.kind != .String {return "", .Config}
			source = v.text
		}
		switch source {
		case "input", "resolvedInput", "variables": value = w.input
		case "event":
			event, has := policy.member(w.input, "event")
			value = event if has else policy.Value{kind = .Object}
		case: return "", .Config
		}
	}
	text := policy.canonical(value, w.a)
	if len(text) > mr.MAX_PAYLOAD_BYTES {return "", .Limit}
	canonical, err := mr.canonicalize(text, w.a)
	switch err {
	case .None:
	case .Resource: return "", .Out_Of_Memory
	// A fraction, an exponent or a nesting the store does not hold.
	case .Invalid: return "", .Value
	}
	return canonical, .None
}

// An integer member with a default, at least 1 and at most most.
@(private)
bounded_field :: proc(w: ^Work, name: string, fallback, most: int) -> (int, statestep.Reason) {
	v, found := field(w, name)
	if !found {return fallback, .None}
	n, ok := policy.integer(v)
	if !ok || n < 1 {return 0, .Config}
	if n > i64(most) {return 0, .Limit}
	return int(n), .None
}

@(private)
memory_write :: proc(w: ^Work, command: ^mr.Command) -> statestep.Reason {
	update := command.verb == .Update
	reason: statestep.Reason
	command.tags, reason = one_or_many(w, "tags", "tag")
	if reason != .None {return reason}
	command.related, reason = record_ids(w)
	if reason != .None {return reason}
	command.files, command.files_mode, reason = memory_files(w, update)
	if reason != .None {return reason}
	command.payload, reason = memory_payload(w)
	if reason != .None {return reason}
	if update {
		// The store never changes the node of a record.
		if _, found := policy.member(w.config, "nodeId"); found {return .Unsupported}
		id, has := field(w, "recordId")
		n, ok := policy.integer(id)
		if !has || !ok || n <= 0 {return .Config}
		command.record_id = n
		only, has_only := field(w, "workflowScopeOnly")
		if scope, found := field(w, "nodeScope"); found && !(has_only && only.kind == .Bool && only.boolean) {
			if scope.kind != .String {return .Config}
			command.node, command.has_node = scope.text, true
		}
		return .None
	}
	node, found := field(w, "nodeId")
	if !found {node, found = policy.member(w.input, "memoryNodeId")}
	command.node = w.r.node
	if found {
		if node.kind != .String || node.text == "" {return .Config}
		command.node = node.text
	}
	command.has_node = true
	return .None
}

// The store command of a memory step.
@(private)
memory_command :: proc(w: ^Work) -> (command: mr.Command, reason: statestep.Reason) {
	command = {memory_id = w.memory_id, workflow = w.r.workflow}
	#partial switch w.r.op {
	case .Memory_Save:
		command.verb = .Save
		return command, memory_write(w, &command)
	case .Memory_Update:
		command.verb = .Update
		return command, memory_write(w, &command)
	case .Memory_Load:
		command.verb = .Load
	case .Memory_Search:
		command.verb = .Search
		command.tags, reason = one_or_many(w, "tags", "tag")
		if reason != .None {return}
		command.related, reason = record_ids(w)
		if reason != .None {return}
		command.patterns, reason = one_or_many(w, "matchPatterns", "match")
		if reason != .None {return}
	case:
		return command, .Config
	}
	command.limit, reason = bounded_field(w, "limit", mr.DEFAULT_LIMIT, mr.MAX_LIMIT)
	if reason != .None {return}
	command.max_payload, reason = bounded_field(w, "maxPayloadBytes", mr.MAX_PAYLOAD_BYTES, mr.MAX_PAYLOAD_BYTES)
	return
}

@(private)
put_strings :: proc(b: ^strings.Builder, list: []string) {
	mr.write_strings(b, list)
}

// The step result of one store line.
@(private)
memory_result :: proc(w: ^Work, command: ^mr.Command, line: string) -> End {
	operation := statestep.op_id(w.r.op)[len("noko/memory-"):]
	b := strings.builder_make(w.a)
	put(&b, `{"status":"ok","operation":`)
	put_quoted(&b, operation)
	put(&b, `,"memoryId":`)
	put_quoted(&b, w.memory_id)
	if command.verb == .Save || command.verb == .Update {
		put(&b, `,"record":`, line)
		put(&b, `,"saved":`, "true" if command.verb == .Save else "false")
		put(&b, `,"updated":`, "true" if command.verb == .Update else "false")
		put(&b, "}")
		return done(strings.to_string(b))
	}
	PREFIX :: `{"records":`
	parsed, ok := policy.parse(line, w.a)
	records, found := policy.member(parsed, "records")
	if w.latch.failed {return NO_MEMORY}
	if !ok || !found || records.kind != .Array || !strings.has_prefix(line, PREFIX) || len(line) <= len(PREFIX) {
		return failed(.Storage)
	}
	total := 0
	for record in records.items {
		files, _ := policy.member(record, "files")
		total += len(files.items)
	}
	paths, err := make([]string, total, w.a)
	if err != nil {return NO_MEMORY}
	text := strings.builder_make(w.a)
	n := 0
	for record, i in records.items {
		if i > 0 {strings.write_byte(&text, '\n')}
		record_line(&text, record, w.a)
		files, _ := policy.member(record, "files")
		for file in files.items {
			paths[n] = file.text
			n += 1
		}
	}
	put(&b, `,"records":`, line[len(PREFIX):len(line) - 1])
	put(&b, `,"recordsText":`)
	put_quoted(&b, strings.to_string(text))
	put(&b, `,"files":[`)
	for path, i in paths {
		if i > 0 {put(&b, ",")}
		put(&b, `{"path":`)
		put_quoted(&b, path)
		put(&b, "}")
	}
	put(&b, `],"filePaths":`)
	put_strings(&b, paths)
	digits: [32]u8
	put(&b, `,"memoryAttachmentCountRead":`, int_text(digits[:], i64(total)))
	put(&b, `,"matchPatterns":`)
	put_strings(&b, command.patterns)
	put(&b, `,"tags":`)
	put_strings(&b, command.tags)
	put(&b, `,"relatedRecordIds":`)
	mr.write_ids(&b, command.related)
	put(&b, `,"limit":`, int_text(digits[:], i64(command.limit)))
	put(&b, `,"maxPayloadBytes":`, int_text(digits[:], i64(command.max_payload)))
	put(&b, "}")
	return done(strings.to_string(b))
}

@(private)
run_memory :: proc(w: ^Work) -> End {
	command, reason := memory_command(w)
	if w.latch.failed {return NO_MEMORY}
	if reason != .None {return failed(reason)}
	path, area_reason := area(w, "memory")
	if area_reason != .None {return failed(area_reason)}
	command.root = path
	// The store takes its directory lock itself, which orders parallel steps.
	start := time.tick_now()
	for {
		if stopped(w) {return STOPPED}
		out, err := store.execute(&command, w.a)
		if err == .None {
			return memory_result(w, &command, strings.trim_right(string(out), "\n"))
		}
		if err == .Busy {
			again, over := pause(w, start)
			if again {continue}
			if over.o == .Stopped {return over}
		}
		if w.effect != .Read && !memory_definite(err) {return LOST}
		return failed(memory_reason(err))
	}
}
