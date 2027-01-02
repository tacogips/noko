package main

// Help that has no owner elsewhere: the agent guides and `noko model --help`.
// Nothing here opens a file, reads stdin or looks at the environment.

import flowrun "../../flowrun"
import guides "../../guides"
import pdfcli "../../pdfcli"
import registry "../../connectors/registry"

GUIDE_UNKNOWN :: "noko: error: help: unknown command, run noko help for the list\n"
GUIDE_USAGE :: "noko: error: usage: noko help [COMMAND]\n"

@(private)
help_write :: proc(text: string) -> int {
	if pdfcli.write_all(.Out, text) {return 0}
	_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
	return 1
}

// args is argv after the program name. handled is false when this is no guide
// request, and then nothing was written.
guide_main :: proc(args: []string) -> (code: int, handled: bool) {
	when ODIN_OS == .Darwin {
		if len(args) == 3 &&
		   ((args[0] == "help" && args[1] == "connector") ||
		    (args[0] == "connector" && args[2] == "--skill")) {
			id := args[2] if args[0] == "help" else args[1]
			if registry.social_family(id) != .Invalid {return connector_social_guide(id, true), true}
		}
	}
	request, guide := guides.route(args)
	if request == .Pass {return 0, false}
	flowrun.native_ignore_sigpipe()
	buf: [guides.RENDER_CAP]u8
	text: string
	ok: bool
	switch request {
	case .Pass:
	case .Unknown:
		_ = pdfcli.write_all(.Err, GUIDE_UNKNOWN)
		return 2, true
	case .Usage:
		_ = pdfcli.write_all(.Err, GUIDE_USAGE)
		return 2, true
	case .Root: text, ok = guides.render_root(buf[:])
	case .Command: text, ok = guides.render(guide, buf[:])
	}
	if !ok {
		_ = pdfcli.write_all(.Err, "noko: error: help: the guide does not fit\n")
		return 1, true
	}
	return help_write(text), true
}

// The help of `noko model`, chosen from the words after `model`. Help wins at any
// place before `--`, as no option value may start with a dash. An unknown verb is
// not helped, so it stays a usage error.
model_help :: proc "contextless" (args: []string) -> (text: string, ok: bool) {
	asked := false
	for arg in args {
		if arg == "--" {break}
		if arg == "--help" || arg == "-h" {asked = true}
	}
	if !asked {return "", false}
	switch args[0] {
	case "list": return MODEL_LIST_HELP, true
	case "show": return MODEL_SHOW_HELP, true
	case "refresh":
		if len(args) > 1 && args[1] == "pricing" {return MODEL_PRICING_HELP, true}
		return MODEL_REFRESH_HELP, true
	case "default": return MODEL_DEFAULT_HELP, true
	}
	if len(args[0]) > 0 && args[0][0] == '-' {return MODEL_HELP, true}
	return "", false
}

// Each grammar stands once; MODEL_HELP and the leaf texts compose it.
@(private) MODEL_LIST_USE :: "noko model list [--provider NAME] [--output text|json] [PROFILE]\n"
@(private) MODEL_SHOW_USE :: "noko model show ID [--output text|json] [PROFILE]\n"
@(private) MODEL_REFRESH_USE :: "noko model refresh --route ROUTE [--source SOURCE] [--authorize-launch --codex ABS] [--credential-fd FD]\n"
@(private) MODEL_PRICING_USE :: "noko model refresh pricing --route openrouter --source openrouter-models-api --provider P --model M --grant-provider P --grant-model M --profile-dir ROOT --profile NAME [--actor ACTOR] [--test-loopback PORT]\n"
@(private) MODEL_PRICING_TEXT :: `
pricing reads an explicit quote for one OpenRouter registration and listed model in PROFILE.
The provider and model grants must match exactly. Refresh the OpenRouter list in the same mode
first. An explicit test port requires a test-loopback listing. The public source requires its
production listing and recorded corroboration of the source rate units.
The JSON quote reports USD per input and output token as exact decimal strings. A missing
amount is unknown. A supplied zero is a known rate. Stale evidence requires revalidation.
`
@(private) MODEL_DEFAULT_USE :: "noko model default set --route ROUTE MODEL\n" +
	"       noko model default show [--route ROUTE] [--output text|json]\n" +
	"       noko model default clear --route ROUTE\n"
@(private) MODEL_PROFILE_TEXT :: `
PROFILE is --profile-dir ROOT --profile NAME [--actor ACTOR]. ROOT is an absolute private (0700)
directory. Without PROFILE the default profile under HOME is read. ACTOR defaults to local.
`
@(private) MODEL_ROUTE_TEXT :: `
ROUTE is claude-code, codex, cursor, cursor-acp, kiro-acp, muse-acp, opencode-acp, pi-rpc,
antigravity, openai, anthropic, gemini, openrouter or cursor-api.
`
@(private) MODEL_REFRESH_TEXT :: `
refresh is the only verb that starts a program or uses the network. It fetches the model list
of one route and stores it in the private models file. No other command refreshes by itself.
SOURCE               routes                                   needs
codex-app-server     codex                                    --authorize-launch --codex ABS
anthropic-models-api claude-code, anthropic                   --credential-fd FD
openai-models-api    openai                                   --credential-fd FD
gemini-models-api    gemini                                   --credential-fd FD
openrouter-models-api openrouter                              nothing
models-dev           claude-code, anthropic, openai, gemini   nothing
Without --source, codex and openrouter use their own source. The other routes use their API when
--credential-fd is given and models-dev when not. A route without a source refuses refresh:
set its default yourself. FD is an inherited descriptor, 3 to 65535, that yields the key.
--test-loopback PORT is for the test suite only.
`
@(private) MODEL_DEFAULT_TEXT :: `
default set stores your choice for one route and wins over a fetched default. default show prints
the model in effect and its origin. default clear removes your choice. Commands that start an
agent without a model option use this default and refuse when there is none.
`
@(private) MODEL_EXIT_TEXT :: `
exit: 0 success, 1 failure or unknown model, 2 usage or a refused value
`

@(private) MODEL_HELP :: "usage: " + MODEL_LIST_USE + "       " + MODEL_SHOW_USE + "       " + MODEL_REFRESH_USE +
	"       " + MODEL_PRICING_USE + "       " + MODEL_DEFAULT_USE + MODEL_PROFILE_TEXT + MODEL_ROUTE_TEXT + MODEL_REFRESH_TEXT + MODEL_PRICING_TEXT + MODEL_DEFAULT_TEXT +
	MODEL_EXIT_TEXT
@(private) MODEL_LIST_HELP :: "usage: " + MODEL_LIST_USE + MODEL_PROFILE_TEXT + MODEL_EXIT_TEXT
@(private) MODEL_SHOW_HELP :: "usage: " + MODEL_SHOW_USE + MODEL_PROFILE_TEXT + MODEL_EXIT_TEXT
@(private) MODEL_REFRESH_HELP :: "usage: " + MODEL_REFRESH_USE + "       " + MODEL_PRICING_USE + MODEL_ROUTE_TEXT + MODEL_REFRESH_TEXT + MODEL_EXIT_TEXT
@(private) MODEL_DEFAULT_HELP :: "usage: " + MODEL_DEFAULT_USE + MODEL_ROUTE_TEXT + MODEL_DEFAULT_TEXT + MODEL_EXIT_TEXT
@(private) MODEL_PRICING_HELP :: "usage: " + MODEL_PRICING_USE + MODEL_PROFILE_TEXT + MODEL_PRICING_TEXT + MODEL_EXIT_TEXT
