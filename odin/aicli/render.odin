package aicli

// Help, version and diagnostic lines (design section 7), rendered into a
// caller buffer. Only static text, enum names and numbers are ever formatted:
// no argv byte, prompt, path, model, HOME value or provider text.

import "core:fmt"
import "../adapter"
import "../agentusage"
import "../cliargs"
import agent "../../vendor/miko/agent"

HELP_TEXT :: `noko ai run: one noninteractive, tool-free, local provider turn.

usage:
  noko ai run --authorize-launch (--claude PATH | --codex PATH) --workdir DIR --home DIR
              [--model NAME] [--deadline-ms N] [--usage] (--prompt-stdin | -- PROMPT)
  noko ai run --authorize-launch --cursor ABS --trusted-profile --workdir ABS --home ABS --tmp-dir ABS
              --model ID --grant-model ID [--deadline-ms N] [--usage] (--prompt-stdin | -- PROMPT)
  noko ai run --authorize-launch --protocol PROFILE --grant-launcher PROFILE --executable ABS
              --workdir ABS --scratch-root ABS --model ID --grant-model ID
              [--deadline-ms N] [--usage] (--prompt-stdin | -- PROMPT)
  noko ai run --authorize-launch --http PROVIDER --grant-provider PROVIDER --model ID --grant-model ID
              --endpoint BASE --grant-endpoint BASE --credential-fd FD [--revoke-fd FD]
              [--deadline-ms N] [--usage] (--prompt-stdin | -- PROMPT)
  noko --help | -h | ai --help | ai run --help
  noko --version
  noko ai quota --help  (separate offline command, never starts a model)

options:
  --authorize-launch  required consent to start the local process (flag)
  --claude PATH       absolute path of the Claude Code executable
  --codex PATH        absolute path of the Codex executable
  --trusted-profile   attest to an offline executable with shell execution, patching, network, search, MCP, apps,
                      subagents and dynamic tools disabled, and a fresh private workspace
                      without project configuration, hooks or untrusted symlinks; use an
                      isolated credential-free home and stable paths (required for Codex)
  --effort LEVEL      Codex: none, low, medium, high, xhigh or max (default medium)
  --workdir DIR       absolute working directory of the child
  --home DIR          Claude login home; for Codex an empty private directory below workdir
  --model NAME        model name; required for Codex, optional for Claude
  --deadline-ms N     total budget in milliseconds, 1 to 86399000, default 300000
  --usage             report usage on standard error after verified completion
  --prompt-stdin      read the prompt from standard input (at most 1048576 bytes)
  -- PROMPT           exactly one prompt argument, taken literally
  --protocol PROFILE  local protocol turn: pi-rpc, cursor-acp, kiro-acp, opencode-acp or muse-acp
  --grant-launcher P  host grant naming the same PROFILE as --protocol
  --executable ABS    absolute launcher of the grant (a regular file you own, closed to group and
                      other writers, outside --workdir and --scratch-root)
  --scratch-root ABS  empty private directory you own, apart from --workdir, for Miko's per-turn state
  --grant-model ID    host grant of the one model; it must equal --model (concrete, never a default)
  --cursor ABS       local Cursor CLI turn: absolute launcher you own, closed to group and other writers,
                      outside --workdir, --home and --tmp-dir; needs --trusted-profile, --model and
                      --grant-model (the same ID) and takes no --effort or protocol grant options
  --tmp-dir ABS       empty private TMPDIR you own for --cursor, apart from --workdir and --home
  --http PROVIDER     HTTP provider turn: cursor-api, openai, anthropic, gemini or openrouter
  --grant-provider P  host grant naming the same PROVIDER as --http
  --endpoint BASE     exact approved HTTPS base of the provider, never a default
  --grant-endpoint B  host grant of the one endpoint; it must equal --endpoint
  --credential-fd FD  inherited private pipe (FD 3 to 65535) with one visible ASCII token to EOF
  --revoke-fd FD      optional inherited pipe; data or closure revokes the grant mid-turn
  --test-loopback     synthetic runs only: replaces --credential-fd, serves
                      http://127.0.0.1:PORT plus the provider base path, uses a fixed dummy key
  --help, -h          show this text; --version prints the version

authority: no tools, no permission prompts, no retries. The child gets only
Claude gets HOME and PATH=/usr/bin:/bin. Codex gets only HOME and CODEX_HOME,
both set to the empty home directory. Codex workdir and home must be caller-owned,
private and searchable; executable paths must be clean and executable files.
Protocol routes (local, offline, single turn): --workdir must be an empty private directory you own
and takes no --home, --trusted-profile or --effort of any kind. The grant attests a stable, reviewed,
credential-free offline launcher confined to private inputs, with no user-file access, plugins, tools
or network; the launcher gets no PATH and no inherited credential. Pi RPC models read vendor/model,
ACP models one concrete id. Nothing can reuse a provider session, accept a secret or approve spend.
Live use needs separate approval and confinement that this command does not provide. A completed turn
adds one "noko protocol status" line on standard error. Antigravity stays library-only.
Cursor (--cursor, local, single turn): all three directories must be empty private directories you own.
The prompt becomes a child argument and is visible to local process listings, so use only non-sensitive
input. The grant attests a reviewed offline launcher with no tools, hooks, network, credentials or
spending. Path checks cannot confine arbitrary code. The child gets only HOME and TMPDIR. A dispatched
turn adds one "noko cursor status" line on standard error.
HTTP routes (one grant, one prompt, one POST to one exact base, no redirect, retry, proxy or fallback):
the key never appears in an argument, a body or a diagnostic. This build sends nothing to a public
endpoint yet, so a public base exits 3 before any key is read or any connection is made. The
supported synthetic mode is --test-loopback. A turn adds one "noko http status" line on standard error.
The answer is printed only after a verified completion, followed by one newline.
For files and devices, an in-flight stdout or stderr write may outlast the budget.

exit codes:
  0 success, help or version     1 failure or unverified result
  2 usage error or rejected run  3 blocked by policy
  124 deadline expired           130 cancelled by SIGINT, SIGTERM or SIGHUP
`

