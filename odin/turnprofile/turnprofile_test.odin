package turnprofile

import "core:testing"

@(test)
profile_ids_are_exact :: proc(t: ^testing.T) {
	ids := [5]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}
	for id in ids {
		p := profile_of(id)
		testing.expect(t, p != .None)
		testing.expect(t, len(base_of(p)) > 8)
		testing.expect(t, base_of(p)[:8] == "https://")
	}
	for bad in ([]string{"", "OpenAI", "openai ", "cursor", "codex", "cursor-acp", "claude"}) {
		testing.expect(t, profile_of(bad) == .None)
		testing.expect(t, base_of(profile_of(bad)) == "")
	}
}

@(test)
model_grammar :: proc(t: ^testing.T) {
	testing.expect(t, model_valid(.OpenAi, "gpt-4.1_mini"))
	testing.expect(t, model_valid(.OpenRouter, "vendor/model-1.2"))
	testing.expect(t, !model_valid(.OpenAi, "vendor/model"))
	testing.expect(t, !model_valid(.OpenRouter, "/model"))
	testing.expect(t, !model_valid(.OpenRouter, "vendor/"))
	testing.expect(t, !model_valid(.OpenRouter, "a//b"))
	testing.expect(t, !model_valid(.OpenRouter, "a/../b"))
	testing.expect(t, !model_valid(.OpenRouter, "a/./b"))
	testing.expect(t, !model_valid(.Gemini, ""))
	testing.expect(t, !model_valid(.Gemini, "m:1"))
	testing.expect(t, !model_valid(.Gemini, "m 1"))
	testing.expect(t, !model_valid(.None, "m"))
	long: [129]u8
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	testing.expect(t, model_valid(.Anthropic, string(long[:128])))
	testing.expect(t, !model_valid(.Anthropic, string(long[:])))
}

@(test)
http_limits_need_double_stream_and_host_ceiling :: proc(t: ^testing.T) {
	ok := Limits{1000, 8192, 4096, 10}
	testing.expect(t, http_limits_valid(ok))
	// Result 65536 with stream 65536 is generically valid but not for HTTP.
	big := Limits{1000, 65536, 65536, 10}
	testing.expect(t, limits_valid(big))
	testing.expect(t, !http_limits_valid(big))
	// Result 4097 exceeds the host text ceiling even with room in the stream.
	over := Limits{1000, 1048576, 4097, 10}
	testing.expect(t, limits_valid(over))
	testing.expect(t, !http_limits_valid(over))
	// Stream one byte short of twice the result.
	short := Limits{1000, 8191, 4096, 10}
	testing.expect(t, !http_limits_valid(short))
	// Generic bounds still apply.
	testing.expect(t, !http_limits_valid(Limits{0, 8192, 4096, 10}))
	testing.expect(t, !http_limits_valid(Limits{300001, 8192, 4096, 10}))
	testing.expect(t, !http_limits_valid(Limits{1000, 8192, 4096, 0}))
	testing.expect(t, !http_limits_valid(Limits{1000, 8192, 4096, 4097}))
	testing.expect(t, !http_limits_valid(Limits{1000, 8192, 0, 10}))
	testing.expect(t, !http_limits_valid(Limits{1000, 1048577, 4096, 10}))
}

@(test)
within_checks_every_field :: proc(t: ^testing.T) {
	c := Limits{1000, 8192, 4096, 10}
	testing.expect(t, within(c, c))
	testing.expect(t, !within(Limits{1001, 8192, 4096, 10}, c))
	testing.expect(t, !within(Limits{1000, 8193, 4096, 10}, c))
	testing.expect(t, !within(Limits{1000, 8192, 4097, 10}, c))
	testing.expect(t, !within(Limits{1000, 8192, 4096, 11}, c))
}

@(test)
deadline_is_the_earlier_value :: proc(t: ^testing.T) {
	ms, ok := deadline_clamp(5000, 2000)
	testing.expect(t, ok && ms == 2000)
	ms, ok = deadline_clamp(2000, 5000)
	testing.expect(t, ok && ms == 2000)
	ms, ok = deadline_clamp(2000, 2000)
	testing.expect(t, ok && ms == 2000)
	_, ok = deadline_clamp(2000, 0)
	testing.expect(t, !ok)
	_, ok = deadline_clamp(0, 2000)
	testing.expect(t, !ok)
	ms, ok = deadline_clamp(max(u64), max(u64) - 1)
	testing.expect(t, ok && ms == max(u64) - 1)
}

