package reviewpersist

import "base:runtime"
import "core:bytes"
import "core:slice"
import "core:strings"

MAX_CONTRACT_BYTES :: 65536
MAX_COMMANDS :: 16
MAX_ARGV :: 32
MAX_TOKEN_BYTES :: 4096
MAX_PINS :: 64
MAX_PIN_PATH :: 512
CONTRACT_VERSION :: "noko-review-contract-1"

Contract_Error :: enum u8 {
	None, Too_Large, No_Version, Unknown_Line, Duplicate, Bad_Hex, Bad_Path, Too_Many,
	Too_Long, No_Command, Trailing, Bad_Token, Out_Of_Memory,
}

// contract_cause gives the bounded cause code reported to the operator.
contract_cause :: proc(e: Contract_Error) -> string {
	switch e {
	case .None: return "none"
	case .Too_Large: return "contract-too-large"
	case .No_Version: return "contract-no-version"
	case .Unknown_Line: return "contract-unknown-line"
	case .Duplicate: return "contract-duplicate"
	case .Bad_Hex: return "contract-bad-hex"
	case .Bad_Path: return "contract-bad-path"
	case .Too_Many: return "contract-too-many"
	case .Too_Long: return "contract-too-long"
	case .No_Command: return "contract-no-command"
	case .Trailing: return "contract-trailing"
	case .Bad_Token: return "contract-bad-token"
	case .Out_Of_Memory: return "contract-out-of-memory"
	}
	return "contract-unknown"
}

Pin :: struct {
	path: string,
	hash: Digest,
}

// Contract owns every slice. Release it with contract_destroy.
Contract :: struct {
	commands: [][][]u8,
	pins: []Pin,
	digest: Digest,
	allocator: runtime.Allocator,
}

contract_destroy :: proc(c: ^Contract) {
	if c == nil {return}
	free_commands(c.commands, c.allocator)
	free_pins(c.pins, c.allocator)
	c^ = {}
}

@(private)
free_commands :: proc(cmds: [][][]u8, allocator: runtime.Allocator) {
	for cmd in cmds {
		for tok in cmd {delete(tok, allocator)}
		delete(cmd, allocator)
	}
	delete(cmds, allocator)
}

@(private)
free_pins :: proc(pins: []Pin, allocator: runtime.Allocator) {
	for p in pins {delete(p.path, allocator)}
	delete(pins, allocator)
}

@(private)
hex_val :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

@(private)
next_field :: proc(line: []u8, pos: ^int) -> (field: []u8, ok: bool) {
	if pos^ >= len(line) {return nil, false}
	start := pos^
	for pos^ < len(line) && line[pos^] != ' ' {pos^ += 1}
	field = line[start:pos^]
	if pos^ < len(line) {pos^ += 1}
	return field, len(field) > 0
}

// A token is LEN:HEX with LEN in decimal and exactly 2*LEN lowercase hex digits.
@(private)
parse_token :: proc(field: []u8, allocator: runtime.Allocator) -> (tok: []u8, err: Contract_Error) {
	colon := bytes.index_byte(field, ':')
	if colon < 1 || colon > 4 {return nil, .Bad_Token}
	n := 0
	for c, i in field[:colon] {
		if c < '0' || c > '9' || (i == 0 && c == '0') {return nil, .Bad_Token}
		n = n * 10 + int(c - '0')
	}
	if n > MAX_TOKEN_BYTES {return nil, .Too_Long}
	digits := field[colon + 1:]
	if len(digits) != 2 * n {return nil, .Bad_Hex}
	for c in digits {
		if _, ok := hex_val(c); !ok {return nil, .Bad_Hex}
	}
	tok = make([]u8, n, allocator)
	if tok == nil {return nil, .Out_Of_Memory}
	for i in 0 ..< n {
		hi, _ := hex_val(digits[2 * i])
		lo, _ := hex_val(digits[2 * i + 1])
		tok[i] = hi << 4 | lo
	}
	return tok, .None
}

@(private)
path_valid :: proc(p: string) -> bool {
	return len(p) <= MAX_PIN_PATH && location_ok(p)
}

@(private)
same_command :: proc(a, b: [][]u8) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		if !bytes.equal(a[i], b[i]) {return false}
	}
	return true
}

