package runhost

// Pure argv grammar for the durable catalog alternative (docs/migration/
// noko-catalog-durable.md). `--catalog-snapshot AUTHORITY/ID/SEQ` replaces the
// FILE operand of `workflow run`. `--param K=V` and `--allow-dependency ID`
// are collected into the request on that start and on resume. Names, values
// and IDs borrow argv. Nothing is opened and no value is echoed on refusal.

import ph "../planhost"
import "core:unicode/utf8"

HELP_RUN_CATALOG :: "usage: noko workflow run --store ROOT --run-id ID --catalog-snapshot AUTHORITY/ID/SEQ [--max-steps N] [--deadline-ms N] [--param K=V ...] [--allow-dependency ID ...] [GRANT]\n"
HELP_RESUME_CATALOG :: "usage: noko workflow resume --store ROOT --run-id ID [--param K=V ...] [--allow-dependency ID ...] [GRANT]\n"

CATALOG_OPTION :: "--catalog-snapshot"
CATALOG_TOKEN_MAX :: 32 + 1 + CATALOG_MAX_ID_BYTES + 1 + 19

@(private)
hex_nibble :: proc "contextless" (c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

// Canonical form only. Lowercase hexadecimal, a nonzero authority and an
// unpadded positive sequence, so one key has one spelling.
catalog_token_parse :: proc(s: string) -> (c: Catalog_Coord, ok: bool) {
	if len(s) < 32 + 1 + 1 + 1 + 1 || len(s) > CATALOG_TOKEN_MAX || s[32] != '/' {
		return {}, false
	}
	for i in 0 ..< 16 {
		hi, hok := hex_nibble(s[2 * i])
		lo, lok := hex_nibble(s[2 * i + 1])
		if !hok || !lok {
			return {}, false
		}
		c.authority[i] = hi * 16 + lo
	}
	if c.authority == ([16]u8{}) {
		return {}, false
	}
	rest := s[33:]
	slash := -1
	for i in 0 ..< len(rest) {
		if rest[i] == '/' {
			slash = i
			break
		}
	}
	if slash <= 0 || slash + 1 >= len(rest) || !catalog_id_valid(rest[:slash]) {
		return {}, false
	}
	digits := rest[slash + 1:]
	if len(digits) > 1 && digits[0] == '0' {
		return {}, false
	}
	seq: i64
	for i in 0 ..< len(digits) {
		d := digits[i]
		if d < '0' || d > '9' || seq > (max(i64) - i64(d - '0')) / 10 {
			return {}, false
		}
		seq = seq * 10 + i64(d - '0')
	}
	if seq <= 0 {
		return {}, false
	}
	c.id = rest[:slash]
	c.sequence = seq
	return c, true
}

// A typed or parsed key must be exactly encodable.
catalog_coord_valid :: proc(c: Catalog_Coord) -> bool {
	return c.authority != ([16]u8{}) && catalog_id_valid(c.id) && c.sequence > 0
}

// Text accepted as an input value. Names and IDs are checked by flowplan.
@(private)
input_text_ok :: proc(s: string) -> bool {
	return no_nul(s) && utf8.valid_string(s)
}

// Moves the catalog options out of rest into req and keeps every other token
// in order in buf. The caller sizes buf for the grant grammar that follows.
@(private)
catalog_options :: proc(req: ^Request, rest: []string, buf: ^[32]string) -> (out: []string, ok: bool) {
	n := 0
	i := 0
	for i < len(rest) {
		tok := rest[i]
		switch tok {
		case CATALOG_OPTION, "--param", "--allow-dependency":
			if i + 1 >= len(rest) || !input_text_ok(rest[i + 1]) {
				return nil, false
			}
			v := rest[i + 1]
			i += 2
			switch tok {
			case CATALOG_OPTION:
				c, cok := catalog_token_parse(v)
				if req.op != .Run || req.has_snapshot || !cok {
					return nil, false
				}
				req.has_snapshot = true
				req.snapshot = c
			case "--param":
				eq := -1
				for k in 0 ..< len(v) {
					if v[k] == '=' {
						eq = k
						break
					}
				}
				if eq <= 0 || ph.input_add_binding(&req.inputs, v[:eq], v[eq + 1:]) != .None {
					return nil, false
				}
			case:
				if len(v) == 0 || ph.input_add_dependency(&req.inputs, v) != .None {
					return nil, false
				}
			}
		case:
			if n >= len(buf) {
				return nil, false
			}
			buf[n] = tok
			n += 1
			i += 1
		}
	}
	// Inputs belong only to a catalog start or to a resume, where the binding
	// decides. A file run takes none.
	if req.op == .Run && !req.has_snapshot && (req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0) {
		return nil, false
	}
	return buf[:n], true
}

// Typed callers get the same invariants as argv. False means usage.
@(private)
catalog_request_ok :: proc(req: Request) -> bool {
	if req.inputs.n_pairs < 0 || req.inputs.n_pairs > ph.MAX_INPUT_BINDINGS ||
	   req.inputs.n_dependencies < 0 || req.inputs.n_dependencies > ph.MAX_INPUT_DEPENDENCIES {
		return false
	}
	has_inputs := req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0
	if req.has_snapshot {
		// Monitored (binding v4) and catalog bindings are exclusive routes.
		if req.progress.enabled {
			return false
		}
		if req.op != .Run || len(req.file) != 0 || !catalog_coord_valid(req.snapshot) {
			return false
		}
	} else if has_inputs && req.op != .Resume {
		return false
	}
	if !has_inputs {
		return true
	}
	for k in 0 ..< req.inputs.n_pairs {
		b := req.inputs.pairs[k]
		if len(b.name) == 0 || !input_text_ok(b.name) || !input_text_ok(b.value) {
			return false
		}
	}
	for k in 0 ..< req.inputs.n_dependencies {
		d := req.inputs.dependencies[k]
		if len(d) == 0 || !input_text_ok(d) {
			return false
		}
	}
	// A parameter is not addressable, so view a stable local copy.
	set := req.inputs
	return ph.check_inputs(catalog_inputs(&set)) == .None
}

// Borrowed view of the request inputs.
@(private)
catalog_inputs :: proc(set: ^ph.Input_Set) -> ph.Inputs {
	return ph.input_view(set)
}
