package main

// Offline fake `agy acp` peer for the adapter tests. It speaks just enough ACP
// for Miko's Antigravity profile, reads no credential and never touches the
// network. The scenario is the first line of `agy.mode` in the working
// directory: "<mode> <model>". Observations are appended to files in the working
// directory, which the test then inspects:
//   agy.launched   written on start
//   agy.observed   argc, cwd, HOME, TMP, TMPDIR as the process saw them
//   agy.order      "set_model" then "prompt", in the order they arrived
// Exit codes 90 to 97 mark a violated expectation and fail the scenario.

import "core:c"
import "core:os"
import "core:strings"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	_exit :: proc(code: c.int) -> ! ---
	sleep :: proc(seconds: c.uint) -> c.uint ---
	signal :: proc(sig: c.int, handler: rawptr) -> rawptr ---
	fopen :: proc(path, mode: cstring) -> rawptr ---
	fclose :: proc(file: rawptr) -> c.int ---
	fwrite :: proc(buf: rawptr, size, count: uint, file: rawptr) -> uint ---
	getcwd :: proc(buf: [^]u8, size: uint) -> cstring ---
}

input_buffer: [4096]u8
input_at, input_end: int

note :: proc(path: cstring, text: string) {
	file := fopen(path, "ab")
	if file == nil {
		_exit(90)
	}
	if len(text) > 0 {
		if fwrite(raw_data(text), 1, uint(len(text)), file) != uint(len(text)) {
			_exit(90)
		}
	}
	if fclose(file) != 0 {
		_exit(90)
	}
}

send :: proc(s: string) {
	b := transmute([]u8)s
	total: int = len(b)
	n: int = 0
	for n < total {
		left: int = total - n
		k: int = write(1, &b[n], uint(left))
		if k <= 0 {
			_exit(92)
		}
		n += k
	}
}

next_line :: proc() -> (string, bool) {
	acc := make([dynamic]u8)
	for {
		if input_at == input_end {
			input_end = read(0, &input_buffer[0], uint(len(input_buffer)))
			input_at = 0
			if input_end <= 0 {
				input_end = 0
				return "", false
			}
		}
		x := input_buffer[input_at]
		input_at += 1
		if x == 10 {
			break
		}
		append(&acc, x)
	}
	return string(acc[:]), true
}

drain :: proc() {
	for {
		_, ok := next_line()
		if !ok {
			return
		}
	}
}

chunk :: proc(text: string) -> string {
	return strings.concatenate({
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"`,
		text, `"}}}}`, "\n",
	})
}

usage_update :: proc() -> string {
	return `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":42,"size":100,"inputTokens":7,"outputTokens":3}}}` + "\n"
}

finish :: proc(version, stop: string) -> string {
	if version == "2" {
		return strings.concatenate({
			`{"jsonrpc":"2.0","id":4,"result":{}}`, "\n",
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"`,
			stop, `"}}}`, "\n",
		})
	}
	return strings.concatenate({`{"jsonrpc":"2.0","id":4,"result":{"stopReason":"`, stop, `"}}`, "\n"})
}

main :: proc() {
	note("agy.launched", "")
	if len(os.args) != 2 || os.args[1] != "acp" {
		_exit(97)
	}
	if os.get_env("NOKO_ACP_CANARY", context.allocator) != "" {
		_exit(96)
	}
	home := os.get_env("HOME", context.allocator)
	tmp := os.get_env("TMP", context.allocator)
	tmpdir := os.get_env("TMPDIR", context.allocator)
	if home == "" || tmp == "" || tmpdir == "" {
		_exit(96)
	}
	cwd_buffer: [1024]u8
	cwd_name := getcwd(&cwd_buffer[0], uint(len(cwd_buffer)))
	if cwd_name == nil {
		_exit(96)
	}
	note("agy.observed", strings.concatenate({
		"argc=", "1", "\ncwd=", string(cwd_name), "\nhome=", home, "\ntmp=", tmp, "\ntmpdir=", tmpdir, "\n",
	}))

	data, read_err := os.read_entire_file("agy.mode", context.allocator)
	if read_err != nil {
		_exit(94)
	}
	spec := strings.trim_space(string(data))
	space := strings.index_byte(spec, ' ')
	if space < 0 {
		_exit(94)
	}
	mode := spec[:space]
	model := spec[space + 1:]

	init, has_init := next_line()
	if !has_init || !strings.contains(init, `"method":"initialize"`) {
		_exit(95)
	}
	version := "2" if strings.contains(init, `"protocolVersion":2`) else "1"
	if mode == "ok-v1" {
		version = "1"
	}
	send(strings.concatenate({`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":`, version, `,"agentCapabilities":{}}}`, "\n"}))

	session, has_session := next_line()
	if !has_session || !strings.contains(session, `"method":"session/new"`) {
		_exit(95)
	}
	send(strings.concatenate({
		`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","models":{"currentModelId":"other-model","availableModels":[{"modelId":"other-model"},{"modelId":"`,
		model, `"}]}}}`, "\n",
	}))

	selection, has_selection := next_line()
	if !has_selection {
		return
	}
	if !strings.contains(selection, `"method":"session/set_model"`) ||
	   !strings.contains(selection, `"sessionId":"s1"`) ||
	   !strings.contains(selection, strings.concatenate({`"modelId":"`, model, `"`})) {
		_exit(95)
	}
	note("agy.order", "set_model\n")
	send(`{"jsonrpc":"2.0","id":3,"result":{}}` + "\n")

	prompt, has_prompt := next_line()
	if !has_prompt {
		return
	}
	if !strings.contains(prompt, `"method":"session/prompt"`) || !strings.contains(prompt, `"text":"neon-hello"`) {
		_exit(95)
	}
	note("agy.order", "prompt\n")

	switch mode {
	case "ok", "ok-v1":
		send(usage_update())
		send(chunk("Hel"))
		send(chunk("lo"))
		send(finish(version, "end_turn"))
	case "chunks":
		// Distinct chunks, enough to grow Miko's per-message table.
		send(chunk("alpha "))
		send(chunk("beta "))
		send(chunk("gamma "))
		send(chunk("delta"))
		send(usage_update())
		send(finish(version, "end_turn"))
	case "snapshot":
		send(chunk("stale"))
		send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","content":{"type":"text","text":"new"}}}}` + "\n")
		send(usage_update())
		send(finish(version, "end_turn"))
	case "eof":
		send(chunk("partial"))
	case "peer-timeout":
		// A peer error reply that copies the client deadline code.
		send(`{"jsonrpc":"2.0","id":4,"error":{"code":-1001,"message":"ACP deadline exceeded"}}` + "\n")
		drain()
	case "hold":
		send(chunk("partial"))
		sleep(5)
	case "stall":
		signal(15, rawptr(uintptr(1)))
		send(chunk("partial"))
		sleep(5)
	case "permission":
		send(`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"s1","options":[]}}` + "\n")
		drain()
	case "long":
		send(chunk(strings.repeat("a", 200)))
		send(finish(version, "end_turn"))
	case "empty":
		send(finish(version, "end_turn"))
	case "redact":
		// The private HOME path is split across two events.
		cut := len(home) / 2
		send(chunk(strings.concatenate({"see ", home[:cut]})))
		send(chunk(strings.concatenate({home[cut:], " done"})))
		send(finish(version, "end_turn"))
	case:
		if strings.has_prefix(mode, "stop:") {
			send(chunk("Hello"))
			send(finish(version, mode[len("stop:"):]))
		} else {
			_exit(94)
		}
	}
}
