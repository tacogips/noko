// Offline signing example and test signer. It uses only the public workboard
// API and synthetic seeds. `keys` prints the public keys of seeds 1 to 4.
// `sign SEED key=value...` prints one canonical NKWHREQ2 envelope and its
// detached signature as two lines of lowercase hex.
package main

import wb "../../../odin/workboard"
import "core:crypto/ed25519"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

key_of :: proc(seed: u8) -> (priv: ed25519.Private_Key, pub: wb.Key) {
	bytes: [32]u8
	bytes[0] = seed
	if !ed25519.private_key_set_bytes(&priv, bytes[:]) {fail("key")}
	public: ed25519.Public_Key
	ed25519.public_key_set_priv(&public, &priv)
	ed25519.public_key_bytes(&public, pub[:])
	return
}

fail :: proc(what: string) -> ! {
	fmt.eprintln("forge:", what)
	os.exit(2)
}

number :: proc(text: string) -> u64 {
	v, ok := strconv.parse_u64(text, 10)
	if !ok {fail("number")}
	return v
}

fill :: proc(dst: []u8, text: string) {
	bytes, err := hex.decode(transmute([]u8)text, context.temp_allocator)
	if err != nil || len(bytes) != len(dst) {fail("hex")}
	copy(dst, bytes)
}

main :: proc() {
	args := os.args
	if len(args) == 2 && args[1] == "keys" {
		for seed in 1 ..= 4 {
			_, pub := key_of(u8(seed))
			fmt.println(string(hex.encode(pub[:], context.temp_allocator)))
		}
		return
	}
	if len(args) == 4 && args[1] == "sign-wire" {
		priv, _ := key_of(u8(number(args[2])))
		wire, err := hex.decode(transmute([]u8)args[3], context.temp_allocator)
		if err != nil || len(wire) == 0 {fail("wire")}
		sig: wb.Signature
		ed25519.sign(&priv, wire, sig[:])
		fmt.println(string(hex.encode(sig[:], context.temp_allocator)))
		return
	}
	if len(args) < 3 || args[1] != "sign" {fail("usage")}
	priv, pub := key_of(u8(number(args[2])))
	req: wb.Request
	req.actor = pub
	d := &req.delegation
	d.present = true
	for field in args[3:] {
		cut := strings.index_byte(field, '=')
		if cut < 0 {fail("field")}
		key, value := field[:cut], field[cut + 1:]
		switch key {
		case "route":
			found := false
			for r in wb.Route {
				if strings.equal_fold(fmt.tprint(r), value) {d.route, found = r, true}
			}
			if !found {fail("route")}
		case "id": d.id[0] = u8(number(value));d.id[1] = u8(number(value) >> 8)
		case "topic":
			topic, ok := wb.topic_make(value)
			if !ok {fail("topic")}
			req.topic = topic
		case "name":
			name, ok := wb.name_make(value)
			if !ok {fail("name")}
			d.name = name
		case "task": req.task = wb.Task_ID(number(value))
		case "nonce": fill(req.nonce[:], value)
		case "device": req.device = number(value)
		case "inode": req.inode = number(value)
		case "version": req.version = number(value)
		case "revision": req.revision = number(value)
		case "content": fill(req.content[:], value)
		case "generation": req.generation = number(value)
		case "attempt": req.attempt = number(value)
		case "head": fill(req.prev[:], value)
		case "worker": fill(req.worker[:], value)
		case "reviewer": fill(req.reviewer[:], value)
		case "ref": fill(req.ref[:], value)
		case "finding_seq": req.ref_seq = number(value)
		case "payload": req.payload = transmute([]u8)value
		case "finding": req.finding = value
		case "bot": d.bot = number(value)
		case "topic_device": d.topic_device = number(value)
		case "topic_inode": d.topic_inode = number(value)
		case "policy": d.policy = number(value)
		case "edit_version": d.edit_version = number(value)
		case "owner": fill(d.owner[:], value)
		case "epoch": d.epoch = number(value)
		case "prior_deadline": d.prior_deadline = number(value)
		case "deadline": d.deadline = number(value)
		case "snapshot": fill(d.snapshot[:], value)
		case "question_id": d.question_id = number(value)
		case "choices": d.choices = {.Continue, .Stop}
		case "choice": d.choice = value == "stop" ? .Stop : .Continue
		case: fail("unknown field")
		}
	}
	req.action = wb.route_action(d.route)
	// The run operation signs the digest of its expected result.
	if d.route == .Run {req.ref = wb.sha256(req.payload)}
	canon := wb.request_canonical(&req, context.temp_allocator)
	sig: wb.Signature
	ed25519.sign(&priv, canon, sig[:])
	fmt.println(string(hex.encode(canon, context.temp_allocator)))
	fmt.println(string(hex.encode(sig[:], context.temp_allocator)))
}
