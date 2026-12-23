#+build darwin
package pdfinspect

import pdf "../../vendor/odin-pdf"

// Asks the system PDF library for the page count and one usable size per
// page. This runs only after `inspect` accepted the bytes, so encrypted and
// damaged input never reaches the library. Callers silence descriptor 2
// around this call because the framework logs on its own.
native_agrees :: proc(bytes: []u8, pages: int) -> bool {
	doc, facts := pdf.open_bytes(bytes, {text = false})
	if facts.status != .Ok {
		return false
	}
	defer pdf.close(&doc)
	if facts.page_count != u64(pages) {
		return false
	}
	for k in 1 ..= pages {
		crop, media, _, ok := pdf.geometry(doc, u32(k))
		if !ok {
			return false
		}
		if !(media.w > 0 && media.h > 0) || !(crop.w >= 0 && crop.h >= 0) {
			return false
		}
	}
	return true
}
