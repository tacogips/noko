// The fixed historical documents, their typed variables and the checked reading
// of the one response. Requests are encoded by core:encoding/json. Responses
// are validated and then sliced, so the engine's selection order is kept.
package graphmanagercli

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import mg "../managergraphql"

SESSION_DOCUMENT :: "query($id: String) { managerSession(managerSessionId: $id) { session messages } }"
SEND_DOCUMENT :: "mutation($input: SendManagerMessageInput!) { sendManagerMessage(input: $input) { accepted managerMessageId parsedIntent { kind } createdCommunicationIds queuedNodeIds rejectionReason workflowId workflowExecutionId managerSessionId } }"
REPLAY_DOCUMENT :: "mutation($input: ReplayCommunicationInput!) { replayCommunication(input: $input) { sourceCommunicationId workflowExecutionId replayedCommunicationId status } }"
RETRY_DOCUMENT :: "mutation($input: RetryCommunicationDeliveryInput!) { retryCommunicationDelivery(input: $input) { communicationId activeDeliveryAttemptId status } }"

DEFAULT_ERROR_CODE :: "GRAPHQL_ERROR"
DEFAULT_ERROR_MESSAGE :: "GraphQL request failed"
SESSION_MISSING :: "SESSION_NOT_FOUND:Session not found"

// Largest --message-file, --actions or --attachments input.
INPUT_BYTES :: 8192

// Valid UTF-8 without control characters. No accepted input holds any.
text_safe :: proc(s: string) -> bool {
	if !utf8.valid_string(s) { return false }
	for r in s {
		if r < 0x20 || (r >= 0x7f && r < 0xa0) { return false }
	}
	return true
}

Array_Input :: enum u8 {
	Absent, // JSON null
	Empty, // an explicit empty array
	Unsupported, // valid JSON that the resolver does not support
	Malformed,
}

classify_array :: proc(content: string) -> Array_Input {
	trimmed := strings.trim_space(content)
	if trimmed == "null" { return .Absent }
	if !json.is_valid(transmute([]u8)trimmed) { return .Malformed }
	if len(trimmed) >= 2 && trimmed[0] == '[' && trimmed[len(trimmed) - 1] == ']' && strings.trim_space(trimmed[1:len(trimmed) - 1]) == "" {
		return .Empty
	}
	return .Unsupported
}

// Values read by the host that replace or accompany argv.
Inputs :: struct {
	message:     string, // the inline or file message of a send
	actions:     bool, // an explicit empty array
	attachments: bool,
}

@(private)
Body :: struct($V: typeid) {
	query:     string,
	variables: V,
}

@(private)
Session_Variables :: struct {
	id: string,
}

@(private)
Send_Input :: struct {
	workflowId:          string,
	workflowExecutionId: string,
	message:             string,
	actions:             Maybe([]string),
	attachments:         Maybe([]string),
	idempotencyKey:      Maybe(string),
	managerSessionId:    Maybe(string),
	managerNodeExecId:   Maybe(string),
}

@(private)
Requeue_Input :: struct {
	workflowId:          string,
	workflowExecutionId: string,
	communicationId:     string,
	reason:              Maybe(string),
	idempotencyKey:      Maybe(string),
	managerSessionId:    Maybe(string),
}

@(private)
Variables :: struct($T: typeid) {
	input: T,
}

@(private)
optional_value :: proc(c: Command, o: Option) -> Maybe(string) {
	value, present := option(c, o)
	if !present { return nil }
	return value
}

// Every text of a run command that reaches the request.
inputs_safe :: proc(c: Command, inputs: Inputs) -> bool {
	for o in Option {
		if o in c.present && o != .Store && o != .Message_File && o != .Actions && o != .Attachments && !text_safe(c.values[o]) {
			return false
		}
	}
	return text_safe(c.target) && text_safe(inputs.message)
}

// The request body of one Run command. The result is owned by allocator.
encode :: proc(c: Command, inputs: Inputs, allocator: mem.Allocator) -> (body: []u8, ok: bool) {
	err: json.Marshal_Error
	switch c.action {
	case .Session:
		body, err = json.marshal(Body(Session_Variables){SESSION_DOCUMENT, {target_of(c)}}, allocator = allocator)
	case .Send:
		input := Send_Input {
			workflowId          = c.values[.Workflow],
			workflowExecutionId = c.values[.Execution],
			message             = inputs.message,
			idempotencyKey      = optional_value(c, .Idempotency_Key),
			managerSessionId    = optional_value(c, .Manager_Session_Id),
			managerNodeExecId   = optional_value(c, .Manager_Node_Exec_Id),
		}
		if inputs.actions { input.actions = []string{} }
		if inputs.attachments { input.attachments = []string{} }
		body, err = json.marshal(Body(Variables(Send_Input)){SEND_DOCUMENT, {input}}, allocator = allocator)
	case .Replay, .Retry:
		input := Requeue_Input {
			workflowId          = c.values[.Workflow],
			workflowExecutionId = c.values[.Execution],
			communicationId     = target_of(c),
			reason              = optional_value(c, .Reason),
			idempotencyKey      = optional_value(c, .Idempotency_Key),
			managerSessionId    = optional_value(c, .Manager_Session_Id),
		}
		document := REPLAY_DOCUMENT if c.action == .Replay else RETRY_DOCUMENT
		body, err = json.marshal(Body(Variables(Requeue_Input)){document, {input}}, allocator = allocator)
	}
	return body, err == nil
}

