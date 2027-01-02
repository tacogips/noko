package datastep

import "core:unicode/utf8"

@(private)
Utterance_Boundary :: struct {source, normalized: int}

@(private)
utterance_lookup :: proc "contextless" (keys: []u32, key: u32) -> int {
	lo, hi := 0, len(keys)
	for lo < hi {
		i := lo+(hi-lo)/2
		if keys[i] == key {return i}
		if keys[i] < key {lo = i+1} else {hi = i}
	}
	return -1
}

@(private)
utterance_case :: proc "contextless" (c: rune, fold: bool) -> (first, second: rune) {
	lo, hi := 0, len(UT_LOWER)
	if fold {hi = len(UT_FOLD)}
	for lo < hi {
		i := lo+(hi-lo)/2
		key := UT_FOLD[i][0] if fold else UT_LOWER[i][0]
		if key == u32(c) {
			if fold {return rune(UT_FOLD[i][1]), 0}
			return rune(UT_LOWER[i][1]), rune(UT_LOWER[i][2])
		}
		if key < u32(c) {lo = i+1} else {hi = i}
	}
	return c, 0
}

@(private)
utterance_class :: proc "contextless" (c: rune) -> u32 {
	lo, hi := 0, len(UT_CLASS)
	for lo < hi {
		i := lo+(hi-lo)/2
		low, high := UT_CLASS[i][0], UT_CLASS[i][1]
		if u32(c) < low {hi = i} else if u32(c) > high {lo = i+1} else {return UT_CLASS[i][2]}
	}
	return 0
}

@(private)
utterance_space :: proc "contextless" (c: rune) -> bool {
	switch c {
	case 0x09..=0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000..=0x200B, 0x2028,0x2029,0x202F,0x205F,0x3000:
		return true
	}
	return false
}

@(private)
utterance_kana :: proc "contextless" (c: rune) -> rune {
	if c >= 0x30A1 && c <= 0x30F6 || c >= 0x30FD && c <= 0x30FE {return c-0x60}
	return c
}

@(private)
utterance_compose :: proc "contextless" (a, b: rune) -> rune {
	if a >= 0x1100 && a <= 0x1112 && b >= 0x1161 && b <= 0x1175 {
		return 0xAC00+((a-0x1100)*21+b-0x1161)*28
	}
	if a >= 0xAC00 && a <= 0xD7A3 && (a-0xAC00)%28 == 0 && b >= 0x11A8 && b <= 0x11C2 {
		return a+b-0x11A7
	}
	lo, hi := 0, len(UT_COMPOSE)
	for lo < hi {
		i := lo+(hi-lo)/2
		x, y, z := UT_COMPOSE[i][0], UT_COMPOSE[i][1], UT_COMPOSE[i][2]
		if x == u32(a) && y == u32(b) {return rune(z)}
		if x < u32(a) || x == u32(a) && y < u32(b) {lo = i+1} else {hi = i}
	}
	return 0
}

@(private)
Utterance_Normalizer :: struct {
	runes, scratch: [dynamic]rune,
}

@(private)
utterance_nfkc :: proc(w: ^Work, scratch: ^Utterance_Normalizer, text: string) -> (normalized: []rune, r: Reason) {
	clear(&scratch.runes)
	for c in text {
		tick(w) or_return
		if c >= 0xAC00 && c <= 0xD7A3 {
			if !decompose(&scratch.runes, c) {return nil, .Out_Of_Memory}
			continue
		}
		at := utterance_lookup(UT_COMPAT_KEYS[:], u32(c))
		if at < 0 {
			if _, err := append(&scratch.runes, c); err != nil {return nil, .Out_Of_Memory}
		} else {
			for part in UT_COMPAT_POOL[UT_COMPAT_AT[at]:UT_COMPAT_AT[at+1]] {
				tick(w) or_return
				if _, err := append(&scratch.runes, rune(part)); err != nil {return nil, .Out_Of_Memory}
			}
		}
	}
	values := scratch.runes[:]
	start := 0
	for i in 0..=len(values) {
		tick(w) or_return
		if i < len(values) && combining_class(values[i]) != 0 {continue}
		if i-start > 1 {
			tick(w, 256+3*(i-start)) or_return
			if err := resize(&scratch.scratch, i-start); err != nil {return nil, .Out_Of_Memory}
			order_run(values[start:i], scratch.scratch[:])
		}
		start = i+1
	}
	starter, n := -1, 0
	previous: u8
	for c in values {
		tick(w) or_return
		class := combining_class(c)
		if starter >= 0 && (previous == 0 || previous < class) {
			composed := utterance_compose(values[starter], c)
			if composed != 0 {
				values[starter] = composed
				continue
			}
		}
		if class == 0 {starter = n}
		previous = class
		values[n] = c
		n += 1
	}
	return values[:n], .None
}

