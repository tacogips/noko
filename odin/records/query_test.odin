#+test
package records

import "core:testing"
import "core:unicode/utf8"

// An independent reference for the pattern language. It shares no parser,
// state machine or budget logic with pattern.odin. Patterns are generated as
// grammar trees, rendered to text for the production entry points and decided
// by trying every start and every legal repetition count over scalar arrays.

// Mode 0 is one occurrence, 1 is plus, 2 is star and 3 is question mark.
@(private = "file")
Ref_Atom :: struct {
	r:    rune,
	mode: int,
}

@(private = "file")
Ref_Branch :: struct {
	front: bool,
	back:  bool,
	n:     int,
	atoms: [2]Ref_Atom,
}

@(private = "file")
Ref_Text :: struct {
	n: int,
	r: [3]rune,
}

@(private = "file")
ALPHABET :: [3]rune{'a', '日', '\n'}

// Does the atom list match text[pos:end] for some end, with the end anchor
// checked directly against the scalar array?
@(private = "file")
ref_rest :: proc(atoms: []Ref_Atom, text: []rune, pos: int, back: bool) -> bool {
	if len(atoms) == 0 {
		return !back || pos == len(text) || text[pos] == '\n'
	}
	a := atoms[0]
	lo, hi := 1, 1
	switch a.mode {
	case 1:
		lo, hi = 1, len(text)
	case 2:
		lo, hi = 0, len(text)
	case 3:
		lo, hi = 0, 1
	}
	for count in lo ..= hi {
		if pos + count > len(text) {
			break
		}
		same := true
		for k in 0 ..< count {
			if text[pos + k] != a.r {
				same = false
				break
			}
		}
		if same && ref_rest(atoms[1:], text, pos + count, back) {
			return true
		}
	}
	return false
}

@(private = "file")
ref_matches :: proc(b: ^Ref_Branch, text: []rune) -> bool {
	atoms := b.atoms[:b.n]
	for start in 0 ..= len(text) {
		if b.front && start != 0 && text[start - 1] != '\n' {
			continue
		}
		if ref_rest(atoms, text, start, b.back) {
			return true
		}
	}
	return false
}

@(private = "file")
render_branch :: proc(b: ^Ref_Branch, out: ^[dynamic]u8) {
	if b.front {
		append(out, '^')
	}
	for i in 0 ..< b.n {
		enc, w := utf8.encode_rune(b.atoms[i].r)
		append(out, ..enc[:w])
		switch b.atoms[i].mode {
		case 1:
			append(out, '+')
		case 2:
			append(out, '*')
		case 3:
			append(out, '?')
		}
	}
	if b.back {
		append(out, '$')
	}
}

// Every text of length zero to three over the alphabet: 40 texts.
@(private = "file")
gen_texts :: proc(out: ^[dynamic]Ref_Text) {
	alphabet := ALPHABET
	for n in 0 ..= 3 {
		count := 1
		for _ in 0 ..< n {
			count *= 3
		}
		for code in 0 ..< count {
			tx := Ref_Text {
				n = n,
			}
			c := code
			for k in 0 ..< n {
				tx.r[k] = alphabet[c % 3]
				c /= 3
			}
			append(out, tx)
		}
	}
}

// Every branch of at most max_atoms atoms, all four modes and anchor
// combinations. The bare empty branch is not a pattern and is excluded.
@(private = "file")
gen_branches :: proc(max_atoms: int, out: ^[dynamic]Ref_Branch) {
	alphabet := ALPHABET
	for front in ([2]bool{false, true}) {
		for back in ([2]bool{false, true}) {
			for n in 0 ..= max_atoms {
				if n == 0 && !front && !back {
					continue
				}
				count := 1
				for _ in 0 ..< n {
					count *= 12
				}
				for code in 0 ..< count {
					b := Ref_Branch {
						front = front,
						back  = back,
						n     = n,
					}
					c := code
					for k in 0 ..< n {
						b.atoms[k] = Ref_Atom {
							r    = alphabet[c % 12 / 4],
							mode = c % 4,
						}
						c /= 12
					}
					append(out, b)
				}
			}
		}
	}
}

@(private = "file")
row_key :: proc(i: int) -> string {
	k := make([]u8, 3, context.temp_allocator)
	k[0] = 't'
	k[1] = u8('0' + i / 10)
	k[2] = u8('0' + i % 10)
	return string(k)
}