// One field of a usage line: the decimal value, or "?" when the provider did not
// report it. A reported zero stays "0".
@(private)
usage_field :: proc(dst: []u8, present: bool, v: u64) -> string {
	if !present {
		return "?"
	}
	return fmt.bprintf(dst, "%d", v)
}

// The usage line of a local protocol route, in the field order of the Claude and
// Codex line, from one validated sample. Returns "" when dst is too small.
render_protocol_usage :: proc(dst: []u8, route: adapter.Route, s: agentusage.Sample) -> string {
	name := adapter.protocol_profile_name(route)
	if name == "" {
		// An HTTP route has its own provider label, never a Claude or Codex one.
		name = adapter.http_provider_name(route)
	}
	if name == "" {
		return ""
	}
	f: [6][24]u8
	cost: [40]u8
	cost_text := "?"
	if .Cost_USD in s.present {
		cost_text = fmt.bprintf(cost[:], "%d.%09d", s.cost_nano / agentusage.NANO_SCALE, s.cost_nano % agentusage.NANO_SCALE)
	}
	line := fmt.bprintf(
		dst,
		"noko: %s usage serial=1 input=%s output=%s cached=%s total=%s reasoning=%s window=%s cost_usd=%s",
		name,
		usage_field(f[0][:], .Input in s.present, s.input_tokens),
		usage_field(f[1][:], .Output in s.present, s.output_tokens),
		usage_field(f[2][:], .Cached_Input in s.present, s.cached_input_tokens),
		usage_field(f[3][:], .Total in s.present, s.total_tokens),
		usage_field(f[4][:], .Reasoning_Output in s.present, s.reasoning_output_tokens),
		usage_field(f[5][:], .Context_Window in s.present, s.context_window),
		cost_text,
	)
	if len(line) >= len(dst) {
		return ""
	}
	return line
}

