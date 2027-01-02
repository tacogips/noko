#+build darwin
package gmail

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "../transport"

// Read and decode the same envelope as the direct command, with publication
// pinned to an authorized parent and protected by the host's durable claim.
saved_attachment :: proc(env: ^Env, req: Request, parent: posix.FD, leaf: string,
                          admission: transport.Save_Admission, out: ^strings.Builder) -> Status {
	if req.op != .Attachment_Get || req.save == "" || leaf == "" || admission.allowed == nil ||
	   admit(env.ctx, req, transport_present(env)) != .Ok {return .Denied}
	scratch: mem.Dynamic_Arena
	scratch_init(env, &scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
	target, built := attachment_target(req.message, req.id, context.temp_allocator)
	if built != .Ok {return built}
	body, fetched := fetch(env, target, MAX_ENVELOPE, context.temp_allocator)
	if fetched != .Ok {return fetched}
	defer mem.zero_explicit(raw_data(body), len(body))
	data, decoded := decode_envelope(body, -1, context.allocator, MAX_ATTACHMENT)
	if decoded != .Ok {return decoded}
	defer {
		mem.zero_explicit(raw_data(data), len(data))
		delete(data, context.allocator)
	}
	if echo := refuse_echo(env, data); echo != .Ok {return echo}
	switch transport.gmail_action_save_at(parent, leaf, data, admission) {
	case .Failed:
		env.reason = .File_Failed
		return .Storage
	case .Exists:
		env.reason = .File_Exists
		return .Invalid
	case .Unsynced:
		env.reason = .File_Unsynced
		return .Storage
	case .Ok:
	}
	answer: Output
	if !output_init(&answer, answer_allocator(env)) {
		env.reason = .Answer_Lost
		return .Storage
	}
	defer output_destroy(&answer)
	strings.write_string(&answer.text, "{\"ok\":true,\"data\":{\"messageId\":")
	write_json_string(&answer.text, req.message)
	strings.write_string(&answer.text, ",\"id\":")
	write_json_string(&answer.text, req.id)
	strings.write_byte(&answer.text, ',')
	write_count_pair(&answer.text, "size", len(data))
	strings.write_string(&answer.text, ",\"path\":")
	write_json_string(&answer.text, req.save)
	strings.write_string(&answer.text, "}}")
	if !output_commit(&answer, out) {
		env.reason = .Answer_Lost
		return .Storage
	}
	return .Ok
}
