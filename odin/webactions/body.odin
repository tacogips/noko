package webactions

// The strict request schema: one flat JSON object of string members. Keys are
// compared after decoding, so an escaped duplicate is still a duplicate.

Action :: enum u8 {
	None,
	Start,
	Stop,
}

// A validated request that owns every value it retains.
Request :: struct {
	op:         Op,
	action:     Action,
	identity:   Name,
	workflow:   Name, // Create only
	generation: u64, // every operation but Create
	session:    u64, // Cancel_Session only
}

Parse_Error :: enum u8 {
	None,
	Invalid_Body,
	Invalid_Id,
}

@(private)
Key :: enum u8 {
	Identity,
	Workflow,
	Generation,
	Action,
}

@(private)
key_names := [Key]string {
	.Identity   = "identity",
	.Workflow   = "workflow",
	.Generation = "generation",
	.Action     = "action",
}

@(private)
Reader :: struct {
	data: []u8,
	at:   int,
}

@(private)
skip_space :: proc "contextless" (r: ^Reader) {
	for r.at < len(r.data) {
		switch r.data[r.at] {
		case ' ', '\t', '\r', '\n': r.at += 1
		case: return
		}
	}
}

@(private)
take :: proc "contextless" (r: ^Reader, c: u8) -> bool {
	skip_space(r)
	if r.at >= len(r.data) || r.data[r.at] != c {return false}
	r.at += 1
	return true
}

@(private)
hex4 :: proc "contextless" (r: ^Reader) -> (u32, bool) {
	if len(r.data) - r.at < 4 {return 0, false}
	value: u32
	for _ in 0 ..< 4 {
		c := r.data[r.at]
		digit: u32
		switch c {
		case '0' ..= '9': digit = u32(c - '0')
		case 'a' ..= 'f': digit = u32(c - 'a') + 10
		case 'A' ..= 'F': digit = u32(c - 'A') + 10
		case: return 0, false
		}
		value = value * 16 + digit
		r.at += 1
	}
	return value, true
}

// Decode one string. A value longer than a name sets long: the grammar stays
// checked and the value is refused by its field.
@(private)
read_string :: proc "contextless" (r: ^Reader, out: ^Name) -> (long: bool, ok: bool) {
	out^ = {}
	if !take(r, '"') {return false, false}
	n := 0
	put :: proc "contextless" (name: ^Name, used: ^int, over: ^bool, byte_value: u8) {
		if used^ >= NAME_BYTES {
			over^ = true
			return
		}
		name.b[used^] = byte_value
		used^ += 1
	}
	for r.at < len(r.data) {
		c := r.data[r.at]
		r.at += 1
		if c == '"' {
			out.n = u8(n)
			return long, true
		}
		if c < 0x20 {return false, false}
		if c != '\\' {
			put(out, &n, &long, c)
			continue
		}
		if r.at >= len(r.data) {return false, false}
		e := r.data[r.at]
		r.at += 1
		switch e {
		case '"', '\\', '/': put(out, &n, &long, e)
		case 'b': put(out, &n, &long, 8)
		case 'f': put(out, &n, &long, 12)
		case 'n': put(out, &n, &long, 10)
		case 'r': put(out, &n, &long, 13)
		case 't': put(out, &n, &long, 9)
		case 'u':
			code := hex4(r) or_return
			if code >= 0xdc00 && code <= 0xdfff {return false, false}
			if code >= 0xd800 && code <= 0xdbff {
				if len(r.data) - r.at < 2 || r.data[r.at] != '\\' || r.data[r.at + 1] != 'u' {return false, false}
				r.at += 2
				low := hex4(r) or_return
				if low < 0xdc00 || low > 0xdfff {return false, false}
				code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00)
			}
			switch {
			case code < 0x80:
				put(out, &n, &long, u8(code))
			case code < 0x800:
				put(out, &n, &long, u8(0xc0 | code >> 6))
				put(out, &n, &long, u8(0x80 | code & 63))
			case code < 0x10000:
				put(out, &n, &long, u8(0xe0 | code >> 12))
				put(out, &n, &long, u8(0x80 | code >> 6 & 63))
				put(out, &n, &long, u8(0x80 | code & 63))
			case:
				put(out, &n, &long, u8(0xf0 | code >> 18))
				put(out, &n, &long, u8(0x80 | code >> 12 & 63))
				put(out, &n, &long, u8(0x80 | code >> 6 & 63))
				put(out, &n, &long, u8(0x80 | code & 63))
			}
		case:
			return false, false
		}
	}
	return false, false
}

