package pdfwrite

// Page lists, rotation and AES padding arithmetic. The formulas of `turn` and
// `padded_len` are proved in proofs/Write.lean.

// One "N", "N-M" or "N-" item, starting at pos. `last` is 0 for an open end.
@(private)
list_item :: proc "contextless" (spec: string, pos: int) -> (first, last: u32, next: int, ok: bool) {
	number :: proc "contextless" (spec: string, pos: int) -> (v: u32, next: int, ok: bool) {
		k := pos
		if k >= len(spec) || spec[k] < '1' || spec[k] > '9' {
			return 0, pos, false
		}
		for k < len(spec) && spec[k] >= '0' && spec[k] <= '9' {
			v = v * 10 + u32(spec[k] - '0')
			if v > MAX_LIST_NUMBER {
				return 0, pos, false
			}
			k += 1
		}
		return v, k, true
	}
	k: int
	first, k = number(spec, pos) or_return
	last = first
	if k < len(spec) && spec[k] == '-' {
		k += 1
		if k >= len(spec) || spec[k] == ',' {
			last = 0
		} else {
			last, k = number(spec, k) or_return
			if last < first {
				return 0, 0, pos, false
			}
		}
	}
	return first, last, k, true
}

// The grammar of `--pages`, `--order` and one `--ranges` item list.
list_syntax :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 || len(spec) > MAX_LIST_BYTES {
		return false
	}
	pos := 0
	for {
		_, _, next, ok := list_item(spec, pos)
		if !ok {
			return false
		}
		if next == len(spec) {
			return true
		}
		if spec[next] != ',' || next + 1 >= len(spec) {
			return false
		}
		pos = next + 1
	}
}

// Appends the zero-based pages of `spec` in the order written. A page beyond
// `count` and a repeated page are refused.
list_resolve :: proc(spec: string, count: u32, out: ^[dynamic]u32) -> Failure {
	if !list_syntax(spec) {
		return Fault{status = .Usage, code = "page-list"}
	}
	if count > MAX_PAGES {
		return limited("pages")
	}
	seen: [(MAX_PAGES + 63) / 64]u64
	pos := 0
	for pos < len(spec) {
		first, last, next, _ := list_item(spec, pos)
		if last == 0 {
			last = count
		}
		if first > count || last > count {
			return Fault{status = .Usage, code = "page-range"}
		}
		for p in first ..= last {
			i := p - 1
			if seen[i / 64] & (u64(1) << (i % 64)) != 0 {
				return Fault{status = .Usage, code = "page-duplicate"}
			}
			seen[i / 64] |= u64(1) << (i % 64)
			if !push(out, i) {
				return no_memory()
			}
		}
		pos = next + 1
	}
	return nil
}

// The new /Rotate value. `old` must be a multiple of 90; no step overflows.
turn :: proc "contextless" (old: i64, delta: i32) -> (v: i64, ok: bool) {
	r := old %% 360
	if r %% 90 != 0 {
		return 0, false
	}
	return (r + i64(delta) + 360) % 360, true
}

// Length of PKCS#7 padded data of n plain bytes.
padded_len :: proc "contextless" (n: int) -> int {
	return n - n % 16 + 16
}
