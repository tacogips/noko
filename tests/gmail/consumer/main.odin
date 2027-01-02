// External consumer of the public Gmail API. It lives outside the package and
// uses only exported names: the parser, the admission decision, the typed page
// decisions and the stable digest. It prints one line and exits nonzero on any
// mismatch.
package main

import gm "../../../odin/connectors/gmail"
import "core:fmt"
import "core:os"

fail :: proc(what: string) {
	fmt.eprintln("consumer failed:", what)
	os.exit(1)
}

main :: proc() {
	req, st := gm.parse({"collect", "--account", "acct1", "--q", "x"})
	if st != .Ok || req.op != .Collect {fail("parse")}
	grants := [?]gm.Grant {
		{account = "acct1", op = .Collect, readonly = true, expires = 10, store_write = true},
		{account = "acct1", op = .Messages_List, readonly = true, expires = 10},
		{account = "acct1", op = .Message_Get, readonly = true, expires = 10},
	}
	ctx := gm.Context{principal = "p", grants = grants[:], now = 5}
	if gm.admit(&ctx, req, true) != .Ok {fail("admit")}
	ctx.now = 10
	if gm.admit(&ctx, req, true) != .Denied {fail("expiry")}
	if gm.admit(nil, req, true) != .Denied {fail("nil context")}

	c := gm.collection_make(context.allocator)
	defer gm.collection_destroy(&c)
	if gm.page_admit(&c, .Granted, false) != .Ok {fail("admit page")}
	items := [?]gm.Item{{"a", "t", "s"}, {"a", "t", "s"}, {"b", "t", "s"}}
	if gm.page_commit(&c, gm.Page{gen = 0, cursor = "", items = items[:], next = "p2"}, .Granted, false) != .Ok {fail("commit")}
	if len(c.rows) != 2 || c.gen != 1 || c.cursor != "p2" {fail("state")}
	if gm.page_commit(&c, gm.Page{gen = 0, cursor = "", items = items[:], next = "p3"}, .Granted, false) != .Stale {fail("stale")}
	text := gm.digest(&c, context.allocator)
	defer delete(text)
	if text != `{"threads":1,"messages":2,"complete":false,"items":[{"id":"a","threadId":"t","snippet":"s"},{"id":"b","threadId":"t","snippet":"s"}]}` {fail("digest")}
	fmt.println("gmail consumer ok")
}