// Store each text as one JSON string row. LF is escaped as in stored JSON.
@(private = "file")
load_texts :: proc(t: ^testing.T, s: ^Store, texts: []Ref_Text) {
	for tx, i in texts {
		val := make([dynamic]u8, context.temp_allocator)
		append(&val, '"')
		for k in 0 ..< tx.n {
			if tx.r[k] == '\n' {
				append(&val, '\\', 'n')
				continue
			}
			enc, w := utf8.encode_rune(tx.r[k])
			append(&val, ..enc[:w])
		}
		append(&val, '"')
		_, err := apply(s, "w", .Ordinary, row_key(i), .Set, 0, string(val[:]), "t")
		testing.expect_value(t, err, Error.None)
	}
	free_all(context.temp_allocator)
}

@(private = "file")
keys_join :: proc(keys: []string) -> string {
	b := make([dynamic]u8, context.temp_allocator)
	for k, i in keys {
		if i > 0 {
			append(&b, ',')
		}
		append(&b, ..transmute([]u8)k)
	}
	return string(b[:])
}

// Compare one pattern of one or two branches over every text. Returns the
// number of disagreements, zero or one.
@(private = "file")
compare :: proc(t: ^testing.T, s: ^Store, texts: []Ref_Text, bs: []Ref_Branch, shown: ^int) -> int {
	defer free_all(context.temp_allocator)
	pat := make([dynamic]u8, context.temp_allocator)
	atoms := 0
	for i in 0 ..< len(bs) {
		if i > 0 {
			append(&pat, '|')
		}
		render_branch(&bs[i], &pat)
		atoms += bs[i].n
	}
	pattern := string(pat[:])
	alts, perr := parse_pattern(pattern, context.temp_allocator)
	if perr != .None || len(alts) != len(bs) {
		if shown^ < 8 {
			shown^ += 1
			testing.expectf(t, false, "pattern %q rejected: %v with %d alts", pattern, perr, len(alts))
		}
		return 1
	}
	r := query(s, "w", alts, default_budget(), context.temp_allocator)
	want := make([dynamic]string, context.temp_allocator)
	// The design bound (N + 1)(A + 2B) per row, summed over the rows.
	bound := 0
	for i in 0 ..< len(texts) {
		tx := texts[i]
		bound += (tx.n + 1) * (atoms + 2 * len(bs))
		for j in 0 ..< len(bs) {
			if ref_matches(&bs[j], tx.r[:tx.n]) {
				append(&want, row_key(i))
				break
			}
		}
	}
	got := keys_join(r.keys)
	expected := keys_join(want[:])
	ok := r.complete && r.reason == .None && got == expected && r.visited == len(texts) && r.steps <= bound
	if !ok && shown^ < 8 {
		shown^ += 1
		testing.expectf(
			t,
			false,
			"pattern %q: want %q got %q complete %v reason %v steps %d bound %d",
			pattern,
			expected,
			got,
			r.complete,
			r.reason,
			r.steps,
			bound,
		)
	}
	return 0 if ok else 1
}

@(test)
oracle_agrees_on_every_single_branch_of_up_to_two_atoms :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	texts := make([dynamic]Ref_Text)
	defer delete(texts)
	gen_texts(&texts)
	testing.expect_value(t, len(texts), 40)
	load_texts(t, &s, texts[:])
	branches := make([dynamic]Ref_Branch)
	defer delete(branches)
	gen_branches(2, &branches)
	// 1 + 12 + 144 atom lists times four anchor combinations, less the bare
	// empty branch.
	testing.expect_value(t, len(branches), 157 * 4 - 1)
	bad, shown := 0, 0
	for i in 0 ..< len(branches) {
		one := [1]Ref_Branch{branches[i]}
		bad += compare(t, &s, texts[:], one[:], &shown)
	}
	testing.expect_value(t, bad, 0)
}

@(test)
oracle_agrees_on_every_ordered_pair_of_short_branches :: proc(t: ^testing.T) {
	s: Store
	defer destroy(&s)
	texts := make([dynamic]Ref_Text)
	defer delete(texts)
	gen_texts(&texts)
	load_texts(t, &s, texts[:])
	branches := make([dynamic]Ref_Branch)
	defer delete(branches)
	gen_branches(1, &branches)
	// 1 + 12 atom lists times four anchor combinations, less the bare empty.
	testing.expect_value(t, len(branches), 13 * 4 - 1)
	bad, shown := 0, 0
	for i in 0 ..< len(branches) {
		for j in 0 ..< len(branches) {
			pair := [2]Ref_Branch{branches[i], branches[j]}
			bad += compare(t, &s, texts[:], pair[:], &shown)
		}
	}
	testing.expect_value(t, bad, 0)
}