// parse_contract reads the whole file image. It performs no file access and
// stops on the first violation. Comment lines start with a hash and are
// excluded from the digest. Every line must end with a newline.
parse_contract :: proc(data: []u8, allocator := context.allocator) -> (c: Contract, err: Contract_Error) {
	if len(data) > MAX_CONTRACT_BYTES {return {}, .Too_Large}
	cmds := make([dynamic][][]u8, 0, 0, allocator)
	pins := make([dynamic]Pin, 0, 0, allocator)
	defer if err != .None {
		free_commands(cmds[:], allocator)
		free_pins(pins[:], allocator)
	}
	pos := 0
	first := true
	for pos < len(data) {
		nl := bytes.index_byte(data[pos:], '\n')
		if nl < 0 {return {}, .Trailing}
		line := data[pos:pos + nl]
		pos += nl + 1
		if first {
			if string(line) != CONTRACT_VERSION {return {}, .No_Version}
			first = false
			continue
		}
		if len(line) > 0 && line[0] == '#' {continue}
		if len(line) > 0 && line[len(line) - 1] == ' ' {return {}, .Unknown_Line}
		lp := 0
		kind, ok := next_field(line, &lp)
		if !ok {return {}, .Unknown_Line}
		switch string(kind) {
		case "cmd":
			if len(cmds) >= MAX_COMMANDS {return {}, .Too_Many}
			argv := make([dynamic][]u8, 0, 0, allocator)
			for lp < len(line) {
				field, fok := next_field(line, &lp)
				if !fok {
					free_command_partial(argv[:], allocator)
					return {}, .Bad_Token
				}
				if len(argv) >= MAX_ARGV {
					free_command_partial(argv[:], allocator)
					return {}, .Too_Many
				}
				tok, terr := parse_token(field, allocator)
				if terr != .None {
					free_command_partial(argv[:], allocator)
					return {}, terr
				}
				append(&argv, tok)
			}
			if len(argv) == 0 {
				delete(argv)
				return {}, .Bad_Token
			}
			for prior in cmds {
				if same_command(prior, argv[:]) {
					free_command_partial(argv[:], allocator)
					return {}, .Duplicate
				}
			}
			append(&cmds, argv[:])
		case "pin":
			if len(pins) >= MAX_PINS {return {}, .Too_Many}
			path, pok := next_field(line, &lp)
			sum, sok := next_field(line, &lp)
			if !pok || !sok || lp < len(line) {return {}, .Unknown_Line}
			if !path_valid(string(path)) {return {}, .Bad_Path}
			if len(sum) != 64 {return {}, .Bad_Hex}
			pin: Pin
			for i in 0 ..< 32 {
				hi, h1 := hex_val(sum[2 * i])
				lo, h2 := hex_val(sum[2 * i + 1])
				if !h1 || !h2 {return {}, .Bad_Hex}
				pin.hash[i] = hi << 4 | lo
			}
			pin.path = strings.clone(string(path), allocator)
			if pin.path == "" {return {}, .Out_Of_Memory}
			append(&pins, pin)
		case:
			return {}, .Unknown_Line
		}
	}
	if first {return {}, .No_Version}
	if len(cmds) == 0 {return {}, .No_Command}
	slice.sort_by(pins[:], proc(a, b: Pin) -> bool {return a.path < b.path})
	for i in 1 ..< len(pins) {
		if pins[i].path == pins[i - 1].path {return {}, .Duplicate}
	}
	c = {commands = cmds[:], pins = pins[:], allocator = allocator}
	c.digest = contract_digest(c)
	return c, .None
}

@(private)
free_command_partial :: proc(argv: [][]u8, allocator: runtime.Allocator) {
	for tok in argv {delete(tok, allocator)}
	// The dynamic array header shares the backing slice with argv.
	delete(argv, allocator)
}

// The digest covers command order and sorted pins. It excludes the path,
// comments and the trailing layout of the file.
contract_digest :: proc(c: Contract) -> Digest {
	h: Hasher
	hasher_start(&h, CONTRACT_VERSION)
	hash_u32(&h, u32(len(c.commands)))
	for cmd in c.commands {
		hash_u32(&h, u32(len(cmd)))
		for tok in cmd {hash_bytes(&h, tok)}
	}
	hash_u32(&h, u32(len(c.pins)))
	for entry in c.pins {
		// The loop value is not addressable, so slice a scoped copy.
		p := entry
		hash_bytes(&h, transmute([]u8)p.path)
		hash_bytes(&h, p.hash[:])
	}
	return hasher_finish(&h)
}

// resume_matches requires the journal digest and the reread contract to agree.
resume_matches :: proc(stored: Digest, c: Contract) -> bool {
	return stored == c.digest
}

// pin_matches compares one admission hash with the pinned value.
pin_matches :: proc(p: Pin, actual: Digest) -> bool {
	return p.hash == actual
}
