package resend_account

import "core:encoding/base64"
import "core:mem"
import "core:strings"
import "../../secret"

// The decoded key borrows dst. The caller must wipe dst, even on failure.
decode_endpoint_secret :: proc(dst: []u8, key: string) -> ([]u8, bool) {
	prefix :: "whsec_"
	if !strings.has_prefix(key, prefix) || len(key) > secret.MAX_BYTES {return nil, false}
	decoded, err := base64.decode_into_buf(dst, key[len(prefix):], options = {.Strict})
	if err != nil || len(decoded) == 0 {return nil, false}
	return decoded, true
}

endpoint_secret_valid :: proc(key: string) -> bool {
	buffer: [secret.MAX_BYTES]u8
	defer mem.zero_explicit(&buffer, size_of(buffer))
	_, valid := decode_endpoint_secret(buffer[:], key)
	return valid
}