@(private)
utf8_ok :: proc "contextless" (data: []u8) -> bool {
	i := 0
	for i < len(data) {
		c := data[i]
		size: int
		low, high: u8 = 0x80, 0xbf
		switch {
		case c < 0x80: size = 1
		case c >= 0xc2 && c <= 0xdf: size = 2
		case c >= 0xe0 && c <= 0xef:
			size = 3
			if c == 0xe0 {low = 0xa0}
			if c == 0xed {high = 0x9f}
		case c >= 0xf0 && c <= 0xf4:
			size = 4
			if c == 0xf0 {low = 0x90}
			if c == 0xf4 {high = 0x8f}
		case: return false
		}
		if len(data) - i < size {return false}
		for k in 1 ..< size {
			b := data[i + k]
			if b < low || b > high {return false}
			low, high = 0x80, 0xbf
		}
		i += size
	}
	return true
}

@(private)
required := [Op]bit_set[Key;u8] {
	.Create         = {.Identity, .Workflow},
	.Action         = {.Generation, .Action},
	.Run            = {.Generation},
	.Cancel         = {.Generation},
	.Cancel_Session = {.Generation},
	.Reload         = {.Generation},
}

// Validate the route and body of one request before any owner is called.
parse :: proc "contextless" (route: Route, body: []u8) -> (request: Request, why: Parse_Error) {
	request.op = route.op
	if route.op != .Create {
		if !public_name(route.identity) {return {}, .Invalid_Id}
		request.identity.n = u8(len(route.identity))
		for i in 0 ..< len(route.identity) {request.identity.b[i] = route.identity[i]}
	}
	if route.op == .Cancel_Session {
		ok: bool
		request.session, ok = parse_decimal(route.execution)
		if !ok {return {}, .Invalid_Id}
	}
	if !utf8_ok(body) {return {}, .Invalid_Body}
	r := Reader{data = body}
	if !take(&r, '{') {return {}, .Invalid_Body}
	seen: bit_set[Key;u8]
	bad_id := false
	if !take(&r, '}') {
		for {
			name, value: Name
			long_key, key_ok := read_string(&r, &name)
			if !key_ok || long_key || !take(&r, ':') {return {}, .Invalid_Body}
			key: Key
			known := false
			for candidate in Key {
				if name_string(&name) == key_names[candidate] {key, known = candidate, true}
			}
			if !known || key in seen || key not_in required[route.op] {return {}, .Invalid_Body}
			seen += {key}
			long, value_ok := read_string(&r, &value)
			if !value_ok {return {}, .Invalid_Body}
			text := name_string(&value)
			switch key {
			case .Identity:
				if long || !public_name(text) {bad_id = true}
				request.identity = value
			case .Workflow:
				if long || !public_name(text) {bad_id = true}
				request.workflow = value
			case .Generation:
				ok: bool
				request.generation, ok = parse_decimal(text)
				if long || !ok {bad_id = true}
			case .Action:
				switch text {
				case "start": request.action = .Start
				case "stop": request.action = .Stop
				case: return {}, .Invalid_Body
				}
				if long {return {}, .Invalid_Body}
			}
			if take(&r, ',') {continue}
			if !take(&r, '}') {return {}, .Invalid_Body}
			break
		}
	}
	skip_space(&r)
	if r.at != len(r.data) || seen != required[route.op] {return {}, .Invalid_Body}
	if bad_id {return {}, .Invalid_Id}
	return request, .None
}
