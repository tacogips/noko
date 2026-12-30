package serviceclient

import "core:mem"
import "core:strconv"
import lv "../launchvalues"

Submit_Result :: enum {
	Invalid, Done, Cancelled, Timed_Out, Interrupted, Usage, Failed, Stale, Output,
	Unsupported_Override, Autonomy_Not_Available, Topic_Pool_Not_Enabled, Graphql_Error,
}

@(private)
submit_reply :: proc(raw: string, run: u64) -> Submit_Result {
	// The scanner validates UTF-8, number spelling and the complete document.
	// All returned facts are scalars. Parsing needs no heap or temporary allocator.
	decoded: [BODY_MAX]u8
	tape: [lv.MAX_TOKENS]lv.Token
	defer mem.zero_explicit(&decoded, size_of(decoded))
	defer mem.zero_explicit(&tape, size_of(tape))
	bytes := transmute([]u8)raw
	scanned := lv.scan(bytes, decoded[:], tape[:])
	if scanned.code != .None {return .Failed}
	root := lv.Value{source = bytes, decoded = decoded[:scanned.used], tape = tape[:scanned.count]}
	if lv.kind(root) != .Object || lv.validate(root) != .None {return .Failed}
	data := lv.member(root, "data")
	errors := lv.member(root, "errors")
	if lv.kind(errors) != .Absent {
		if !submit_members(root, {"data", "errors"}) ||
		   (lv.kind(data) != .Absent && lv.kind(data) != .Null) {return .Failed}
		return submit_errors(errors)
	}
	if !submit_members(root, {"data"}) || !submit_members(data, {"executeWorkflow"}) {return .Failed}
	payload := lv.member(data, "executeWorkflow")
	if !submit_members(payload, {"sessionId", "status", "exitCode"}) {return .Failed}
	id, ok := decimal(lv.text(lv.member(payload, "sessionId")), max(u64))
	if !ok || id != run {return .Failed}
	status := lv.text(lv.member(payload, "status"))
	exit, integer := lv.integer(lv.member(payload, "exitCode"))
	if !integer {return .Failed}
	if status == "completed" && exit == 0 {return .Done}
	if status == "cancelled" && exit == 130 {return .Cancelled}
	return .Failed
}

@(private)
submit_members :: proc(object: lv.Value, keys: []string) -> bool {
	if lv.kind(object) != .Object {return false}
	cursor: u32
	for {
		key, _, more := lv.next(object, &cursor)
		if !more {return true}
		found := false
		for allowed in keys {
			if allowed == key {found = true; break}
		}
		if !found {return false}
	}
}

@(private)
submit_errors :: proc(errors: lv.Value) -> Submit_Result {
	if lv.kind(errors) != .Array {return .Failed}
	cursor: u32
	result := Submit_Result.Invalid
	for {
		_, item, more := lv.next(errors, &cursor)
		if !more {return result if cursor != 0 else .Failed}
		if result == .Invalid {result = .Graphql_Error}
		if lv.kind(lv.member(item, "message")) != .Text ||
		   !submit_members(item, {"message", "path", "locations", "extensions"}) {return .Failed}
		ext := lv.member(item, "extensions")
		if lv.kind(ext) != .Absent && lv.kind(ext) != .Object {return .Failed}
		switch lv.text(lv.member(ext, "code")) {
		case "AUTONOMY_NOT_AVAILABLE": result = .Autonomy_Not_Available
		case "TOPIC_POOL_NOT_ENABLED":
			if result != .Autonomy_Not_Available {result = .Topic_Pool_Not_Enabled}
		case "UNSUPPORTED_OVERRIDE":
			if result == .Graphql_Error {result = .Unsupported_Override}
		}
	}
}

@(private)
submit_output :: proc(buffer: []u8, run: u64, result: Submit_Result, as_json: bool) -> []u8 {
	status, exit := "completed", 0
	#partial switch result {
	case .Done:
	case .Cancelled: status, exit = "cancelled", 130
	case .Timed_Out: status, exit = "timed_out", 1
	case: return nil
	}
	w := lv.Writer{buffer = buffer}
	if as_json {
		if !lv.write(&w, `{"sessionId":`) {return nil}
		if result == .Timed_Out {
			if !lv.write(&w, "null") {return nil}
		} else {
			id: [24]u8
			if !lv.write_text(&w, strconv.write_uint(id[:], run, 10)) {return nil}
		}
		if !lv.write(&w, `,"status":`) || !lv.write_text(&w, status) ||
		   !lv.write(&w, `,"exitCode":`) || !lv.write_integer(&w, i64(exit)) ||
		   !lv.write(&w, "}") {return nil}
	} else if !lv.write(&w, status) {return nil}
	if !lv.write(&w, "\n") {return nil}
	return buffer[:w.used]
}
