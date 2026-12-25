#+test
package storage

import "core:testing"

base_grant :: proc() -> Grant {
	return Grant{bucket = "b", prefix = "a/", verbs = {.Put, .Get, .Head, .List, .Delete}, max_bytes = 10, owner = 7, generation = 3, live = true}
}

base_request :: proc(verb: Verb, name: string) -> Request {
	r := Request{bucket = "b", name = name, verb = verb, owner = 7, generation = 3}
	if verb == .List {
		r.limit = 10
	}
	return r
}

@(test)
names_accept_canonical_and_reject_everything_else :: proc(t: ^testing.T) {
	good := [?]string{"a", "a/b", "a.b_c-d/0", "x/y/z"}
	for s in good {
		testing.expect(t, valid_name(s, false), s)
	}
	bad := [?]string{"", "/", "/a", "a/", "a//b", ".", "..", "a/./b", "a/../b", "A", "a\\b", "a b", "a\x00", "a%2fb", ".soko", "a/.soko-stage", "é"}
	for s in bad {
		testing.expect(t, !valid_name(s, false), s)
	}
	testing.expect(t, valid_name("a/", true))
	testing.expect(t, valid_name("a/b/", true))
	for s in ([?]string{"", "/", "a", "a//", "//", "../", "a/../"}) {
		testing.expect(t, !valid_name(s, true), s)
	}
	long: [MAX_NAME + 1]u8
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	testing.expect(t, valid_name(string(long[:MAX_NAME]), false))
	testing.expect(t, !valid_name(string(long[:]), false))
	deep: [2 * (MAX_COMPONENTS + 1)]u8
	for i in 0 ..< len(deep) {
		deep[i] = i % 2 == 0 ? 'a' : '/'
	}
	testing.expect(t, valid_name(string(deep[:2 * MAX_COMPONENTS - 1]), false))
	testing.expect(t, !valid_name(string(deep[:2 * MAX_COMPONENTS + 1]), false))
}

@(test)
prefix_ownership_is_segment_exact :: proc(t: ^testing.T) {
	g := base_grant()
	testing.expect_value(t, admit(g, base_request(.Get, "a/x")), Decision.Allow)
	testing.expect_value(t, admit(g, base_request(.Get, "a/x/y")), Decision.Allow)
	testing.expect_value(t, admit(g, base_request(.Get, "ab/x")), Decision.Outside_Prefix)
	testing.expect_value(t, admit(g, base_request(.Get, "a")), Decision.Outside_Prefix)
	testing.expect_value(t, admit(g, base_request(.Get, "b/x")), Decision.Outside_Prefix)
	testing.expect_value(t, admit(g, base_request(.Get, "a/../b")), Decision.Bad_Name)
	testing.expect_value(t, admit(g, base_request(.List, "a/")), Decision.Allow)
	testing.expect_value(t, admit(g, base_request(.List, "a/b/")), Decision.Allow)
	testing.expect_value(t, admit(g, base_request(.List, "ab/")), Decision.Outside_Prefix)
	testing.expect_value(t, admit(g, base_request(.List, "a/b")), Decision.Bad_Name)
	g.prefix = "a"
	testing.expect_value(t, admit(g, base_request(.Get, "a/x")), Decision.Bad_Name)
}

@(test)
every_admission_condition_is_required :: proc(t: ^testing.T) {
	g := base_grant()
	g.live = false
	testing.expect_value(t, admit(g, base_request(.Head, "a/x")), Decision.Not_Live)
	g = base_grant()
	r := base_request(.Head, "a/x")
	r.owner = 8
	testing.expect_value(t, admit(g, r), Decision.Wrong_Owner)
	r = base_request(.Head, "a/x")
	r.generation = 4
	testing.expect_value(t, admit(g, r), Decision.Wrong_Generation)
	r = base_request(.Head, "a/x")
	r.bucket = "c"
	testing.expect_value(t, admit(g, r), Decision.Wrong_Bucket)
	for v in Verb {
		g.verbs = {}
		testing.expect_value(t, admit(g, base_request(v, v == .List ? "a/" : "a/x")), Decision.Verb_Denied)
		g.verbs = {v}
		testing.expect_value(t, admit(g, base_request(v, v == .List ? "a/" : "a/x")), Decision.Allow)
		for w in Verb {
			if w != v {
				testing.expect_value(t, admit(g, base_request(w, w == .List ? "a/" : "a/x")), Decision.Verb_Denied)
			}
		}
	}
}

