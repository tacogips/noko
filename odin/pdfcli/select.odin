package pdfcli

// `--pages` grammar, duplicate rule and resolution (design section 6).
//
//   SPEC = ITEM *("," ITEM)
//   ITEM = NUM / NUM "-" NUM / NUM "-"
//   NUM  = %x31-39 *5DIGIT          ; 1 to 6 digits, no leading zero, 1 ..= 100 000
//
// Everything is pure, allocation-free and "contextless". The selection is never
// expanded into an array: `selected_page` walks the closed ranges.

// Reads a NUM from s: 1 to 6 digits, no leading zero, value 1 ..= 100 000.
// At most six digits keep the value below 10^6, so u32 cannot overflow.
@(private)
read_page :: proc "contextless" (s: string) -> (v: u32, ok: bool) {
	if len(s) == 0 || len(s) > MAX_PAGE_DIGITS || s[0] < '1' || s[0] > '9' {
		return 0, false
	}
	for k in 0 ..< len(s) {
		c := s[k]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + u32(c - '0')
	}
	if v > MAX_DOC_PAGES {
		return 0, false
	}
	return v, true
}

@(private)
parse_item :: proc "contextless" (w: string) -> (r: Range, ok: bool) {
	dash := -1
	for k in 0 ..< len(w) {
		if w[k] == '-' {
			if dash >= 0 {
				return {}, false // two dashes
			}
			dash = k
		}
	}
	if dash < 0 {
		n, good := read_page(w)
		if !good {
			return {}, false
		}
		return Range{n, n}, true
	}
	first, good := read_page(w[:dash])
	if !good {
		return {}, false
	}
	tail := w[dash + 1:]
	if len(tail) == 0 {
		return Range{first, 0}, true // open end
	}
	last, good_last := read_page(tail)
	if !good_last || first > last {
		return {}, false
	}
	return Range{first, last}, true
}

// End of a range with the open end read as the largest page.
@(private)
range_end :: proc "contextless" (r: Range) -> u32 {
	return r.last if r.last != 0 else MAX_DOC_PAGES
}

@(private)
ranges_meet :: proc "contextless" (a, b: Range) -> bool {
	return a.first <= range_end(b) && b.first <= range_end(a)
}

// None, Pages_Invalid or Pages_Duplicate. Invalid is decided for the whole
// list before any overlap is looked at.
parse_pages :: proc "contextless" (spec: string) -> (sel: Selection, stop: Stop) {
	if len(spec) == 0 || len(spec) > MAX_SPEC_BYTES {
		return {}, .Pages_Invalid
	}
	count := 0
	start := 0
	for k in 0 ..= len(spec) {
		if k < len(spec) && spec[k] != ',' {
			c := spec[k]
			if (c < '0' || c > '9') && c != '-' {
				return {}, .Pages_Invalid
			}
			continue
		}
		if count >= MAX_SPEC_ITEMS {
			return {}, .Pages_Invalid
		}
		r, ok := parse_item(spec[start:k])
		if !ok {
			return {}, .Pages_Invalid
		}
		sel.items[count] = r
		count += 1
		start = k + 1
	}
	sel.count = u8(count)
	for i in 0 ..< count {
		for j in i + 1 ..< count {
			if ranges_meet(sel.items[i], sel.items[j]) {
				return {}, .Pages_Duplicate
			}
		}
	}
	return sel, .None
}

// Does the selection satisfy the machine guard (design section 13, R4)?
// `all` carries no items; otherwise 1 ..= 32 well-formed pairwise disjoint items.
selection_ok :: proc "contextless" (sel: Selection) -> bool {
	if sel.all {
		return sel.count == 0
	}
	if sel.count < 1 || sel.count > MAX_SPEC_ITEMS {
		return false
	}
	for i in 0 ..< int(sel.count) {
		r := sel.items[i]
		if r.first < 1 || r.first > MAX_DOC_PAGES {
			return false
		}
		if r.last != 0 && (r.last < r.first || r.last > MAX_DOC_PAGES) {
			return false
		}
		for j in i + 1 ..< int(sel.count) {
			if ranges_meet(r, sel.items[j]) {
				return false
			}
		}
	}
	return true
}

// Requires 1 <= page_count <= MAX_DOC_PAGES. Stops: None, Page_Out_Of_Range,
// Selection_Too_Large. The total is at most 32 * 100 000 and fits u32.
resolve :: proc "contextless" (sel: Selection, page_count: u32) -> (r: Resolved, stop: Stop) {
	if sel.all {
		r.count = 1
		r.items[0] = Range{1, page_count}
		r.total = page_count
	} else {
		r.count = sel.count
		for i in 0 ..< int(sel.count) {
			it := sel.items[i]
			if it.first > page_count || (it.last != 0 && it.last > page_count) {
				return {}, .Page_Out_Of_Range
			}
			last := it.last if it.last != 0 else page_count
			r.items[i] = Range{it.first, last}
			r.total += last - it.first + 1
		}
	}
	if r.total > MAX_SELECTED_PAGES {
		return {}, .Selection_Too_Large
	}
	return r, .None
}

// The k-th page in output order, k in 0 ..< total.
selected_page :: proc "contextless" (r: Resolved, k: u32) -> (page: u32, ok: bool) {
	left := k
	for i in 0 ..< int(r.count) {
		it := r.items[i]
		span := it.last - it.first + 1
		if left < span {
			return it.first + left, true
		}
		left -= span
	}
	return 0, false
}

// 1 to 8 ASCII digits, no leading zero, value 1 ..= MAX_TEXT_BYTES.
// Eight digits cannot overflow u64.
parse_text_limit :: proc "contextless" (s: string) -> (v: u64, ok: bool) {
	if len(s) == 0 || len(s) > 8 || s[0] < '1' || s[0] > '9' {
		return 0, false
	}
	for k in 0 ..< len(s) {
		c := s[k]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + u64(c - '0')
	}
	if v > MAX_TEXT_BYTES {
		return 0, false
	}
	return v, true
}

// "%PDF-" starting within the first 1024 bytes.
has_pdf_header :: proc "contextless" (bytes: []u8) -> bool {
	n := min(len(bytes), HEADER_WINDOW)
	for k in 0 ..< n {
		if k + 5 > len(bytes) {
			return false
		}
		if bytes[k] == '%' && bytes[k + 1] == 'P' && bytes[k + 2] == 'D' && bytes[k + 3] == 'F' && bytes[k + 4] == '-' {
			return true
		}
	}
	return false
}
