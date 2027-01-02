package taskcommand

// Arguments of `noko task VERB`. Every string borrows from argv.
Verb :: enum u8 {
	List,
	Show,
	Answer,
	Decide,
	Run,
}

Option :: enum u8 {
	Local_Root,
	Output,
	Limit,
	State,
	Intent,
	Workflow,
	Question,
	Answer_Json,
	Answer_File,
	Text,
	Option_Value,
	Use_Default,
	Principal,
	Accept,
	Reject,
	Rerun,
	Cancel,
	Expected_Version,
	Decision_Id,
	Dry_Run,
}

Command :: struct {
	verb:   Verb,
	id:     string,
	seen:   bit_set[Option],
	values: [Option]string,
}

// A usage diagnostic is the concatenation of its parts.
Usage :: struct {
	before, option, after: string,
}

@(private = "file")
OPTION_NAMES := [Option]string {
	.Local_Root = "--local-root", .Output = "--output", .Limit = "--limit", .State = "--state",
	.Intent = "--intent", .Workflow = "--workflow", .Question = "--question", .Answer_Json = "--answer-json",
	.Answer_File = "--answer-file", .Text = "--text", .Option_Value = "--option", .Use_Default = "--use-default",
	.Principal = "--principal", .Accept = "--accept", .Reject = "--reject", .Rerun = "--rerun",
	.Cancel = "--cancel", .Expected_Version = "--expected-version", .Decision_Id = "--decision-id",
	.Dry_Run = "--dry-run",
}

@(private = "file")
SWITCHES :: bit_set[Option]{.Use_Default, .Accept, .Reject, .Rerun, .Cancel, .Dry_Run}

@(private = "file")
ALLOWED := [Verb]bit_set[Option] {
	.List = {.Local_Root, .Output, .Limit, .State, .Intent, .Workflow},
	.Show = {.Local_Root},
	.Answer = {.Local_Root, .Question, .Answer_Json, .Answer_File, .Text, .Option_Value, .Use_Default, .Principal},
	.Decide = {.Local_Root, .Accept, .Reject, .Rerun, .Cancel, .Expected_Version, .Decision_Id, .Principal},
	.Run = {.Local_Root, .Dry_Run},
}

verb_of :: proc(name: string) -> (Verb, bool) {
	switch name {
	case "list": return .List, true
	case "show": return .Show, true
	case "answer": return .Answer, true
	case "decide": return .Decide, true
	case "run": return .Run, true
	}
	return .List, false
}

// A positive count with an optional plus sign, as the historical parser read it.
limit_of :: proc(text: string) -> (int, bool) {
	n, ok := version_of(text)
	if !ok || n == 0 || n > u64(max(int)) {return 0, false}
	return int(n), true
}

// args starts with the verb.
parse :: proc(args: []string) -> (out: Command, usage: Usage, ok: bool) {
	if len(args) == 0 {return out, {before = "expected task command"}, false}
	verb, known := verb_of(args[0])
	if !known {return out, {before = "unknown task command"}, false}
	out.verb = verb
	identified := false
	for i := 1; i < len(args); i += 1 {
		arg := args[i]
		if len(arg) < 2 || arg[:2] != "--" {
			if identified {return out, {before = "unexpected task argument"}, false}
			out.id, identified = arg, true
			continue
		}
		if arg == "--scope" || arg == "--working-dir" || (arg == "--output" && verb != .List) {
			return out, {option = arg, after = " is not supported by task commands"}, false
		}
		option: Option
		found := false
		for name, candidate in OPTION_NAMES {
			if name == arg {option, found = candidate, true}
		}
		if !found || option not_in ALLOWED[verb] {return out, {before = "unknown option ", option = arg}, false}
		if option not_in SWITCHES {
			if i + 1 >= len(args) {return out, {option = arg, after = " requires a value"}, false}
			i += 1
			value := args[i]
			if option == .Output && value != "text" && value != "json" {
				return out, {before = "invalid task output format"}, false
			}
			if len(value) >= 2 && value[:2] == "--" {return out, {option = arg, after = " requires a value"}, false}
			if option == .Limit {
				if _, positive := limit_of(value); !positive {
					return out, {before = "--limit requires a positive integer"}, false
				}
			}
			out.values[option] = value
		}
		out.seen += {option}
	}
	if identified == (verb == .List) {return out, {before = "incorrect task identifier arguments"}, false}
	return out, {}, true
}

// Exactly one distinct decision switch.
chosen :: proc(command: Command) -> (choice: Choice, ok: bool) {
	count := 0
	options := [Choice]Option{.Accept = .Accept, .Reject = .Reject, .Rerun = .Rerun, .Cancel = .Cancel}
	for option, candidate in options {
		if option in command.seen {
			choice = candidate
			count += 1
		}
	}
	return choice, count == 1
}

// Checked unsigned decimal with an optional plus sign.
version_of :: proc(text: string) -> (u64, bool) {
	digits := text[1:] if len(text) > 1 && text[0] == '+' else text
	if len(digits) == 0 {return 0, false}
	value: u64
	for i in 0 ..< len(digits) {
		if digits[i] < '0' || digits[i] > '9' {return 0, false}
		digit := u64(digits[i] - '0')
		if value > (max(u64) - digit) / 10 {return 0, false}
		value = value * 10 + digit
	}
	return value, true
}
