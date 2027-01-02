package x

import "core:mem"
import "core:sys/posix"
import "core:time"
import auth "../auth"
import store "../intentstore"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"

Account_Help :: sa.Auth_Help + `X login and refresh read one attested credential packet from private redirected input.
The host's private directory holds a separately provisioned x-attester.pub key.
X bearer refresh imports a verified rotation for the existing login and policy.
`

ACCOUNT_INPUT_BYTES :: 64 * 1024

// Reads the exact raw 32-byte verifier key from the already anchored private
// directory. No path, key or verifier URL can be supplied with the packet.
account_load_pin :: proc(root: posix.FD) -> (Account_Pin, bool) {
	if !store.private_directory(root) {return {}, false}
	fd := posix.openat(root, "x-attester.pub", {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return {}, false}
	pin: Account_Pin
	read := store.read_open(fd, pin[:])
	closed := posix.close(fd) == .OK
	if !read || !closed || pin == {} {return {}, false}
	return pin, true
}

@(private)
account_read_input :: proc(gate: sa.Gate, fd: posix.FD, raw: []u8) -> (int, bool) {
	info: posix.stat_t
	if fd < 0 || posix.isatty(fd) || posix.fstat(fd, &info) != .OK {return 0, false}
	kind := u32(transmute(posix._mode_t)info.st_mode) & 0o170000
	if kind != 0o010000 &&
	   (kind != 0o100000 || !store.private_input_stat(fd, &info)) {return 0, false}
	n := 0
	for n < len(raw) && sa.gate_active(gate) {
		left := time.tick_diff(time.tick_now(), gate.deadline)
		if left <= 0 {return 0, false}
		watch := posix.pollfd{fd = fd, events = {.IN}}
		ready := posix.poll(&watch, 1, i32(min(i64(left/time.Millisecond + 1), 100)))
		if ready == 0 || ready < 0 && posix.errno() == .EINTR {continue}
		if ready != 1 || (.IN not_in watch.revents && .HUP not_in watch.revents) {return 0, false}
		available := raw[n:]
		got := posix.read(fd, raw_data(available), uint(len(available)))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got < 0 || got > len(available) {return 0, false}
		if got == 0 {return n, n > 0}
		n += int(got)
	}
	return 0, false
}

@(private)
account_second :: proc(text: string) -> (i64, bool) {
	if len(text) == 0 || len(text) > 19 || len(text) > 1 && text[0] == '0' {return 0, false}
	value: i64
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
		digit := i64(c - '0')
		if value > (max(i64) - digit)/10 {return 0, false}
		value = 10*value + digit
	}
	return value, true
}

@(private)
account_packet_apply :: proc(env: ^sa.Env, pin: Account_Pin, command: sa.Auth_Command,
                             raw: string, scratch: mem.Allocator) -> auth.Status {
	packet, parsed := soc.decode_json(raw, {bytes = ACCOUNT_INPUT_BYTES, depth = 2, nodes = 16,
	                                        members = 8, key_bytes = 32}, scratch)
	if parsed != .Valid || packet.kind != .Object {return .Invalid}
	policy, token, refresh: string
	proof: Account_Proof
	expiry_set, cutoff_set, signature_set: bool
	for key, i in packet.keys {
		value := packet.items[i]
		if value.kind != .String || value.text == "" {return .Invalid}
		switch key {
		case "policy": policy = value.text
		case "access-token": token = value.text
		case "refresh-token": refresh = value.text
		case "expires-at": proof.expires_at, expiry_set = account_second(value.text)
		case "valid-until": proof.valid_until, cutoff_set = account_second(value.text)
		case "signature":
			if len(value.text) != 2*len(proof.signature) {return .Invalid}
			for index in 0 ..< len(proof.signature) {
				hi, lo := value.text[2*index], value.text[2*index+1]
				a, good_a := nibble(hi)
				b, good_b := nibble(lo)
				if !good_a || !good_b || hi >= 'A' && hi <= 'F' || lo >= 'A' && lo <= 'F' {return .Invalid}
				proof.signature[index] = a << 4 | b
			}
			signature_set = true
		case: return .Invalid
		}
	}
	if !expiry_set || !cutoff_set || !signature_set || policy == "" || token == "" ||
	   !secret.visible(token) || !secret.visible(refresh) {return .Invalid}
	access, copied := secret.make_secret(token)
	if !copied {return .Memory}
	defer secret.destroy(&access)
	rotated: secret.Secret
	defer secret.destroy(&rotated)
	if refresh != "" {
		rotated, copied = secret.make_secret(refresh)
		if !copied {return .Memory}
	}
	return account_apply(env, pin, command.verb, command.profile, command.account, policy, access, rotated, proof)
}

// Synchronous account-management entrance. The host retains ownership of
// root and input. Help/status/logout need neither a pin nor an input file.
account_auth_at :: proc(env: ^sa.Env, args: []string, root, input: posix.FD,
                        out: []u8, a: mem.Allocator) -> (int, int) {
	command, parsed := sa.parse_auth(.X, args)
	if !parsed {return 2, 0}
	if command.verb == .Help {
		if len(out) < len(Account_Help) {return 1, 0}
		return 0, copy(out, Account_Help)
	}
	if command.verb != .Login && command.verb != .Refresh {return sa.run_auth(env, .X, args, out)}
	if len(out) < 64 {return 1, 0}
	if env == nil || !sa.gate_live(env.gate) {return 1, copy(out, "authorization required\n")}
	pin, ready := account_load_pin(root)
	if !ready {return 1, copy(out, "private X verifier unavailable\n")}
	raw: [ACCOUNT_INPUT_BYTES+1]u8
	defer mem.zero_explicit(&raw, size_of(raw))
	n, read := account_read_input(env.gate, input, raw[:])
	if !read {return 2, copy(out, "private X input required\n")}
	decoded, err := make([]u8, 8*ACCOUNT_INPUT_BYTES, a)
	if err != nil {return 1, 0}
	defer delete(decoded, a)
	defer mem.zero_explicit(raw_data(decoded), len(decoded))
	arena: mem.Arena
	mem.arena_init(&arena, decoded)
	status := account_packet_apply(env, pin, command, string(raw[:n]), mem.arena_allocator(&arena))
	length := copy(out, auth.status_text(status))
	out[length] = '\n'
	return 0 if status == .Ok else (2 if status == .Invalid else 1), length + 1
}