@(private)
utterance_append :: proc(out: ^[dynamic]u8, c: rune) -> Reason {
	bytes, count := utf8.encode_rune(c)
	if !append_text(out, string(bytes[:count])) {return .Out_Of_Memory}
	return .None
}

@(private)
utterance_normalize :: proc(w: ^Work, text: string, max_clusters: int, boundaries: ^[dynamic]Utterance_Boundary = nil) -> (s: string, r: Reason) {
	out, e1 := make([dynamic]u8, 0, len(text), w.a)
	runes, e2 := make([dynamic]rune, 0, 32, w.a)
	scratch, e3 := make([dynamic]rune, 0, 32, w.a)
	if e1 != nil || e2 != nil || e3 != nil {return "", .Out_Of_Memory}
	normalizer := Utterance_Normalizer{runes, scratch}
	it := utf8.decode_grapheme_iterator_make(text)
	count, source := 0, 0
	for cluster, _ in utf8.decode_grapheme_iterate(&it) {
		tick_bytes(w, len(cluster)) or_return
		count += 1
		if count > max_clusters {return "", .Limit}
		values := utterance_nfkc(w, &normalizer, cluster) or_return
		for c in values {
			tick(w) or_return
			a, b := utterance_case(utterance_kana(c), false)
			for lowered in ([2]rune{a, b}) {
				if lowered != 0 && !utterance_space(lowered) && utterance_class(lowered)&3 == 0 {
					utterance_append(&out, lowered) or_return
				}
			}
		}
		source += len(cluster)
		if boundaries != nil {
			if _, err := append(boundaries, Utterance_Boundary{source, len(out)}); err != nil {return "", .Out_Of_Memory}
		}
	}
	return string(out[:]), .None
}

@(private)
utterance_pattern_text :: proc(w: ^Work, text: string) -> (pattern: string, r: Reason) {
	if len(text) == 0 {return "", .Config}
	if len(text) > 8192 {return "", .Limit}
	it := utf8.decode_grapheme_iterator_make(text)
	n := 0
	for cluster, _ in utf8.decode_grapheme_iterate(&it) {
		tick_bytes(w, len(cluster)) or_return
		n += 1
		if n > 256 {return "", .Limit}
	}
	strip, e1 := make([dynamic]u8, 0, len(text), w.a)
	runes, e2 := make([dynamic]rune, 0, len(text), w.a)
	scratch, e3 := make([dynamic]rune, 0, 32, w.a)
	out, e4 := make([dynamic]u8, 0, len(text), w.a)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil {return "", .Out_Of_Memory}
	for c in text {
		tick(w) or_return
		switch c {
		case '、','。','・','！','？','，','．','「','」':
		case: utterance_append(&strip, c) or_return
		}
	}
	normalizer := Utterance_Normalizer{runes, scratch}
	values := utterance_nfkc(w, &normalizer, string(strip[:])) or_return
	for c in values {
		tick(w) or_return
		if !utterance_space(c) {utterance_append(&out, utterance_kana(c)) or_return}
		if len(out) > 8192 {return "", .Limit}
	}
	return string(out[:]), .None
}

@(private)
utterance_trim :: proc(w: ^Work, text: string) -> (out: string, r: Reason) {
	first, last := -1, 0
	for c, i in text {
		tick(w) or_return
		if !utterance_space(c) && utterance_class(c)&1 == 0 {
			if first < 0 {first = i}
			last = i+utf8.rune_size(c)
		}
	}
	if first < 0 {return "", .None}
	return text[first:last], .None
}
