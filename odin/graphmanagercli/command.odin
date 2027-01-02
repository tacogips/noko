// The historical manager commands of `noko graphql` and `noko gql`
// (docs/migration/noko-cli-graphql-session-manager-client.md). Pure: no Darwin,
// SQLite, transport, filesystem or provider imports. The host owns files,
// store resolution and the one owner call.
package graphmanagercli

import "core:strings"

USAGE :: "usage: noko graphql <manager-session|send-manager-message|replay-communication|retry-communication|retry-communication-delivery> [options]\n"

WORD_SESSION :: "manager-session"
WORD_SEND :: "send-manager-message"
WORD_REPLAY :: "replay-communication"
WORD_RETRY :: "retry-communication"
WORD_RETRY_DELIVERY :: "retry-communication-delivery"

// Both retry spellings are one action.
Action :: enum u8 {Session, Send, Replay, Retry}

action_of :: proc(word: string) -> (Action, bool) {
	switch word {
	case WORD_SESSION: return .Session, true
	case WORD_SEND: return .Send, true
	case WORD_REPLAY: return .Replay, true
	case WORD_RETRY, WORD_RETRY_DELIVERY: return .Retry, true
	}
	return .Session, false
}

// The order is the historical order of the help text.
Option :: enum u8 {
	Workflow,
	Execution,
	Message,
	Message_File,
	Actions,
	Attachments,
	Communication_Id,
	Reason,
	Idempotency_Key,
	Manager_Session_Id,
	Manager_Node_Exec_Id,
	Output,
	Store,
}

Options :: bit_set[Option]

@(rodata)
OPTION_NAMES := [Option]string {
	.Workflow             = "--workflow",
	.Execution            = "--execution",
	.Message              = "--message",
	.Message_File         = "--message-file",
	.Actions              = "--actions",
	.Attachments          = "--attachments",
	.Communication_Id     = "--communication-id",
	.Reason               = "--reason",
	.Idempotency_Key      = "--idempotency-key",
	.Manager_Session_Id   = "--manager-session-id",
	.Manager_Node_Exec_Id = "--manager-node-exec-id",
	.Output               = "--output",
	.Store                = "--store",
}

allowed_options :: proc(action: Action) -> Options {
	switch action {
	case .Session:
		return {.Output, .Store}
	case .Send:
		return {
			.Workflow, .Execution, .Message, .Message_File, .Actions, .Attachments, .Idempotency_Key,
			.Manager_Session_Id, .Manager_Node_Exec_Id, .Output, .Store,
		}
	case .Replay, .Retry:
		return {.Workflow, .Execution, .Communication_Id, .Reason, .Idempotency_Key, .Manager_Session_Id, .Output, .Store}
	}
	return {}
}

Kind :: enum u8 {Usage, Help, Missing_Target, Run}

// Every string is borrowed from argv.
Command :: struct {
	kind:    Kind,
	action:  Action,
	word:    string,
	present: Options,
	values:  [Option]string,
	target:  string,
	aimed:   bool, // a positional operand was given
	text:    bool, // --output text
}

option :: proc(c: Command, o: Option) -> (string, bool) {
	if o not_in c.present { return "", false }
	return c.values[o], true
}

// The single session or communication operand of a parsed command.
target_of :: proc(c: Command) -> string {
	if c.aimed { return c.target }
	return c.values[.Communication_Id]
}

@(private)
option_of :: proc(arg: string) -> (Option, bool) {
	for name, o in OPTION_NAMES {
		if name == arg { return o, true }
	}
	return .Store, false
}

// Parse the arguments after the action word. Nothing is opened. A Usage result
// has no other meaning. The store root spelling is checked by the host.
parse :: proc(word: string, args: []string) -> (c: Command) {
	action, known := action_of(word)
	if !known { return }
	c.action, c.word = action, word
	if len(args) > 0 && (args[0] == "--help" || args[0] == "-h") {
		c.kind = .Help
		return
	}
	if len(args) == 0 && (action == .Send || action == .Retry) {
		c.kind = .Missing_Target
		return
	}
	allowed := allowed_options(action)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !strings.has_prefix(arg, "-") {
			if c.aimed { return }
			c.target, c.aimed = arg, true
			continue
		}
		o, found := option_of(arg)
		if !found || o not_in allowed || o in c.present || i + 1 >= len(args) { return }
		value := args[i + 1]
		// Only the inline message may look like an option.
		if o != .Message && strings.has_prefix(value, "--") { return }
		if o == .Store && len(value) == 0 { return }
		c.present += {o}
		c.values[o] = value
		i += 1
	}
	if format, given := option(c, .Output); given {
		if format != "json" && format != "text" { return }
		c.text = format == "text"
	}
	switch action {
	case .Session:
		if !c.aimed { return }
	case .Send:
		if c.aimed || (.Message in c.present) == (.Message_File in c.present) { return }
		if !(c.present >= {.Workflow, .Execution}) { return }
	case .Replay, .Retry:
		if c.aimed == (.Communication_Id in c.present) { return }
		if !(c.present >= {.Workflow, .Execution}) { return }
	}
	c.kind = .Run
	return
}

help_text :: proc(prefix: string, c: Command, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "Usage: noko ")
	strings.write_string(&b, prefix)
	strings.write_byte(&b, ' ')
	strings.write_string(&b, c.word)
	if c.action == .Session { strings.write_string(&b, " <manager-session-id>") }
	strings.write_string(&b, " [options]\nOptions:")
	for o in Option {
		if o not_in allowed_options(c.action) { continue }
		strings.write_byte(&b, ' ')
		strings.write_string(&b, OPTION_NAMES[o])
	}
	strings.write_byte(&b, '\n')
	return strings.to_string(b)
}
