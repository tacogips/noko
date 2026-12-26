package webeditor

// Text rules of a draft: the request, the instructions for the agent, the one
// document in its answer and the reply.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

DESCRIPTION_MAX :: 16_384
MODEL_MAX :: 256
FENCE :: "```"

// A document byte is at most two bytes in the reply, because document_text_ok
// leaves only '"', '\\', tab, LF and CR to escape.
#assert(2 * DRAFT_MAX + 2 * ISSUE_MAX + 2048 <= REPLY_MAX)

Draft_Field :: enum u8 {
	Source_Id,
	Description,
	Model,
	Expected_Revision,
	Document,
}
Draft_Fields :: bit_set[Draft_Field]

// Release with draft_request_release, also after a refusal.
Draft_Request :: struct {
	present: Draft_Fields,
	values:  [Draft_Field]string, // owned
}

draft_request_release :: proc(r: ^Draft_Request, a: mem.Allocator) {
	for v in r.values {delete(v, a)}
	r^ = {}
}

@(private)
draft_field_of :: proc(key: string) -> (field: Draft_Field, limit: int, ok: bool) {
	switch key {
	case "sourceId": return .Source_Id, ID_MAX, true
	case "description": return .Description, DESCRIPTION_MAX, true
	case "model": return .Model, MODEL_MAX, true
	case "expectedRevision": return .Expected_Revision, REVISION_LEN, true
	case "document": return .Document, DRAFT_MAX, true
	}
	return {}, 0, false
}

// One flat UTF-8 object of nonempty strings, with the rules of decode_request.
// A description or document above its limit is Too_Large.
decode_draft :: proc(body: []u8, allowed, required: Draft_Fields, a: mem.Allocator) -> (r: Draft_Request, status: Status) {
	if !utf8.valid_string(string(body)) {return r, .Invalid}
	c := Cursor{d = body}
	if !eat(&c, '{') {return r, .Invalid}
	for !eat(&c, '}') {
		if r.present != {} && !eat(&c, ',') {return r, .Invalid}
		key: [32]u8
		n, read := read_string(&c, key[:])
		if !read || n > len(key) {return r, .Invalid}
		field, limit, known := draft_field_of(string(key[:n]))
		if !known || field not_in allowed || field in r.present || !eat(&c, ':') {return r, .Invalid}
		start := c.i
		size, sized := read_string(&c, nil)
		if !sized || size == 0 {return r, .Invalid}
		if size > limit {return r, .Too_Large if field == .Description || field == .Document else .Invalid}
		value, err := make([]u8, size, a)
		if err != nil {return r, .Unavailable}
		c.i = start
		_, _ = read_string(&c, value)
		r.values[field] = string(value)
		r.present += {field}
		if field == .Source_Id && !draft_source_ok(r.values[field]) {return r, .Invalid}
	}
	space(&c)
	if c.i != len(c.d) || r.present & required != required {return r, .Invalid}
	return r, .Ok
}

// The source ID of a draft. The compiler needs an ASCII letter or digit first
// (flowgraph.valid_id), so no agent turn starts for a name it would refuse.
draft_source_ok :: proc(s: string) -> bool {
	return public_id(s) && s[0] != '_' && s[0] != '-'
}

// UTF-8 whose only control characters are tab, LF and CR.
document_text_ok :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] < 0x20 && s[i] != '\t' && s[i] != '\n' && s[i] != '\r' {return false}
	}
	return utf8.valid_string(s)
}

model_text_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > MODEL_MAX || s[0] == '-' {return false}
	for i in 0 ..< len(s) {
		if s[i] <= ' ' || s[i] > '~' {return false}
	}
	return true
}

// The one document of an answer: the whole trimmed answer when it starts with
// '{', otherwise the only fenced block when its content starts with '{'.
// Borrows answer.
extract_document :: proc(answer: string) -> (document: string, ok: bool) {
	whole := strings.trim_space(answer)
	if strings.has_prefix(whole, "{") {return whole, true}
	fences, start, end := 0, 0, 0
	at := 0
	for at < len(whole) {
		stop := strings.index_byte(whole[at:], '\n')
		next := len(whole) if stop < 0 else at + stop + 1
		if strings.has_prefix(strings.trim_space(whole[at:next]), FENCE) {
			fences += 1
			if fences == 1 {start = next}
			if fences == 2 {end = at}
		}
		at = next
	}
	if fences != 2 {return "", false}
	document = strings.trim_space(whole[start:end])
	return document, strings.has_prefix(document, "{")
}

