package datastep

import "core:strings"

@(private)
Utterance_Options :: struct {
	text: string,
	required: bool,
	phrases: [16]Utterance_Phrase,
	n_phrases: int,
	intents: ^Value,
}

@(private)
Utterance_Phrase :: struct {original, normalized: string}

@(private)
utterance_options :: proc(w: ^Work, raw: ^Value, partial: bool, state: ^Utterance_Options) -> (r: Reason) {
	control_keys(raw, {"text"}, {"wakePhrases","requireWakePhrase","intents"}, partial) or_return
	if control_open(raw, partial) {return .None}
	text := control_get(raw, "text")
	if !control_null(text) && !control_open(text, partial) {state.text = control_string(text, 0, 8192) or_return}
	required := control_get(raw, "requireWakePhrase")
	state.required = control_bool(required, true, partial) or_return
	phrases := control_get(raw, "wakePhrases")
	if phrases != nil && !control_open(phrases, partial) {
		items := control_array(phrases, 0, 16) or_return
		state.n_phrases = len(items)
		for item, i in items {
			if control_open(item, partial) {continue}
			s := control_string(item, 0, w.limits.value_bytes) or_return
			n := utterance_normalize(w, s, 256) or_return
			if n == "" {return .Config}
			state.phrases[i] = {s, n}
		}
	}
	if state.required && state.n_phrases == 0 && !control_open(phrases, partial) && !control_open(required, partial) {return .Config}
	state.intents = control_get(raw, "intents")
	return .None
}

@(private)
Utterance_Intent :: struct {id: ^Value, matched: bool}

@(private)
utterance_intents :: proc(w: ^Work, raw: ^Value, text: []rune, applicable, partial: bool, intents: ^[64]Utterance_Intent) -> (n: int, r: Reason) {
	if raw == nil || control_open(raw, partial) {return 0, .None}
	items := control_array(raw, 0, 64) or_return
	ids: [64]^Value
	for item, i in items {
		tick(w) or_return
		if control_open(item, partial) {continue}
		control_keys(item, {"id", "patterns"}, nil, partial) or_return
		id, patterns := control_get(item, "id"), control_get(item, "patterns")
		if !control_open(id, partial) {
			s := control_string(id, 1, 64) or_return
			for c in s {
				switch c {
				case 'a'..='z', '0'..='9', '_':
				case: return 0, .Config
				}
			}
			duplicate := control_find_text(w, ids[:i], s) or_return
			if duplicate >= 0 {return 0, .Identity}
			ids[i] = id
		}
		matched := false
		if !control_open(patterns, partial) {
			rows := control_array(patterns, 1, 16) or_return
			for pattern in rows {
				if control_open(pattern, partial) {continue}
				source := control_string(pattern, 1, 8192) or_return
				found := regex_run(w, source, text, applicable && !matched) or_return
				matched |= found
			}
		}
		intents[i] = {id, matched}
	}
	return len(items), .None
}

@(private)
check_utterance_match :: proc(w: ^Work, config: ^Value) -> (r: Reason) {
	options: Utterance_Options
	utterance_options(w, control_get(config, "options"), true, &options) or_return
	intents: [64]Utterance_Intent
	utterance_intents(w, options.intents, nil, false, true, &intents) or_return
	return .None
}

@(private)
op_utterance_match :: proc(w: ^Work, config: ^Value) -> (out: ^Value, r: Reason) {
	options: Utterance_Options
	utterance_options(w, control_get(config, "options"), false, &options) or_return
	boundaries, err := make([dynamic]Utterance_Boundary, 0, len(options.text), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	normal := utterance_normalize(w, options.text, 8192, &boundaries) or_return
	wake := Utterance_Phrase{}
	for phrase in options.phrases[:options.n_phrases] {
		tick_bytes(w, min(len(normal), len(phrase.normalized))) or_return
		if len(phrase.normalized) > len(wake.normalized) && strings.has_prefix(normal, phrase.normalized) {
			wake = phrase
		}
	}
	wake_found := len(wake.normalized) != 0
	proceeds := wake_found || !options.required
	command, normalized_command := "", ""
	if proceeds {
		prefix := len(wake.normalized)
		normalized_command = normal[prefix:]
		start := 0
		if wake_found {
			for boundary in boundaries {
				tick(w) or_return
				if boundary.normalized >= prefix {start = boundary.source; break}
			}
		}
		command = utterance_trim(w, options.text[start:]) or_return
	}
	text, text_err := make([]rune, len(normalized_command), w.a)
	if text_err != nil {return nil, .Out_Of_Memory}
	n := 0
	for c in normalized_command {tick(w) or_return; text[n] = c; n += 1}
	intents: [64]Utterance_Intent
	n_intents := utterance_intents(w, options.intents, text[:n], proceeds, false, &intents) or_return
	conditions: [68]Member
	matched: [64]^Value
	n_matched := 0
	for intent, i in intents[:n_intents] {
		key := control_join_text(w, {"intent_", intent.id.text}) or_return
		conditions[4+i] = {key, mk_bool(w, intent.matched) or_return}
		if intent.matched {matched[n_matched] = intent.id; n_matched += 1}
	}
	found := mk_bool(w, wake_found) or_return
	conditions[0] = {"wake", found}
	conditions[1] = {"no_wake", mk_bool(w, !wake_found) or_return}
	conditions[2] = {"intent", mk_bool(w, n_matched != 0) or_return}
	conditions[3] = {"freeform", mk_bool(w, proceeds && n_matched == 0) or_return}
	wake_phrase := mk_null(w) or_return
	if wake_found {wake_phrase = mk_string(w, wake.original) or_return}
	first := mk_null(w) or_return
	if n_matched > 0 {first = matched[0]}
	utterance := object_of(w, {
		{"text", mk_string(w, options.text) or_return},
		{"normalized", mk_string(w, normal) or_return},
		{"wake", found}, {"wakePhrase", wake_phrase},
		{"command", mk_string(w, command) or_return},
		{"normalizedCommand", mk_string(w, normalized_command) or_return},
		{"intent", first}, {"intents", control_values(w, matched[:n_matched]) or_return},
	}) or_return
	payload: ^Value
	if ctx := control_get(config, "context"); ctx != nil {
		payload = object_of(w, {{"utterance", utterance}, {"context", ctx}}) or_return
	} else {
		payload = object_of(w, {{"utterance", utterance}}) or_return
	}
	return control_envelope(w, payload, conditions[:4+n_intents])
}
