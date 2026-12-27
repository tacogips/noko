#+build darwin
package researchcli

import rs "../research"
import store "../research/store"

@(private)
list_page :: proc(dir: Dir, owner: u64, request: rs.Page_Request) -> int {
	page, err := store.read_page(dir.path, {dir.device, dir.ino}, owner, request)
	if err == .Stale_Page {return fail("research page changed; restart listing")}
	if err != .None {return fail(load_problem(err))}
	defer store.page_release(&page)
	out := out_make(context.allocator)
	defer out_release(&out)
	render_page(&out, page.rows[:page.used], page.next)
	if out.failed {return fail("research page output failed")}
	if !write_fd(1, out_string(&out)) {return fail("research page output failed")}
	return 0
}
