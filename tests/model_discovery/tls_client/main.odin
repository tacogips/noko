package main

// Fixture consumer for tls_check.py: one keyed fetch over TLS to
// https://localhost:PORT with a given CA file, or with the OS roots for "-".

import "core:crypto/cert_store"
import "core:fmt"
import "core:os"
import "core:strconv"
import http "../../../vendor/odin-http-client/odin/http"
import mf "../../../odin/modelfetch"

main :: proc() {
	if len(os.args) != 3 {os.exit(2)}
	port, ok := strconv.parse_uint(os.args[1], 10)
	if !ok {os.exit(2)}
	store: cert_store.Store
	cert_store.init(&store)
	defer cert_store.destroy(&store)
	chosen: ^cert_store.Store
	if os.args[2] != "-" {
		pem, err := os.read_entire_file(os.args[2], context.allocator)
		if err != nil || cert_store.append_pem(&store, pem) != nil {os.exit(2)}
		chosen = &store
	}
	base := fmt.aprintf("https://localhost:%d", port)
	request := mf.Request{route = .Anthropic, source = .Anthropic_Api, credential = "fixture-tls-key", now = 1}
	listing, why := mf.fetch_with(request, base, http.net_dialer(chosen), context.allocator)
	fmt.println(mf.reason_text(why), len(listing.models))
}