// The usage line of the standalone Cursor route: all eight fields, a missing one
// as "?" and an explicit zero as 0. Returns "" when dst is too small.
render_cursor_usage :: proc(dst: []u8, s: agentusage.Sample) -> string {
	f: [7][24]u8
	cost: [40]u8
	cost_text := "?"
	if .Cost_USD in s.present {
		cost_text = fmt.bprintf(cost[:], "%d.%09d", s.cost_nano / agentusage.NANO_SCALE, s.cost_nano % agentusage.NANO_SCALE)
	}
	line := fmt.bprintf(
		dst,
		"noko: cursor usage input=%s output=%s cached=%s total=%s reasoning=%s context_used=%s window=%s cost_usd=%s",
		usage_field(f[0][:], .Input in s.present, s.input_tokens),
		usage_field(f[1][:], .Output in s.present, s.output_tokens),
		usage_field(f[2][:], .Cached_Input in s.present, s.cached_input_tokens),
		usage_field(f[3][:], .Total in s.present, s.total_tokens),
		usage_field(f[4][:], .Reasoning_Output in s.present, s.reasoning_output_tokens),
		usage_field(f[5][:], .Context_Used in s.present, s.context_used),
		usage_field(f[6][:], .Context_Window in s.present, s.context_window),
		cost_text,
	)
	if len(line) >= len(dst) {
		return ""
	}
	return line
}

// "noko <VERSION> (odin)" and LF.
render_version :: proc(buf: []u8) -> string {
	return fmt.bprintf(buf, "noko %s (odin)\n", VERSION)
}

// Static name of the option a diagnostic refers to, "" when there is none.
@(private)
diag_option_name :: proc "contextless" (diag: cliargs.Diagnostic, run: bool) -> string {
	switch diag.option {
	case cliargs.OPT_REMOTE:
		return "remote"
	case cliargs.OPT_ALL_REMOTES:
		return "all-remotes"
	case cliargs.OPT_HELP:
		return "help"
	case cliargs.OPT_NONE:
		return ""
	}
	k := int(diag.option)
	if run {
		if k >= 0 && k < len(RUN_OPTIONS) {
			return RUN_OPTIONS[k].long
		}
	} else if k >= 0 && k < len(TOP_OPTIONS) {
		return TOP_OPTIONS[k].long
	}
	return ""
}

// Usage shape for the argv stops: two lines.
render_usage :: proc(buf: []u8, stop: Stop, diag: cliargs.Diagnostic, offset: i32) -> string {
	if stop != .Syntax {
		return fmt.bprintf(buf, "noko: usage: %s\nnoko: try 'noko ai run --help'\n", stop_message(stop))
	}
	name := diag_option_name(diag, offset == 2)
	number := int(diag.arg_index) + int(offset) + 1
	if len(name) > 0 {
		return fmt.bprintf(
			buf,
			"noko: usage: %s: --%s (argument %d)\nnoko: try 'noko ai run --help'\n",
			cliargs.message(diag.code),
			name,
			number,
		)
	}
	return fmt.bprintf(
		buf,
		"noko: usage: %s (argument %d)\nnoko: try 'noko ai run --help'\n",
		cliargs.message(diag.code),
		number,
	)
}

// One line for every other nonzero stop.
render_error :: proc(buf: []u8, stop: Stop, reason: adapter.Reason) -> string {
	if reason != .None {
		return fmt.bprintf(buf, "noko: error: %s\n", adapter.reason_message(reason))
	}
	return fmt.bprintf(buf, "noko: error: %s\n", stop_message(stop))
}

// Second line after a dispatch: enum names and numbers only.
Detail :: struct {
	kind:            agent.Error_Kind,
	code:            i64,
	unknown_outcome: bool,
	retry_safe:      bool,
}

render_detail :: proc(buf: []u8, reason: adapter.Reason, d: Detail) -> string {
	return fmt.bprintf(
		buf,
		"noko: detail: reason=%v kind=%v code=%d unknown_outcome=%v retry_safe=%v\n",
		reason,
		d.kind,
		d.code,
		d.unknown_outcome,
		d.retry_safe,
	)
}
