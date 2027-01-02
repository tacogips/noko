package main

// Build one finish request body from a synthetic authenticator.
// Usage: signer register ALG SEED ORIGIN CHALLENGE CEREMONY COUNTER FORMAT
//        signer login    ALG SEED ORIGIN CHALLENGE CEREMONY COUNTER USER_HANDLE

import wa "../../../odin/webauth"
import auth "../authenticator"
import "core:fmt"
import "core:os"
import "core:strconv"

encoded :: proc(data: []u8) -> string {
	buffer := make([]u8, wa.base64url_length(len(data)))
	text, ok := wa.base64url_encode(buffer, data)
	if !ok {os.exit(2)}
	return text
}

decoded :: proc(text: string) -> []u8 {
	buffer := make([]u8, len(text))
	n, ok := wa.base64url_decode(buffer, text)
	if !ok {os.exit(2)}
	return buffer[:n]
}

main :: proc() {
	if len(os.args) != 9 {os.exit(2)}
	mode, alg_name := os.args[1], os.args[2]
	seed, seed_ok := strconv.parse_int(os.args[3])
	counter, counter_ok := strconv.parse_int(os.args[7])
	if !seed_ok || !counter_ok || seed < 1 || seed > 127 {os.exit(2)}
	key := auth.Key{.Es256 if alg_name == "es256" else .Ed25519, u8(seed)}
	if alg_name != "es256" && alg_name != "ed25519" {os.exit(2)}
	origin, challenge, ceremony := os.args[4], decoded(os.args[5]), os.args[6]
	id := encoded(auth.credential_id(key))
	switch mode {
	case "register":
		made := auth.register(key, origin, challenge, u32(counter), format = os.args[8])
		fmt.printf(
			`{{"ceremonyID":"%s","credential":{{"id":"%s","rawId":"%s","type":"public-key","response":{{"clientDataJSON":"%s","attestationObject":"%s"}}}}}}`,
			ceremony,
			id,
			id,
			encoded(made.client_data),
			encoded(made.attestation),
		)
	case "login":
		made := auth.assert_login(key, origin, challenge, u32(counter))
		fmt.printf(
			`{{"ceremonyID":"%s","credential":{{"id":"%s","rawId":"%s","type":"public-key","response":{{"clientDataJSON":"%s","authenticatorData":"%s","signature":"%s","userHandle":"%s"}}}}}}`,
			ceremony,
			id,
			id,
			encoded(made.client_data),
			encoded(made.authenticator_data),
			encoded(made.signature),
			os.args[8],
		)
	case:
		os.exit(2)
	}
}
