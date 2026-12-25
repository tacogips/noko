#+test
package clispec

import "core:strings"
import "core:testing"

@(test)
table_is_complete_and_self_consistent :: proc(t: ^testing.T) {
	table := TABLE
	testing.expect_value(t, len(table), 14)
	for verb in Verb {
		d := table[verb]
		testing.expect_value(t, d.verb, verb)
		testing.expect(t, len(d.name) > 0 && len(d.label) > 0 && len(d.effect) > 0 && len(d.right) > 0 && len(d.limit) > 0)
		testing.expect(t, strings.has_prefix(d.usage, d.name), "usage starts with the verb")
		testing.expect(t, strings.has_prefix(d.example, d.name), "example starts with the verb")
		for other in Verb {
			if other != verb {
				testing.expect(t, table[other].name != d.name, "names are distinct")
			}
		}
		// A writing verb names a request key and reason in its syntax; others never do.
		testing.expect_value(t, strings.contains(d.usage, "--request"), d.verb != .Init && d.writes)
		testing.expect_value(t, strings.contains(d.usage, "--reason"), d.verb != .Init && d.writes)
		// Only the import and update verbs read a FILE operand.
		testing.expect_value(t, d.file, strings.contains(d.usage, " FILE"))
	}
}

@(test)
placeholders_are_the_documented_ones :: proc(t: ^testing.T) {
	table := TABLE
	for verb in Verb {
		text, _ := strings.replace_all(table[verb].example, "$KEY", "", context.temp_allocator)
		text, _ = strings.replace_all(text, "$HEAD", "", context.temp_allocator)
		text, _ = strings.replace_all(text, "$OLD", "", context.temp_allocator)
		text, _ = strings.replace_all(text, "$FILE", "", context.temp_allocator)
		testing.expect(t, !strings.contains(text, "$"), "unknown placeholder")
	}
}

@(test)
write_flag_agrees_with_grant_and_help_text_is_plain :: proc(t: ^testing.T) {
	table := TABLE
	for verb in Verb {
		d := table[verb]
		// Only Admin, Author and Delete grants write; Run never widens to a write.
		testing.expect_value(t, d.writes, d.grant == .Admin || d.grant == .Author || d.grant == .Delete)
		// Every string lands in the byte-limited root help: one line, no edge blanks.
		texts := [6]string{d.usage, d.label, d.example, d.effect, d.right, d.limit}
		for text in texts {
			testing.expect(t, !strings.contains_any(text, "\n\r\t"), "single line")
			testing.expect_value(t, strings.trim_space(text), text)
		}
	}
	testing.expect(t, strings.has_prefix(EXAMPLE2_LIST, "list "))
	testing.expect(t, strings.has_prefix(EXAMPLE2_VERSIONS, "versions "))
}

@(test)
rights_match_the_declared_grant :: proc(t: ^testing.T) {
	table := TABLE
	for verb in Verb {
		d := table[verb]
		r := rights_of(verb)
		switch d.grant {
		case .Author:
			testing.expect(t, r.author && !r.delete)
		case .Delete:
			testing.expect(t, r.delete && !r.author)
		case .Source:
			testing.expect(t, r.read && r.source)
		case .Read, .Run:
			testing.expect(t, r.read && !r.source && !r.author && !r.delete)
		case .Admin:
			testing.expect(t, !r.read && !r.source && !r.author && !r.delete)
		}
	}
}
