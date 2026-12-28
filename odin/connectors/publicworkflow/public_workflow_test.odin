#+test
package publicworkflow

import "core:testing"
import "core:mem"
import fp "../../flowplan"

@(test)
fixed_wire_and_candidate_destinations :: proc(t: ^testing.T) {
	wire: [3840]u8
	testing.expect_value(t, provider_url(PROVIDERS[.Bing_RSS], "a & b", wire[:]),
		"https://www.bing.com/search?q=a+%26+b&format=rss&cc=US&setlang=en-US")
	testing.expect_value(t, provider_url(PROVIDERS[.HN_Algolia], "a & b", wire[:]),
		"https://hn.algolia.com/api/v1/search?query=a+%26+b&tags=story&hitsPerPage=10")
	got, ok := candidate_url("https://EXAMPLE.org/doc?utm_medium=a&id=1#b", nil, context.allocator)
	defer delete(got)
	testing.expect(t, ok)
	testing.expect_value(t, got, "https://example.org/doc?id=1")
	public_ip, is_public := candidate_url("HTTPS://8.8.8.8:443/a/../source#ref", nil, context.allocator)
	defer delete(public_ip)
	testing.expect(t, is_public)
	testing.expect_value(t, public_ip, "https://8.8.8.8/source")
	for url in ([5]string{"https://x.com/", "https://b.twitter.com/", "https://127.0.0.1/",
		"https://googleadservices.com/", "https://www.google.com/search?q=x"}) {
		value, accepted := candidate_url(url, nil, context.allocator)
		defer delete(value)
		testing.expect(t, !accepted)
	}
}

@(test)
provider_decoders_and_output_bounds :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	duck := `<noscript><a class="result__a" href="https://discard.example/">hidden</a></noscript><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2F">A &amp; <style>hidden</style>B</a>`
	rows: [30]Candidate
	n, ok := duck_candidates(duck, &rows, a)
	testing.expect(t, n == 1 && ok)
	testing.expect_value(t, rows[0].title, "A & B")
	testing.expect_value(t, rows[0].url, "https://example.org/")
	hn := `{"hits":[{"objectID":"42","title":"Story"},{"objectID":"invalid","title":"Rejected"}]}`
	rows = {}
	n, ok = json_candidates(.HN_Algolia, transmute([]u8)string(hn), &rows, a)
	testing.expect(t, n == 1 && ok)
	testing.expect_value(t, rows[0].url, "https://news.ycombinator.com/item?id=42")
	testing.expect_value(t, rows[0].title, "Story")
	quote: [1202]u8
	variants, count := query_variants(fp.Public_Search_View{query = "find parseInput now", max_query_variants = 2,
		identifier_fallback = true}, &quote)
	testing.expect(t, count == 2 && variants[1] == "parseInput")
	buf: [4]u8
	n, ok = encode_json("hi", buf[:])
	testing.expect(t, ok && n == 4)
	n, ok = encode_json("bye", buf[:])
	testing.expect(t, !ok && n == 0)
}
