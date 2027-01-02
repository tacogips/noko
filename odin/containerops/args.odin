package containerops

import "core:strings"

STORAGE_USAGE :: "Usage: noko storage container [--reclaim] [--keep-storage-mib N] [--working-dir PATH] [--output json|text]\n"
SETUP_USAGE :: "Usage: noko setup container [--dry-run | --print-script | --yes | --open-installer]\n"

KEEP_STORAGE_MIB_MAX :: 10485760

KEEP_REQUIRES_RECLAIM :: "--keep-storage-mib requires --reclaim"
KEEP_RANGE :: "--keep-storage-mib must be between 1 and 10485760"
MISSING_VALUE :: "an option is missing its value"
UNKNOWN_ARGUMENT :: "unknown argument"
FLAG_TAKES_NO_VALUE :: "a switch does not take a value"
BAD_OUTPUT :: "--output must be json or text"
REPEATED_OPTION :: "an option is repeated"

// Strings borrow argv.
Storage_Command :: struct {
	help:        bool,
	reclaim:     bool,
	keep:        Maybe(u64),
	working_dir: string,
	text:        bool,
}

Setup_Command :: struct {
	help:  bool,
	modes: Setup_Modes,
	json:  bool,
}

@(private)
split_option :: proc(word: string) -> (name, value: string, attached: bool) {
	if strings.has_prefix(word, "--") {
		if at := strings.index_byte(word, '='); at >= 0 {
			return word[:at], word[at + 1:], true
		}
	}
	return word, "", false
}

// The attached value, or the next word. A word that starts with "-" is not a
// separate value.
@(private)
option_value :: proc(args: []string, at: ^int, value: string, attached: bool) -> (string, bool) {
	if attached {return value, value != ""}
	if at^ >= len(args) {return "", false}
	word := args[at^]
	if word == "" || word[0] == '-' {return "", false}
	at^ += 1
	return word, true
}

@(private)
keep_value :: proc(text: string) -> (u64, bool) {
	value: u64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return 0, false}
		value = value * 10 + u64(c - '0')
		if value > KEEP_STORAGE_MIB_MAX {return 0, false}
	}
	return value, value >= 1
}

// Parse the words after `storage container`. A non-empty message is a usage error.
parse_storage :: proc(args: []string) -> (cmd: Storage_Command, message: string) {
	keep_text := ""
	i := 0
	for i < len(args) {
		name, attached_value, attached := split_option(args[i])
		i += 1
		switch name {
		case "-h", "--help":
			if attached {return {}, FLAG_TAKES_NO_VALUE}
			cmd.help = true
		case "--reclaim":
			if attached {return {}, FLAG_TAKES_NO_VALUE}
			cmd.reclaim = true
		case "--keep-storage-mib", "--working-dir", "--output":
			value, ok := option_value(args, &i, attached_value, attached)
			if !ok {return {}, MISSING_VALUE}
			switch name {
			case "--keep-storage-mib": keep_text = value
			case "--working-dir": cmd.working_dir = value
			case:
				if value != "json" && value != "text" {return {}, BAD_OUTPUT}
				cmd.text = value == "text"
			}
		case:
			return {}, UNKNOWN_ARGUMENT
		}
	}
	if keep_text != "" {
		if !cmd.reclaim {return {}, KEEP_REQUIRES_RECLAIM}
		keep, ok := keep_value(keep_text)
		if !ok {return {}, KEEP_RANGE}
		cmd.keep = keep
	}
	return cmd, ""
}

// Parse the words after `setup container`. Mode exclusivity is decided by
// decide_setup.
parse_setup :: proc(args: []string) -> (cmd: Setup_Command, message: string) {
	output_seen := false
	i := 0
	for i < len(args) {
		name, attached_value, attached := split_option(args[i])
		i += 1
		mode: Setup_Mode
		switch name {
		case "-h", "--help":
			if attached {return {}, FLAG_TAKES_NO_VALUE}
			if cmd.help {return {}, REPEATED_OPTION}
			cmd.help = true
			continue
		case "--output":
			value, ok := option_value(args, &i, attached_value, attached)
			if !ok {return {}, MISSING_VALUE}
			if output_seen {return {}, REPEATED_OPTION}
			if value != "json" && value != "text" {return {}, BAD_OUTPUT}
			output_seen = true
			cmd.json = value == "json"
			continue
		case "--dry-run": mode = .Dry_Run
		case "--print-script": mode = .Print_Script
		case "--yes": mode = .Yes
		case "--open-installer": mode = .Open_Installer
		case:
			return {}, UNKNOWN_ARGUMENT
		}
		if attached {return {}, FLAG_TAKES_NO_VALUE}
		if mode in cmd.modes {return {}, REPEATED_OPTION}
		cmd.modes += {mode}
	}
	return cmd, ""
}
