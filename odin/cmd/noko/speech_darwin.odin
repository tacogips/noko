#+build darwin
package main

import "core:mem"
import "core:os"
import "core:time"
import cfg "../../configtoml"
import rh "../../runhost"
import secret "../../connectors/secret"
import transport "../../connectors/transport"
import speech "../../speechstep"

#assert(size_of(transport.Cancel) <= size_of(rh.Media_Cancel))
#assert(align_of(transport.Cancel) <= align_of(rh.Media_Cancel))

@(private)
media_speech_profile :: proc(row: cfg.Media_Speech_Profile) -> speech.Profile {
	return {
		direction = .Transcribe if row.direction == "transcription" else .Synthesize,
		model = row.model, voice = row.voice, max_input = row.max_input_bytes, max_output = row.max_output_bytes,
		timeout = time.Duration(row.timeout_ms) * time.Millisecond,
	}
}

@(private)
media_cli_stop :: proc(ctx: rawptr, cancel: ^rh.Media_Cancel) {
	transport.cancel((^transport.Cancel)(cancel))
}

@(private)
media_cli_work :: proc(ctx: rawptr, work: ^rh.Media_Work, out: []u8, a: mem.Allocator) -> (int, rh.Media_Outcome) {
	if ctx == nil || work == nil || work.live == nil || !work.live(work.ctx) {return 0, .Stopped}
	adapter := (^Media_CLI)(ctx)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	selection, outcome := media_cli_config(adapter, work.selector, mem.dynamic_arena_allocator(&arena), work)
	if outcome != .Ok {return 0, outcome}
	if selection.config.identity != work.config_identity {return 0, .Refused}
	profile: cfg.Media_Speech_Profile
	format: speech.Audio_Format
	text: string
	#partial switch work.view.op {
	case .Video_Frames, .Audio_Segments:
		return 0, media_cli_tool_run(adapter.tools, selection.admission, &selection.local, work, a)
	case .Speech_To_Text:
		profile = selection.transcription
		format = speech.input_audio_format(work.input)
		if format == .Invalid {return 0, .Refused}
	case .Text_To_Speech:
		profile = selection.synthesis
		text = work.view.text
	case:
		return 0, .Refused
	}
	if profile.credential == "" || !work.live(work.ctx) {return 0, .Refused}
	// A credential reference names an environment entry. Its value is
	// acquired here, bounded, and retained only through the HTTP exchange.
	value, found := os.lookup_env_alloc(profile.credential, a)
	defer if len(value) != 0 {
		mem.zero_explicit(raw_data(value), len(value))
		delete(value, a)
	}
	if !found || len(value) == 0 || len(value) > secret.MAX_BYTES || !secret.visible(value) {return 0, .Refused}
	token, token_ok := secret.make_secret(value, a)
	if !token_ok {return 0, .Failed}
	defer secret.destroy(&token)
	rights := speech.Authority{ctx = work.ctx, live = work.live, deadline = work.deadline, cancel = (^transport.Cancel)(work.cancel)}
	n, audio, result := speech.dispatch(media_speech_profile(profile), format, work.input, text, token, rights, out, a, adapter.exchange, adapter.exchange_ctx)
	defer if audio != nil {mem.zero_slice(audio); delete(audio, a)}
	switch result {
	case .Refused: return 0, .Refused
	case .Failed: return 0, .Failed
	case .Stopped: return 0, .Stopped
	case .Ok:
		if audio != nil && (work.emit == nil || !work.emit(work.ctx, .Speech, 0, 0, audio)) {return 0, .Failed}
		return n, .Ok
	}
	return 0, .Refused
}
