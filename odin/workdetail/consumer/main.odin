// Independent external consumer of the public decisions of odin/workdetail.
// It reassembles a sequence from successive pages exactly as a client of the
// loopback query would and exits 1 on the first violation. It imports only the
// public package.
package main

import "core:fmt"
import "core:os"
import wd "../"

fail :: proc(what: string) -> ! {
	fmt.eprintln("consumer failure:", what)
	os.exit(1)
}

main :: proc() {
	if _, ok := wd.profile_parse("show"); !ok {fail("show profile")}
	if p, ok := wd.profile_parse("lanes"); !ok || wd.root_of(p) != "workLanes" {fail("lanes profile")}
	if _, ok := wd.profile_parse("both"); ok {fail("combined profile")}
	for total in 0 ..< 40 {
		for limit in i64(1) ..= i64(wd.PAGE_LIMIT) {
			seen := 0
			offset := i64(0)
			for {
				page := wd.slice_of(offset, limit, total)
				if page.total != total || page.start != min(int(offset), total) {fail("page window")}
				if page.shown > int(limit) || page.shown > wd.PAGE_LIMIT {fail("page bound")}
				if page.start != seen {fail("pages leave a gap or overlap")}
				seen += page.shown
				if page.truncated != (seen < total) {fail("truncation flag")}
				if !page.truncated {break}
				offset += i64(page.shown)
			}
			if seen != total {fail("reassembly")}
		}
	}
	if wd.page_ok(0, 7) || wd.page_ok(-1, 1) || wd.page_ok(0, 0) {fail("invalid page admitted")}
	if v, ok := wd.parse_u64("18446744073709551615"); !ok || v != max(u64) {fail("max version")}
	if _, ok := wd.parse_u64("18446744073709551616"); ok {fail("version overflow")}
	if wd.guard_ok(true, 1, 2) || !wd.guard_ok(true, 2, 2) || !wd.guard_ok(false, 1, 2) {fail("guard")}
	if wd.grant(.Show, true, true, true, "workLanes", 0, 2, false, true, true, 0) {fail("cross profile grant")}
	fmt.println("workdetail consumer ok")
}
