package serviceapi

import sm "../servicemanifest"

// One spelling of every owner value. The plain JSON and the GraphQL projection both
// read these, so the CLI and the served response cannot drift apart.

HEX_LEN :: 64
Hex :: [HEX_LEN]u8

hex_digest :: proc "contextless" (d: sm.Digest) -> (h: Hex) {
	digits := "0123456789abcdef"
	for x, i in d {
		h[i * 2] = digits[x >> 4]
		h[i * 2 + 1] = digits[x & 15]
	}
	return
}

origin_name :: proc "contextless" (o: sm.Origin) -> string {
	return "builtin" if o == .Builtin else "external"
}

availability_name :: proc "contextless" (a: sm.Availability) -> string {
	return "executable" if a == .Executable else "declared"
}

arg_kind_name :: proc "contextless" (k: sm.Arg_Kind) -> string {
	switch k {
	case .Flag: return "flag"
	case .Text: return "text"
	case .Number: return "number"
	}
	return ""
}

// Bounds are advertised for numbers and for any argument with a nonzero maximum.
has_bounds :: proc "contextless" (a: sm.Arg_Spec) -> bool {
	return a.kind == .Number || a.max > 0
}

// The largest value of a GraphQL Int.
INT_MAX :: 2147483647

int_ok :: proc "contextless" (v: u64) -> bool {
	return v <= INT_MAX
}

// Effective scopes of one request. A request can only narrow the ceiling and the
// owner has already refused anything wider.
effective_scopes :: proc "contextless" (ceiling: sm.Scopes, req: sm.Request) -> sm.Scopes {
	return req.requested if req.has_requested else ceiling
}