@(private)
Missing :: struct {
	command:  string,
	error:    string,
	exitCode: int,
	scope:    string,
}

// The historical sorted object for a command given without any argument.
missing_target :: proc(c: Command, allocator: mem.Allocator) -> (string, bool) {
	wanted := "a persisted session id" if c.action == .Send else "a target"
	message := strings.concatenate({"graphql ", c.word, " requires ", wanted}, allocator)
	body, err := json.marshal(Missing{c.word, message, 1, "graphql"}, allocator = allocator)
	return string(body), err == nil
}

root_of :: proc(action: Action) -> string {
	switch action {
	case .Session: return mg.SESSION_ROOT
	case .Send: return mg.SEND_ROOT
	case .Replay: return mg.REPLAY_ROOT
	case .Retry: return mg.RETRY_ROOT
	}
	return ""
}

@(private)
skip_space :: proc(s: string, at: int) -> int {
	i := at
	for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n') { i += 1 }
	return i
}

@(private)
skip_string :: proc(s: string, at: int) -> int {
	for i := at + 1; i < len(s); i += 1 {
		if s[i] == '\\' {
			i += 1
		} else if s[i] == '"' {
			return i + 1
		}
	}
	return len(s)
}

@(private)
skip_value :: proc(s: string, at: int) -> int {
	depth := 0
	i := at
	for i < len(s) {
		switch s[i] {
		case '"':
			i = skip_string(s, i)
			if depth == 0 { return i }
			continue
		case '{', '[':
			depth += 1
		case '}', ']':
			if depth == 0 { return i }
			depth -= 1
			if depth == 0 { return i + 1 }
		case ',', ' ', '\t', '\r', '\n':
			if depth == 0 { return i }
		}
		i += 1
	}
	return i
}

// Walk the members of one validated object. Start with at zero.
next_member :: proc(object: string, at: ^int) -> (key, value: string, ok: bool) {
	i := at^
	if i == 0 {
		i = skip_space(object, 0)
		if i >= len(object) || object[i] != '{' { return }
		i += 1
	}
	i = skip_space(object, i)
	if i < len(object) && object[i] == ',' { i = skip_space(object, i + 1) }
	if i >= len(object) || object[i] != '"' { return }
	end := skip_string(object, i)
	if end - i < 2 { return }
	key = object[i + 1:end - 1]
	i = skip_space(object, end)
	if i >= len(object) || object[i] != ':' { return }
	i = skip_space(object, i + 1)
	end = skip_value(object, i)
	value = object[i:end]
	at^ = end
	return key, value, true
}

member :: proc(object, name: string) -> (string, bool) {
	at := 0
	for {
		key, value, more := next_member(object, &at)
		if !more { return "", false }
		if key == name { return value, true }
	}
}

@(private)
Error_Envelope :: struct {
	errors: []struct {
		message:    string,
		extensions: struct {
			code: string,
		},
	},
}

// selected borrows body. A nonempty failure is the whole stderr line and then
// selected is empty, so partial data is never success. failure is owned by
// allocator or static.
decode :: proc(body: []u8, action: Action, allocator: mem.Allocator) -> (selected, failure: string) {
	generic := DEFAULT_ERROR_CODE + ":" + DEFAULT_ERROR_MESSAGE
	if !json.is_valid(body) { return "", generic }
	envelope: Error_Envelope
	if json.unmarshal(body, &envelope, allocator = allocator) != nil { return "", generic }
	if len(envelope.errors) > 0 {
		first := envelope.errors[0]
		code := first.extensions.code if first.extensions.code != "" else DEFAULT_ERROR_CODE
		message := first.message if first.message != "" else DEFAULT_ERROR_MESSAGE
		return "", strings.concatenate({code, ":", message}, allocator)
	}
	data, has_data := member(string(body), "data")
	if !has_data { return "", generic }
	value, found := member(data, root_of(action))
	if !found { return "", generic }
	if value == "null" { return "", SESSION_MISSING if action == .Session else generic }
	return value, ""
}

// The printed form of the selected field. Text prints one top-level member per
// line with its JSON value.
render :: proc(selected: string, text: bool, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	if text && strings.has_prefix(selected, "{") {
		at := 0
		for {
			key, value, more := next_member(selected, &at)
			if !more { break }
			strings.write_string(&b, key)
			strings.write_string(&b, ": ")
			strings.write_string(&b, value)
			strings.write_byte(&b, '\n')
		}
	} else {
		strings.write_string(&b, selected)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}
