// Argument parsing and help for `noko storage compact`. Pure text in and out.
// Parsed text borrows argv. See docs/migration/noko-storage-compaction.md.
package storagecli

import "core:strings"

COMPACT_VERB :: "compact"

Compact_Output :: enum u8 {
	Json,
	Text,
}

Compact_Args :: struct {
	memory_root, kv_root, cache_root: string, // empty selects the default
	output:                           Compact_Output,
	apply, allow_live:                bool,
}

COMPACT_HELP :: `Usage: noko storage compact [--memory-root PATH] [--kv-root PATH] [--cache-root PATH]
                            [--output json|text] [--apply] [--allow-live-vacuum]
Plan SQLite compaction of the runtime database and the memory, kv and cache stores.
Without --apply nothing is written. --apply runs VACUUM on each planned store.
By default a store in use by a writer is refused. --allow-live-vacuum omits that
exclusive preflight and only has an effect together with --apply.
Exit 0 is success, 1 is any failure and 2 is a usage error.
`

COMPACT_USAGE_ERROR :: "noko: error: usage: invalid storage compact arguments, see noko storage compact --help\n"

@(private = "file")
Value_Option :: enum u8 {
	Memory_Root,
	Kv_Root,
	Cache_Root,
	Output,
}

@(private = "file")
VALUE_NAMES :: [Value_Option]string {
	.Memory_Root = "--memory-root",
	.Kv_Root     = "--kv-root",
	.Cache_Root  = "--cache-root",
	.Output      = "--output",
}

@(private = "file")
APPLY_FLAG :: "--apply"
@(private = "file")
LIVE_FLAG :: "--allow-live-vacuum"

// `args` follows the word compact. Values may be separate or attached and the
// last one wins. Switches are presence flags. Help is honored only after the
// whole line is well formed.
parse_compact :: proc(args: []string) -> (a: Compact_Args, usage: Usage) {
	output := "json"
	help := false
	for i := 0; i < len(args); i += 1 {
		word := args[i]
		switch word {
		case APPLY_FLAG:
			a.apply = true
			continue
		case LIVE_FLAG:
			a.allow_live = true
			continue
		case "-h", "--help":
			help = true
			continue
		}
		matched := false
		for name, option in VALUE_NAMES {
			value: string
			if word == name {
				if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") {return {}, .Bad}
				i += 1
				value = args[i]
			} else if len(word) > len(name) && strings.has_prefix(word, name) && word[len(name)] == '=' {
				value = word[len(name) + 1:]
			} else {
				continue
			}
			if value == "" {return {}, .Bad}
			switch option {
			case .Memory_Root: a.memory_root = value
			case .Kv_Root: a.kv_root = value
			case .Cache_Root: a.cache_root = value
			case .Output: output = value
			}
			matched = true
			break
		}
		if !matched {return {}, .Bad}
	}
	switch output {
	case "json": a.output = .Json
	case "text": a.output = .Text
	case: return {}, .Bad
	}
	return a, .Help_Verb if help else .None
}