@(test)
prompt_shape :: proc(t: ^testing.T) {
	testing.expect(t, prompt_shape_valid("hello"))
	testing.expect(t, !prompt_shape_valid(""))
	testing.expect(t, !prompt_shape_valid(" \t\n\r"))
	testing.expect(t, !prompt_shape_valid("a\x00b"))
	buf: [MAX_PROMPT_BYTES + 1]u8
	for i in 0 ..< len(buf) {
		buf[i] = 'x'
	}
	testing.expect(t, prompt_shape_valid(string(buf[:MAX_PROMPT_BYTES])))
	testing.expect(t, !prompt_shape_valid(string(buf[:])))
}

@(test)
model_rejects_bytes_outside_grammar :: proc(t: ^testing.T) {
	testing.expect(t, !model_valid(.OpenAi, "m\x00"))
	testing.expect(t, !model_valid(.OpenAi, "m\n"))
	testing.expect(t, !model_valid(.OpenAi, "m\xc3\xa9"))
	testing.expect(t, !model_valid(.OpenRouter, "a/b c"))
	testing.expect(t, !model_valid(.OpenRouter, "a\\b"))
	testing.expect(t, !model_valid(.Cursor_Api, "a/b"))
	testing.expect(t, !model_valid(.Gemini, "a/b"))
	testing.expect(t, !model_valid(.Anthropic, "a/b"))
	testing.expect(t, model_valid(.OpenRouter, "a/b/c"))
	testing.expect(t, model_valid(.Cursor_Api, ".hidden"))
	testing.expect(t, !model_valid(.OpenAi, "."))
	testing.expect(t, !model_valid(.OpenAi, ".."))
	slashes: [129]u8
	for i in 0 ..< len(slashes) {
		slashes[i] = '/'
	}
	testing.expect(t, !model_valid(.OpenRouter, string(slashes[:])))
}

@(test)
limit_bounds_are_inclusive :: proc(t: ^testing.T) {
	// Stream exactly twice the result is valid for HTTP.
	testing.expect(t, http_limits_valid(Limits{1, 8192, 4096, 1}))
	testing.expect(t, http_limits_valid(Limits{300000, 8192, 4096, 4096}))
	testing.expect(t, http_limits_valid(Limits{1000, 1048576, 4096, 10}))
	testing.expect(t, http_limits_valid(Limits{1000, 2, 1, 10}))
	// Result at the generic maximum fails only the HTTP rule.
	testing.expect(t, limits_valid(Limits{1000, 1048576, 65536, 10}))
	testing.expect(t, !http_limits_valid(Limits{1000, 1048576, 65536, 10}))
	// Result above stream is generically invalid.
	testing.expect(t, !limits_valid(Limits{1000, 100, 101, 10}))
	testing.expect(t, !limits_valid(Limits{1000, 1048576, 65537, 10}))
	testing.expect(t, !limits_valid(Limits{1000, 0, 0, 10}))
	testing.expect(t, !http_limits_valid(Limits{1000, 100, 101, 10}))
}

@(test)
deadline_clamp_never_exceeds_either_input :: proc(t: ^testing.T) {
	ms, ok := deadline_clamp(1, 1)
	testing.expect(t, ok && ms == 1)
	ms, ok = deadline_clamp(300000, 1)
	testing.expect(t, ok && ms == 1)
	ms, ok = deadline_clamp(1, 300000)
	testing.expect(t, ok && ms == 1)
	ms, ok = deadline_clamp(0, 0)
	testing.expect(t, !ok && ms == 0)
	ms, ok = deadline_clamp(0, 5)
	testing.expect(t, !ok && ms == 0)
	ms, ok = deadline_clamp(5, 0)
	testing.expect(t, !ok && ms == 0)
}

@(test)
prompt_blank_set_and_boundaries :: proc(t: ^testing.T) {
	testing.expect(t, !prompt_shape_valid("\x0b\x0c"))
	testing.expect(t, !prompt_shape_valid("   \n\n\t"))
	testing.expect(t, prompt_shape_valid(" a "))
	testing.expect(t, prompt_shape_valid("\xc3\xa9"))
	testing.expect(t, !prompt_shape_valid("\x00"))
	testing.expect(t, !prompt_shape_valid("a\x00"))
	buf: [MAX_PROMPT_BYTES]u8
	for i in 0 ..< len(buf) {
		buf[i] = 'x'
	}
	testing.expect(t, prompt_shape_valid(string(buf[:])))
	buf[MAX_PROMPT_BYTES - 1] = 0
	testing.expect(t, !prompt_shape_valid(string(buf[:])))
}

@(test)
within_is_not_symmetric :: proc(t: ^testing.T) {
	small := Limits{10, 20, 10, 1}
	big := Limits{1000, 8192, 4096, 10}
	testing.expect(t, within(small, big))
	testing.expect(t, !within(big, small))
}
