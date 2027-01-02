#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import cfg "../../configtoml"
import fp "../../flowplan"
import rh "../../runhost"
import sg "../../stepgrant"
import media "../../mediacustody"
import speech "../../speechstep"
import tool "../../mediatool"

@(private)
Media_CLI :: struct {
	exchange: speech.Exchange,
	exchange_ctx: rawptr,
	tools: Media_Tool_Port,
}

@(private)
Media_Selection :: struct {
	config: rh.Media_Config,
	transcription, synthesis: cfg.Media_Speech_Profile,
	admission: tool.Admission,
	tool_identity: [32]u8,
	local: tool.Apple_Local_Binding,
}

@(private)
media_process_main :: proc(verb: string, tail: []string, completed: ^bool = nil) -> int {
	// lifetime: the CLI composition outlives all physically joined workers.
	adapter := media_native_cli()
	return rh.media_main(verb, tail, media_cli_adapter(&adapter), completed)
}

@(private)
media_native_cli :: proc() -> Media_CLI {
	return {exchange = speech.native_exchange, tools = {native_observe = tool.apple_local_observe, run = tool.apple_local_run}}
}

@(private)
media_cli_adapter :: proc(ctx: ^Media_CLI) -> rh.Media_Adapter {
	adapter := rh.Media_Adapter{version = rh.MEDIA_ADAPTER_VERSION, ctx = ctx, resolve = media_cli_resolve,
	                            run = media_cli_work, stop = media_cli_stop}
	if ctx.tools.native_observe != nil {adapter.renew = media_cli_renew}
	return adapter
}

@(private)
media_cli_resolve :: proc(ctx: rawptr, selector: string, scratch: mem.Allocator) -> (rh.Media_Config, bool) {
	if ctx == nil {return {}, false}
	selected, outcome := media_cli_config((^Media_CLI)(ctx), selector, scratch)
	return selected.config, outcome == .Ok
}

@(private)
media_cli_renew :: proc(ctx: rawptr, selector: string, expected: [32]u8, scratch: mem.Allocator) -> bool {
	if ctx == nil || expected == {} {return false}
	selected, outcome := media_cli_config((^Media_CLI)(ctx), selector, scratch, identity_only = true)
	return outcome == .Ok && selected.config.identity == expected
}

@(private)
media_cli_config :: proc(cli: ^Media_CLI, selector: string, a: mem.Allocator,
                         work: ^rh.Media_Work = nil, identity_only := false) -> (Media_Selection, rh.Media_Outcome) {
	home, found := os.lookup_env_alloc("HOME", a)
	if !found || home == "" {return {}, .Refused}
	xdg, _ := os.lookup_env_alloc("XDG_CONFIG_HOME", a)
	location, located := cfg.resolve_config_path(xdg, home, a)
	if located != .None {return {}, .Refused}
	document := cfg.admit_config(location, home, a)
	if document.state != .Valid {return {}, .Refused}
	grant, selected := cfg.media_grant(document.root, selector)
	if !selected {return {}, .Refused}
	out: Media_Selection
	config := &out.config
	config.workflow, config.source = grant.workflow, grant.source
	for name in grant.operations[:grant.n_operations] {
		switch fp.parse_media_op(name) {
		case .Invalid: return {}, .Refused
		case .Video_Frames: config.operations += {.Video_Frames}
		case .Audio_Segments: config.operations += {.Audio_Segments}
		case .Speech_To_Text: config.operations += {.Speech_To_Text}
		case .Text_To_Speech: config.operations += {.Text_To_Speech}
		}
	}
	if config.operations & {.Video_Frames, .Audio_Segments} != {} {
		chosen, identity, binding, outcome := media_cli_tool_config(cli.tools, document.root, home, a, work, identity_only)
		if outcome != .Ok {return {}, outcome}
		out.admission, out.tool_identity, out.local = chosen, identity, binding
	}
	if (.Speech_To_Text in config.operations) != (grant.transcription != "") ||
	   (.Text_To_Speech in config.operations) != (grant.synthesis != "") {return {}, .Refused}
	if grant.transcription != "" {
		row, ok := cfg.media_speech_profile(document.root, grant.transcription, "transcription")
		if !ok || !speech.valid_profile(media_speech_profile(row)) {return {}, .Refused}
		out.transcription = row
	}
	if grant.synthesis != "" {
		row, ok := cfg.media_speech_profile(document.root, grant.synthesis, "synthesis")
		if !ok || !speech.valid_profile(media_speech_profile(row)) {return {}, .Refused}
		out.synthesis = row
		config.speech_selector = row.name
	}
	input_dir, alloc := strings.concatenate({home, "/.config/noko/media-inputs"}, a)
	if alloc != nil {return {}, .Refused}
	config.input_dir = input_dir
	for row, i in grant.inputs[:grant.n_inputs] {
		role := media.Role.Audio if row.role == "audio" else .Video
		config.rows[i] = {{row.node, role, row.index, row.size, row.digest}, row.leaf}
	}
	config.n_rows = grant.n_inputs
	for i in 1 ..< config.n_rows {
		j := i
		for j > 0 {
			prior, current := config.rows[j - 1].input, config.rows[j].input
			if current.node > prior.node || current.node == prior.node && current.index >= prior.index {break}
			config.rows[j - 1], config.rows[j] = config.rows[j], config.rows[j - 1]
			j -= 1
		}
	}
	config.identity = media_cli_identity(&out)
	return out, .Ok if config.identity != {} else .Refused
}

@(private)
media_hash_number :: proc(hash: ^sha2.Context_256, value: u64) {
	bytes: [8]u8
	for i in 0 ..< len(bytes) {bytes[i] = u8(value >> (uint(i) * 8))}
	sha2.update(hash, bytes[:])
}

@(private)
media_hash_field :: proc(hash: ^sha2.Context_256, value: string) {
	media_hash_number(hash, u64(len(value)))
	sha2.update(hash, transmute([]u8)value)
}

@(private)
media_cli_identity :: proc(selection: ^Media_Selection) -> [32]u8 {
	config := &selection.config
	hash: sha2.Context_256
	sha2.init_256(&hash)
	media_hash_field(&hash, "noko-media-cli-1")
	media_hash_field(&hash, config.workflow)
	media_hash_field(&hash, config.input_dir)
	sha2.update(&hash, config.source[:])
	encoded, valid := sg.media_bits(config.operations)
	if !valid {return {}}
	sha2.update(&hash, encoded[:])
	sha2.update(&hash, selection.tool_identity[:])
	media_hash_number(&hash, u64(config.n_rows))
	for &row in config.rows[:config.n_rows] {
		media_hash_field(&hash, row.input.node)
		media_hash_number(&hash, u64(row.input.role))
		media_hash_number(&hash, u64(row.input.index))
		media_hash_number(&hash, u64(row.input.size))
		media_hash_field(&hash, row.leaf)
		sha2.update(&hash, row.input.digest[:])
	}
	for p in ([2]cfg.Media_Speech_Profile{selection.transcription, selection.synthesis}) {
		for field in ([7]string{p.name, p.direction, p.provider, p.model, p.voice, p.endpoint, p.credential}) {
			media_hash_field(&hash, field)
		}
		media_hash_number(&hash, p.credential_generation)
		media_hash_number(&hash, u64(p.timeout_ms))
		media_hash_number(&hash, u64(p.max_input_bytes))
		media_hash_number(&hash, u64(p.max_output_bytes))
	}
	out: [32]u8
	sha2.final(&hash, out[:])
	return out
}
