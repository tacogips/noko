// Offline provisioning example and test signer. It uses only public APIs and
// synthetic seeds. `enroll SEED key=value...` prints one owner signed
// enrollment record as a line of lowercase hex. The owner writes those bytes to
// a private 0600 file named grant-00.nks to grant-31.nks in the host directory.
package main

import instruction "../../../odin/instruction"
import "core:crypto/ed25519"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

fail :: proc(what: string) -> ! {
	fmt.eprintln("enroll:", what)
	os.exit(2)
}

number :: proc(text: string) -> u64 {
	v, ok := strconv.parse_u64(text, 10)
	if !ok {fail("number")}
	return v
}

identifier :: proc(text: string) -> instruction.ID {
	id, ok := instruction.id_parse(text)
	if !ok {fail("identifier")}
	return id
}

bytes_of :: proc(text: string) -> []u8 {
	out, err := hex.decode(transmute([]u8)text, context.allocator)
	if err != nil {fail("hex")}
	return out
}

main :: proc() {
	args := os.args
	if len(args) < 3 {fail("usage")}
	seed: [32]u8
	seed[0] = u8(number(args[1]))
	priv: ed25519.Private_Key
	if !ed25519.private_key_set_bytes(&priv, seed[:]) {fail("key")}
	g: instruction.Grant
	for field in args[2:] {
		cut := strings.index_byte(field, '=')
		if cut < 0 {fail("field")}
		key, value := field[:cut], field[cut + 1:]
		switch key {
		case "revision": g.revision = number(value)
		case "revoked": g.revoked = value == "1"
		case "expires": g.expires = number(value)
		case "host_device": g.host_device = number(value)
		case "host_inode": g.host_inode = number(value)
		case "board_device": g.board_device = number(value)
		case "board_inode": g.board_inode = number(value)
		case "topics_device": g.topics_device = number(value)
		case "topics_inode": g.topics_inode = number(value)
		case "work_device": g.work_device = number(value)
		case "work_inode": g.work_inode = number(value)
		case "bot": g.bot = number(value)
		case "topic": g.topic = value
		case "operation": g.operation = value
		case "modes":
			rest := value
			for word in strings.split_iterator(&rest, ",") {
				switch word {
				case "ordinary": g.modes += {.Ordinary}
				case "detach": g.modes += {.Detach}
				case "immediate": g.modes += {.Immediate}
				case "resume": g.modes += {.Resume}
				case: fail("mode")
				}
			}
		case "placement":
			rest := value
			for word in strings.split_iterator(&rest, ",") {
				switch word {
				case "local": g.placement += {.Local}
				case "default": g.placement += {.Default}
				case: fail("placement")
				}
			}
		case "drone": g.drone = identifier(value)
		case "task": g.task = number(value)
		case "generation": g.generation = number(value)
		case "attempt": g.attempt = number(value)
		case "epoch": g.epoch = number(value)
		case "after":
			rest := value
			for word in strings.split_iterator(&rest, ",") {
				if g.after_count >= instruction.MAX_AFTER {fail("after")}
				g.after[g.after_count] = identifier(word)
				g.after_count += 1
			}
		case "board_path": g.board_path = value
		case "topics_path": g.topics_path = value
		case "work_path": g.work_path = value
		case "text": g.text = value
		case "envelope": g.envelope = bytes_of(value)
		case "worker_signature":
			signature := bytes_of(value)
			if len(signature) != len(g.worker_signature) {fail("signature")}
			copy(g.worker_signature[:], signature)
		case: fail("unknown field")
		}
	}
	file := make([]u8, instruction.MAX_GRANT)
	n, ok := instruction.grant_encode(&g, file[:instruction.MAX_GRANT - instruction.SIGNATURE_BYTES])
	if !ok {fail("inadmissible")}
	ed25519.sign(&priv, file[:n], file[n:n + instruction.SIGNATURE_BYTES])
	fmt.println(string(hex.encode(file[:n + instruction.SIGNATURE_BYTES])))
}
