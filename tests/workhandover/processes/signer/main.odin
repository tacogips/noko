// Ephemeral signing helper for the process tests of the R5 task handover. It
// stands in for an offline signer. Keys come from small synthetic seeds and
// are never written anywhere. It uses only the established request encoder of
// the workboard package and the standard Ed25519 library.
//
//   signer pub SEED
//   signer sign --signer SEED --action NAME --topic topic:SLUG --task N
//          [--actor HEX] [--nonce HEX] [--device N] [--inode N] [--version N]
//          [--revision N] [--content HEX] [--generation N] [--attempt N]
//          [--prev HEX] [--worker HEX] [--reviewer HEX] [--ref-seq N]
//          [--ref HEX] [--payload HEX] [--finding TEXT]
//
// `pub` prints the public key as lowercase hex. `sign` prints the canonical
// request and its detached signature as lowercase hex, separated by a space.
// The signing seed is independent of the actor, so forged signers can be made.
package main

import "core:crypto/ed25519"
import "core:fmt"
import "core:os"
import "core:strconv"
import wb "../../../../odin/workboard"

USAGE_EXIT :: 2
HEX_DIGITS :: "0123456789abcdef"

fail :: proc(message: string) {
	fmt.eprintln("signer:", message)
	os.exit(USAGE_EXIT)
}

number :: proc(text: string) -> u64 {
	v, ok := strconv.parse_u64_of_base(text, 10)
	if !ok {fail("bad number")}
	return v
}

nibble :: proc(c: u8) -> (v: u8, ok: bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

// Strict lowercase hex into dst, whose length is half the text.
unhex :: proc(text: string, dst: []u8) {
	if len(text) != 2 * len(dst) {fail("bad hex length")}
	for i in 0 ..< len(dst) {
		hi, hok := nibble(text[2 * i])
		lo, lok := nibble(text[2 * i + 1])
		if !hok || !lok {fail("bad hex digit")}
		dst[i] = hi << 4 | lo
	}
}

hex_of :: proc(data: []u8) -> string {
	out := make([]u8, 2 * len(data), context.temp_allocator)
	digits := HEX_DIGITS
	for c, i in data {
		out[2 * i] = digits[c >> 4]
		out[2 * i + 1] = digits[c & 0xf]
	}
	return string(out)
}

private_key :: proc(seed: u64) -> ed25519.Private_Key {
	if seed > 255 {fail("seed must fit one byte")}
	raw: [32]u8
	for i in 0 ..< 32 {raw[i] = u8(seed) + u8(i)}
	priv: ed25519.Private_Key
	if !ed25519.private_key_set_bytes(&priv, raw[:]) {fail("private key")}
	return priv
}

action_of :: proc(name: string) -> wb.Action {
	switch name {
	case "assign": return .Assign
	case "deliver": return .Deliver
	case "reject": return .Reject
	case "retry": return .Retry
	case "supersede": return .Supersede
	case "accept": return .Accept
	case "reopen": return .Reopen
	}
	fail("unknown action")
	return .None
}

sign_main :: proc(args: []string) {
	req: wb.Request
	seed: u64
	have_seed := false
	if len(args) % 2 != 0 {fail("options come in pairs")}
	for i := 0; i < len(args); i += 2 {
		name, value := args[i], args[i + 1]
		switch name {
		case "--signer":
			seed, have_seed = number(value), true
		case "--action": req.action = action_of(value)
		case "--topic":
			topic, ok := wb.topic_make(value)
			if !ok {fail("bad topic")}
			req.topic = topic
		case "--task": req.task = wb.Task_ID(number(value))
		case "--actor": unhex(value, req.actor[:])
		case "--nonce": unhex(value, req.nonce[:])
		case "--device": req.device = number(value)
		case "--inode": req.inode = number(value)
		case "--version": req.version = number(value)
		case "--revision": req.revision = number(value)
		case "--content": unhex(value, req.content[:])
		case "--generation": req.generation = number(value)
		case "--attempt": req.attempt = number(value)
		case "--prev": unhex(value, req.prev[:])
		case "--worker": unhex(value, req.worker[:])
		case "--reviewer": unhex(value, req.reviewer[:])
		case "--ref-seq": req.ref_seq = number(value)
		case "--ref": unhex(value, req.ref[:])
		case "--payload":
			body := make([]u8, len(value) / 2)
			unhex(value, body)
			req.payload = body
		case "--finding": req.finding = value
		case: fail("unknown option")
		}
	}
	if !have_seed || req.action == .None {fail("--signer and --action are required")}
	priv := private_key(seed)
	canon := wb.request_canonical(&req)
	sig: wb.Signature
	ed25519.sign(&priv, canon, sig[:])
	fmt.println(hex_of(canon), hex_of(sig[:]))
	delete(canon)
	delete(req.payload)
}

main :: proc() {
	args := os.args
	if len(args) < 2 {fail("usage: signer pub|sign ...")}
	switch args[1] {
	case "pub":
		if len(args) != 3 {fail("usage: signer pub SEED")}
		priv := private_key(number(args[2]))
		pub: ed25519.Public_Key
		ed25519.public_key_set_priv(&pub, &priv)
		key: wb.Key
		ed25519.public_key_bytes(&pub, key[:])
		fmt.println(hex_of(key[:]))
	case "sign": sign_main(args[2:])
	case: fail("unknown command")
	}
}
