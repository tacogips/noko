#+test
#+build darwin
package searchindex

import "core:testing"
import engine "engine"
import rt "../retrieval"

// The knowledge search writes literal files with the engine encoder; `noko
// search` reads with retrieval's. They must stay byte-identical.
@(test)
engine_literal_encoding_matches_retrieval :: proc(t: ^testing.T) {
	texts := [?]string{"", "a", "~", "Quartz Needle!", "日本語の検索", "éclair 😀\n\t"}
	for text in texts {
		ours, ok := engine.encode_literal_limit(text, 64, context.allocator)
		theirs, rok := rt.encode_literal_limit(text, 64, context.allocator)
		testing.expectf(t, ok && rok && ours == theirs, "encoding differs for %q", text)
		if len(ours) > 0 {delete(ours)}
		if len(theirs) > 0 {delete(theirs)}
	}
	_, ok := engine.encode_literal_limit("abc", 2, context.allocator)
	_, rok := rt.encode_literal_limit("abc", 2, context.allocator)
	testing.expect(t, !ok && !rok)
}
