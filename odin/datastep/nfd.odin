package datastep

import "core:unicode/utf8"

@(private)
combining_class :: proc "contextless" (r: rune) -> u8 {
	low, high := 0, len(CCC_LO)
	for low < high {
		mid := low + (high-low)/2
		switch {
		case u32(r) < CCC_LO[mid]: high = mid
		case u32(r) > CCC_HI[mid]: low = mid+1
		case: return CCC_CLASS[mid]
		}
	}
	return 0
}

// Appends the full canonical decomposition of r.
@(private)
decompose :: proc(out: ^[dynamic]rune, r: rune) -> bool {
	if r >= 0xAC00 && r <= 0xD7A3 {
		s := int(r) - 0xAC00
		parts := [3]rune{rune(0x1100 + s/588), rune(0x1161 + (s%588)/28), rune(0x11A7 + s%28)}
		for part in parts[:3 if s%28 != 0 else 2] {
			if _, err := append(out, part); err != nil {return false}
		}
		return true
	}
	low, high := 0, len(NFD_KEYS)
	for low < high {
		mid := low + (high-low)/2
		switch {
		case u32(r) < NFD_KEYS[mid]: high = mid
		case u32(r) > NFD_KEYS[mid]: low = mid+1
		case:
			for k in NFD_AT[mid] ..< NFD_AT[mid+1] {
				if _, err := append(out, rune(NFD_POOL[k])); err != nil {return false}
			}
			return true
		}
	}
	_, err := append(out, r)
	return err == nil
}

// Canonical ordering of one run of non-starters. Stable, by counting classes, so
// a long run costs linear time.
@(private)
order_run :: proc(run, scratch: []rune) {
	at: [257]int
	for r in run {at[int(combining_class(r))+1] += 1}
	for i in 1 ..< len(at) {at[i] += at[i-1]}
	for r in run {
		c := int(combining_class(r))
		scratch[at[c]] = r
		at[c] += 1
	}
	copy(run, scratch[:len(run)])
}

// The NFD form of valid UTF-8. ASCII is returned unchanged.
@(private)
nfd_of :: proc(w: ^Work, s: string) -> (string, Reason) {
	ascii := true
	for i in 0 ..< len(s) {
		if s[i] >= 0x80 {ascii = false; break}
	}
	if r := tick_bytes(w, len(s)); r != .None {return "", r}
	if ascii {return s, .None}
	runes, err := make([dynamic]rune, 0, len(s), w.a)
	if err != nil {return "", .Out_Of_Memory}
	for r in s {
		if !decompose(&runes, r) {return "", .Out_Of_Memory}
	}
	scratch, serr := make([]rune, len(runes), w.a)
	if serr != nil {return "", .Out_Of_Memory}
	start := 0
	for i in 0 ..= len(runes) {
		if i < len(runes) && combining_class(runes[i]) != 0 {continue}
		if i-start > 1 {
			if r := tick(w, 1 + (i-start)/16); r != .None {return "", r}
			order_run(runes[start:i], scratch)
		}
		start = i+1
	}
	out, oerr := make([dynamic]u8, 0, len(runes)*4, w.a)
	if oerr != nil {return "", .Out_Of_Memory}
	for r in runes {
		bytes, width := utf8.encode_rune(r)
		if !append_text(&out, string(bytes[:width])) {return "", .Out_Of_Memory}
	}
	return string(out[:]), .None
}

// NFD of one string value, computed once.
@(private)
value_nfd :: proc(w: ^Work, v: ^Value) -> (string, Reason) {
	if !v.has_nfd {
		text, r := nfd_of(w, v.text)
		if r != .None {return "", r}
		v.nfd, v.has_nfd = text, true
	}
	return v.nfd, .None
}

// The members of an object keyed by NFD, in byte order. Keys that become equal
// are refused.
@(private)
ensure_canon :: proc(w: ^Work, v: ^Value) -> Reason {
	if v.canon != nil || len(v.members) == 0 {return .None}
	ascii := true
	for m in v.members {
		for i in 0 ..< len(m.key) {
			if m.key[i] >= 0x80 {ascii = false}
		}
	}
	if ascii {
		if r := tick(w, len(v.members)); r != .None {return r}
		v.canon = v.members
		return .None
	}
	canon, err := make([]Member, len(v.members), w.a)
	if err != nil {return .Out_Of_Memory}
	for m, i in v.members {
		key, r := nfd_of(w, m.key)
		if r != .None {return r}
		canon[i] = {key, m.value}
	}
	if !sort_members(canon) {return .Input}
	v.canon = canon
	return .None
}

// Refuses canonically equal keys anywhere below v.
@(private)
check_keys :: proc(w: ^Work, v: ^Value) -> Reason {
	if v.checked {return .None}
	if r := tick(w); r != .None {return r}
	switch v.kind {
	case .Object:
		if r := ensure_canon(w, v); r != .None {return r}
		for m in v.members {
			if r := check_keys(w, m.value); r != .None {return r}
		}
	case .Array:
		for item in v.items {
			if r := check_keys(w, item); r != .None {return r}
		}
	case .Null, .False, .True, .Number, .String:
	}
	v.checked = true
	return .None
}