@(test)
content_bound_is_exact :: proc(t: ^testing.T) {
	g := base_grant()
	r := base_request(.Put, "a/x")
	for n in ([?]int{0, 1, 9, 10}) {
		r.length = n
		testing.expect_value(t, admit(g, r), Decision.Allow)
	}
	r.length = 11
	testing.expect_value(t, admit(g, r), Decision.Too_Large)
	r.length = -1
	testing.expect_value(t, admit(g, r), Decision.Bad_Length)
	g.max_bytes = 1 << 30
	r.length = MAX_CONTENT
	testing.expect_value(t, admit(g, r), Decision.Allow)
	r.length = MAX_CONTENT + 1
	testing.expect_value(t, admit(g, r), Decision.Too_Large)
	r.length = max(int)
	testing.expect_value(t, admit(g, r), Decision.Too_Large)
	g.max_bytes = -5
	r.length = 0
	testing.expect_value(t, admit(g, r), Decision.Allow)
	r.length = 1
	testing.expect_value(t, admit(g, r), Decision.Too_Large)
	g = base_grant()
	r = base_request(.Get, "a/x")
	r.length = 1
	testing.expect_value(t, admit(g, r), Decision.Bad_Length)
}

@(test)
list_limit_is_bounded :: proc(t: ^testing.T) {
	g := base_grant()
	r := base_request(.List, "a/")
	for n in ([?]int{1, 2, 99, MAX_PAGE}) {
		r.limit = n
		testing.expect_value(t, admit(g, r), Decision.Allow)
	}
	for n in ([?]int{0, -1, MAX_PAGE + 1, max(int)}) {
		r.limit = n
		testing.expect_value(t, admit(g, r), Decision.Bad_Limit)
	}
	r = base_request(.Get, "a/x")
	r.limit = 1
	testing.expect_value(t, admit(g, r), Decision.Bad_Limit)
}

@(test)
grant_prefix_and_check_order_are_fixed :: proc(t: ^testing.T) {
	// A reserved or malformed grant prefix admits nothing.
	for p in ([?]string{".soko/", "a/.soko/", "A/", "a//", ""}) {
		g := base_grant()
		g.prefix = p
		testing.expect_value(t, admit(g, base_request(.Get, "a/x")), Decision.Bad_Name)
	}
	// A dead grant wins over every other failure.
	g := base_grant()
	g.live = false
	r := base_request(.Put, "../x")
	r.owner = 9
	r.generation = 9
	r.bucket = "z"
	r.length = -1
	testing.expect_value(t, admit(g, r), Decision.Not_Live)
	// Owner is checked before generation and generation before bucket.
	g = base_grant()
	testing.expect_value(t, admit(g, r), Decision.Wrong_Owner)
	r.owner = 7
	testing.expect_value(t, admit(g, r), Decision.Wrong_Generation)
	r.generation = 3
	testing.expect_value(t, admit(g, r), Decision.Wrong_Bucket)
	// Reserved staging names are never keys.
	testing.expect_value(t, admit(g, base_request(.Put, "a/.soko")), Decision.Bad_Name)
}

@(test)
stop_closes_the_attempt_and_one_start_only :: proc(t: ^testing.T) {
	g := base_grant()
	r := base_request(.Get, "a/x")
	a: Attempt
	testing.expect_value(t, start(&a, g, base_request(.Get, "ab/x")), Decision.Outside_Prefix)
	testing.expect_value(t, a.starts, 0)
	testing.expect_value(t, start(&a, g, r), Decision.Allow)
	testing.expect_value(t, a.starts, 1)
	testing.expect_value(t, start(&a, g, r), Decision.Already_Started)
	testing.expect_value(t, a.starts, 1)
	b: Attempt
	stop(&b)
	testing.expect_value(t, start(&b, g, r), Decision.Stopped)
	testing.expect_value(t, b.starts, 0)
	g.generation = 4
	r.generation = 4
	testing.expect_value(t, start(&b, g, r), Decision.Stopped)
}