@(private)
escaped :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	from := 0
	for i in 0 ..< len(s) {
		out: string
		switch s[i] {
		case '"': out = `\"`
		case '\\': out = `\\`
		case '\n': out = `\n`
		case '\r': out = `\r`
		case '\t': out = `\t`
		case: continue
		}
		strings.write_string(b, s[from:i])
		strings.write_string(b, out)
		from = i + 1
	}
	strings.write_string(b, s[from:])
	strings.write_byte(b, '"')
}

draft_body :: proc(b: ^strings.Builder, d: ^Draft) {
	optional :: proc(b: ^strings.Builder, key, value: string, present: bool) {
		strings.write_string(b, key)
		if present {escaped(b, value)} else {strings.write_string(b, "null")}
	}
	kept := d.state == .Ready || d.state == .Rejected || d.state == .Saved
	optional(b, `{"draftId":`, string(d.id[:]), true)
	optional(b, `,"sourceId":`, text(&d.source), true)
	optional(b, `,"state":`, draft_state_text(d.state), true)
	optional(b, `,"revision":`, string(d.revision[:]), kept)
	optional(b, `,"document":`, string(d.document), kept)
	optional(b, `,"issue":`, string(d.issue.buf[:d.issue.n]), d.state == .Rejected)
	optional(b, `,"reason":`, d.reason, d.state == .Failed)
	strings.write_string(b, `,"editable":`)
	strings.write_string(b, "true}" if kept && d.editable else "false}")
}

DRAFT_EXAMPLE :: `{"format":"noko-local-v1","id":"example","entryStepId":"start","nodes":[{"id":"task","kind":"literal","text":"Summarize the README in three sentences."},{"id":"worker","kind":"agent"}],"steps":[{"id":"start","nodeId":"task"},{"id":"work","nodeId":"worker"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

@(private)
PROMPT_RULES :: `Write one workflow definition for the description at the end.

Answer with the JSON document only. Do not run it, and do not create or change files.

Format:
- The root object has exactly these members: "format", "id", "entryStepId", "nodes", "steps", "transitions". "format" is "noko-local-v1".
- A node has "id" and "kind". Kind "literal" outputs its fixed "text" and is the only kind with "text". Kind "pass" outputs its input. Kind "fail" ends the run as failed. Kind "agent" gives its input to an AI agent as the instruction and outputs the answer. It may have "agentSandbox": "read-only", "workspace-write" or "danger-full-access".
- A step has "id" and "nodeId". Every node is used by a step.
- A transition has "fromStepId" and "target". The usual target is {"kind":"local","toStepId":"STEP"}. The output of a step is the input of the next one. A step without a transition ends the run.
- A branch is exactly two transitions from one step to different steps. One target also has "equals":"TEXT", compared with the whole output. The other also has "otherwise":true.
- A fanout target is {"kind":"fanout","targetStepId":"WORKER","joinStepId":"JOIN","fanoutDecl":{"items":["TEXT"],"concurrency":1}}. It has 1 to 8 items and concurrency 1 or 2, not above the number of items. Each item is the input of one run of the worker step. The worker step has no transition. The join step is a pass or agent step.
- The entry step uses a literal or fail node. A fail step has no transition. There are no loops, and every step can be reached.
- Ids are 1 to 64 letters, digits, "_" or "-", and begin with a letter or a digit. Texts are 1 to 4096 bytes. There are at most 128 nodes, 128 steps and 256 transitions.
- Use no other member.

Example:
`

// The whole instruction for one turn, owned by the caller. source is a public
// ID and description passed document_text_ok.
draft_prompt :: proc(source, description: string, a: mem.Allocator) -> (string, bool) {
	out, err := strings.concatenate(
		{PROMPT_RULES, DRAFT_EXAMPLE, "\n\nThe \"id\" of this workflow is \"", source, "\".\n\nDescription:\n", description, "\n"},
		a,
	)
	return out, err == nil
}
