// The reusable typed registration of the answerTask mutation
// (docs/migration/noko-graphql-answer-task.md). It owns the public names, the
// input decoding and the payload shape. The host owns authorization, storage and
// delivery and supplies them through one typed callback.
//
// A general server registers the shared output types once. answerTask and
// requestTaskHandover both return TaskHandoverMutationPayload.
package answergraphql

import "core:mem"
import gql "../../vendor/odin-graphql/graphql"

ROOT_FIELD :: "answerTask"
JSON_OBJECT_TYPE :: "JSONObject"
INPUT_TYPE :: "AnswerTaskInput"
PAYLOAD_TYPE :: "TaskHandoverMutationPayload"
ERROR_TYPE :: "TaskHandoverGraphQLError"
INPUT_ARGUMENT :: "input"
ANSWER_MEMBER :: "answer"
STATE_SCHEDULED :: "scheduled"
DECISION_ANSWER :: "answer"

// Keep this storage at a stable address while a mounted server uses it.
Storage :: struct {
	error_fields:   [2]gql.Field_Def,
	payload_fields: [5]gql.Field_Def,
	input_fields:   [4]gql.Input_Field,
	args:           [1]gql.Input_Field,
}

// TaskHandoverGraphQLError and TaskHandoverMutationPayload.
shared_types :: proc(s: ^Storage) -> [2]gql.Type_Def {
	s.error_fields = {{name = "code", type = gql.ty_nn("String")}, {name = "message", type = gql.ty_nn("String")}}
	s.payload_fields = {
		{name = "taskId", type = gql.ty("String")},
		{name = "taskState", type = gql.ty("String")},
		{name = "decisionKind", type = gql.ty("String")},
		{name = "requestId", type = gql.ty("String")},
		{name = "errors", type = gql.ty_nn_list_nn_items(ERROR_TYPE)},
	}
	return {
		{name = ERROR_TYPE, kind = .Object, fields = s.error_fields[:]},
		{name = PAYLOAD_TYPE, kind = .Object, fields = s.payload_fields[:]},
	}
}

// JSONObject and AnswerTaskInput.
input_types :: proc(s: ^Storage) -> [2]gql.Type_Def {
	s.input_fields = {
		{name = "taskId", type = gql.ty_nn("String")},
		{name = "questionId", type = gql.ty_nn("String")},
		{name = ANSWER_MEMBER, type = gql.ty_nn(JSON_OBJECT_TYPE)},
		{name = "principal", type = gql.ty("String")},
	}
	return {
		{name = JSON_OBJECT_TYPE, kind = .JSON_Object},
		{name = INPUT_TYPE, kind = .Input_Object, inputs = s.input_fields[:]},
	}
}

root :: proc(s: ^Storage, resolve_proc: gql.Resolve_Proc) -> gql.Root {
	s.args = {{name = INPUT_ARGUMENT, type = gql.ty_nn(INPUT_TYPE)}}
	return {name = ROOT_FIELD, args = s.args[:], result = gql.ty_nn(PAYLOAD_TYPE), resolve = resolve_proc}
}

// Strings and the answer object are borrowed for the callback only.
Input :: struct {
	task_id, question_id, principal: string,
	has_principal:                   bool,
	answer:                          gql.Value,
}

// An empty code is success. Every text must outlive the response encoding.
Payload :: struct {
	task_id, code, message: string,
}

Answer_Proc :: #type proc(ctx: rawptr, input: Input) -> Payload

decode :: proc(args: gql.Value) -> (input: Input, ok: bool) {
	object, has := gql.value_get(args, INPUT_ARGUMENT)
	if !has || object.kind != .Object {return {}, false}
	task, has_task := gql.value_get(object, "taskId")
	question, has_question := gql.value_get(object, "questionId")
	answer, has_answer := gql.value_get(object, ANSWER_MEMBER)
	if !has_task || !has_question || !has_answer || task.kind != .String || question.kind != .String {return {}, false}
	input = {task_id = task.s, question_id = question.s, answer = answer}
	if principal, supplied := gql.value_get(object, "principal"); supplied && principal.kind != .Null && principal.kind != .Absent {
		if principal.kind != .String {return {}, false}
		input.principal, input.has_principal = principal.s, true
	}
	return input, true
}

// The publish question takes exactly {"answer": Boolean}. False is preserved.
publish_answer :: proc(value: gql.Value) -> (answer: bool, ok: bool) {
	if value.kind != .Object || len(value.fields) != 1 {return false, false}
	member := value.fields[0]
	if member.name != ANSWER_MEMBER || member.value.kind != .Bool {return false, false}
	return member.value.b, true
}

// A failure clears all four nullable members and carries one error.
payload_value :: proc(p: Payload, arena: mem.Allocator) -> (gql.Value, bool) {
	success := p.code == ""
	errors, errors_err := make([]gql.Value, 0 if success else 1, arena)
	if errors_err != nil {return {}, false}
	if !success {
		pair, pair_err := make([]gql.Field_Value, 2, arena)
		if pair_err != nil {return {}, false}
		pair[0] = {name = "code", value = gql.v_str(p.code)}
		pair[1] = {name = "message", value = gql.v_str(p.message)}
		errors[0] = gql.v_obj(pair)
	}
	fields, fields_err := make([]gql.Field_Value, 5, arena)
	if fields_err != nil {return {}, false}
	null := gql.v_null()
	fields[0] = {name = "taskId", value = gql.v_str(p.task_id) if success else null}
	fields[1] = {name = "taskState", value = gql.v_str(STATE_SCHEDULED) if success else null}
	fields[2] = {name = "decisionKind", value = gql.v_str(DECISION_ANSWER) if success else null}
	fields[3] = {name = "requestId", value = null}
	fields[4] = {name = "errors", value = gql.v_list(errors)}
	return gql.v_obj(fields), true
}

// The body of a host resolver: decode, call the typed host, project.
resolve :: proc(ctx: rawptr, callback: Answer_Proc, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	input, decoded := decode(args)
	if !decoded || callback == nil {return {}, .Failed}
	value, built := payload_value(callback(ctx, input), arena)
	if !built {return {}, .Failed}
	return value, .None
}
