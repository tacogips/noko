package serviceapi

import sm "../servicemanifest"
import "core:strings"

// Plain discover JSON for the CLI. Stable ID order. Argument values and paths never
// appear. Keys and spellings match the GraphQL projection field for field. Optional
// bounds and choices are omitted here and null or empty there.

@(private)
write_string :: proc(b: ^strings.Builder, s: string) {
	hex := "0123456789abcdef"
	strings.write_byte(b, '"')
	for ch in transmute([]u8)s {
		switch ch {
		case '"': strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case:
			if ch < 0x20 {
				strings.write_string(b, `\u00`)
				strings.write_byte(b, hex[ch >> 4])
				strings.write_byte(b, hex[ch & 15])
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
write_digest :: proc(b: ^strings.Builder, d: sm.Digest) {
	h := hex_digest(d)
	strings.write_byte(b, '"')
	strings.write_string(b, string(h[:]))
	strings.write_byte(b, '"')
}

@(private)
write_scopes :: proc(b: ^strings.Builder, s: sm.Scopes) {
	strings.write_byte(b, '[')
	first := true
	for sc in sm.Scope {
		if sc not_in s {continue}
		if !first {strings.write_byte(b, ',')}
		first = false
		write_string(b, sm.scope_name(sc))
	}
	strings.write_byte(b, ']')
}

@(private)
write_u64 :: proc(b: ^strings.Builder, v: u64) {
	buf: [20]u8
	n := len(buf)
	x := v
	if x == 0 {
		n -= 1
		buf[n] = '0'
	}
	for x > 0 {
		n -= 1
		buf[n] = u8('0' + x % 10)
		x /= 10
	}
	strings.write_string(b, string(buf[n:]))
}

@(private)
write_bool :: proc(b: ^strings.Builder, v: bool) {
	strings.write_string(b, "true" if v else "false")
}

@(private)
write_argument :: proc(b: ^strings.Builder, a: sm.Arg_Spec) {
	strings.write_string(b, `{"name":`)
	write_string(b, a.name)
	strings.write_string(b, `,"type":`)
	write_string(b, arg_kind_name(a.kind))
	strings.write_string(b, `,"required":`)
	write_bool(b, a.required)
	strings.write_string(b, `,"repeatable":`)
	write_bool(b, a.repeatable)
	if has_bounds(a) {
		strings.write_string(b, `,"min":`)
		write_u64(b, a.min)
		strings.write_string(b, `,"max":`)
		write_u64(b, a.max)
	}
	if len(a.choices) > 0 {
		strings.write_string(b, `,"choices":[`)
		for ch, m in a.choices {
			if m > 0 {strings.write_byte(b, ',')}
			write_string(b, ch)
		}
		strings.write_byte(b, ']')
	}
	strings.write_byte(b, '}')
}

@(private)
write_row :: proc(b: ^strings.Builder, r: sm.Row) {
	strings.write_string(b, `{"id":`)
	write_string(b, r.id)
	strings.write_string(b, `,"version":`)
	write_u64(b, u64(r.version))
	strings.write_string(b, `,"kind":`)
	write_string(b, r.kind)
	strings.write_string(b, `,"origin":`)
	write_string(b, origin_name(r.origin))
	strings.write_string(b, `,"originDigest":`)
	write_digest(b, r.origin_digest)
	strings.write_string(b, `,"digest":`)
	write_digest(b, r.digest)
	strings.write_string(b, `,"requiredScopes":`)
	write_scopes(b, r.required)
	strings.write_string(b, `,"input":`)
	write_string(b, r.input)
	strings.write_string(b, `,"output":`)
	write_string(b, r.output)
	strings.write_string(b, `,"availability":`)
	write_string(b, availability_name(r.availability))
	strings.write_string(b, `,"reason":`)
	write_string(b, sm.availability_reason(r.availability))
	strings.write_string(b, `,"arguments":[`)
	for a, k in r.args {
		if k > 0 {strings.write_byte(b, ',')}
		write_argument(b, a)
	}
	strings.write_string(b, `]}`)
}

// Write the complete discover document, newline terminated. `rows` are positions in
// the catalog as returned by servicemanifest.discover and `effective` is the scope set
// that produced them. The caller owns the builder.
render_discover_json :: proc(b: ^strings.Builder, c: ^sm.Catalog, rows: []int, profile: string, effective: sm.Scopes) {
	strings.write_string(b, `{"revision":`)
	write_digest(b, c.revision)
	strings.write_string(b, `,"profile":`)
	write_string(b, profile)
	strings.write_string(b, `,"scopes":`)
	write_scopes(b, effective)
	strings.write_string(b, `,"rows":[`)
	for ri, n in rows {
		if n > 0 {strings.write_byte(b, ',')}
		write_row(b, c.rows[ri])
	}
	strings.write_string(b, "]}\n")
}
