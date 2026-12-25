#+test
#+build darwin
package main

import sapi "../../serviceapi"
import sm "../../servicemanifest"
import "core:testing"
import "../../../vendor/odin-graphql/graphql/transport"

@(private = "file")
Fixture :: struct {
	serve: Service_Serve,
	good:  [7 + CATALOG_SERVE_TOKEN_BYTES]u8,
	bad:   [7 + CATALOG_SERVE_TOKEN_BYTES]u8,
}

@(private = "file")
fixture_init :: proc(f: ^Fixture) {
	for i in 0 ..< CATALOG_SERVE_TOKEN_BYTES {f.serve.token[i] = 'a'}
	f.serve.authority_len = catalog_serve_authority(f.serve.authority[:], 8080)
	copy(f.good[:], "Bearer ")
	copy(f.bad[:], "Bearer ")
	for i in 0 ..< CATALOG_SERVE_TOKEN_BYTES {
		f.good[7 + i] = 'a'
		f.bad[7 + i] = 'a'
	}
	f.bad[7] = 'b'
}

@(test)
service_serve_identify_needs_bearer_host_and_origin :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(&f)
	cat: sm.Catalog
	testing.expect(t, sapi.init(&f.serve.api, &cat, "reader"))
	good := string(f.good[:])
	origin := "http://127.0.0.1:8080"

	who, ok := service_serve_identify(&f.serve, []transport.Header{{"Host", "127.0.0.1:8080"}, {"authorization", good}}, context.allocator)
	testing.expect(t, ok && who == sapi.principal(&f.serve.api))
	_, ok = service_serve_identify(&f.serve, []transport.Header{{"Host", "127.0.0.1:8080"}, {"Authorization", good}, {"origin", origin}}, context.allocator)
	testing.expect(t, ok)

	refused := [?][]transport.Header {
		{{"Host", "127.0.0.1:8080"}},
		{{"Host", "127.0.0.1:8080"}, {"Authorization", string(f.bad[:])}},
		{{"Host", "localhost:8080"}, {"Authorization", good}},
		{{"Host", "127.0.0.1:8080"}, {"Host", "127.0.0.1:8080"}, {"Authorization", good}},
		{{"Host", "127.0.0.1:8080"}, {"Authorization", good}, {"Authorization", good}},
		{{"Host", "127.0.0.1:8080"}, {"Authorization", good}, {"Origin", "http://evil.example"}},
		{{"Host", "127.0.0.1:8080"}, {"Authorization", good}, {"Origin", "http://127.0.0.1:8081"}},
		{{"Host", "127.0.0.1:8080"}, {"Authorization", good}, {"Origin", "https://127.0.0.1:8080"}},
		{{"Host", "127.0.0.1:8080"}, {"Authorization", good}, {"Origin", origin}, {"Origin", origin}},
		{{"Host", "127.0.0.1:8080"}, {"Authorization", good}, {"Origin", ""}},
	}
	for headers in refused {
		_, ok = service_serve_identify(&f.serve, headers, context.allocator)
		testing.expectf(t, !ok, "accepted %v", headers)
	}
	_, ok = service_serve_identify(nil, []transport.Header{{"Host", "127.0.0.1:8080"}, {"Authorization", good}}, context.allocator)
	testing.expect(t, !ok)
	f.serve.authority_len = 0
	_, ok = service_serve_identify(&f.serve, []transport.Header{{"Host", ""}, {"Authorization", good}}, context.allocator)
	testing.expect(t, !ok)
}

@(test)
service_serve_load_refuses_bad_roots_with_fixed_codes :: proc(t: ^testing.T) {
	roots := [?]string{"/", "/nonexistent-service-root-for-test", "/dev/null"}
	for root in roots {
		svc: sm.Service
		code := service_serve_load(root, &svc)
		testing.expectf(t, code == "root", "root %v gave %q", root, code)
		testing.expect(t, svc.catalog.rows == nil)
	}
}
