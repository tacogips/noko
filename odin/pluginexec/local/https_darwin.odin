#+build darwin
// Which requests a configured catalog may cause. HTTPS goes through the
// connector transport only; plain HTTP stays on loopback.
// Contract: docs/migration/noko-plugin-catalog.md
package pluginexec_local

import "base:runtime"
import "core:strconv"
import "core:strings"
import "core:time"
import px ".."
import transport "../../connectors/transport"
import http "../../../vendor/odin-http-client/odin/http"

// Empty in every shipped build. A value selects one seeded defect.
@(private)
LOCAL_MUTANT :: #config(PLUGINEXEC_MUTANT, "")

@(private)
ARCHIVE_REDIRECTS :: 3

@(private)
INDEX_FAILED :: "plugin catalog request failed: "
@(private)
ARCHIVE_FAILED :: "plugin archive request failed: "

@(private)
Route :: enum u8 {
	Refused, // the zero value allows nothing
	Loopback,
	Https,
}

@(private)
route_of :: proc(url: string) -> Route {
	target, err := http.parse_uri(url, true)
	if err != .None {return .Refused}
	if target.tls {
		return target.kind == .Dns && target.port == 443 ? .Https : .Refused
	}
	return target.loopback ? .Loopback : .Refused
}

// Where the archive of a release is fetched from. An HTTPS catalog never leads
// to plain HTTP, and a loopback catalog never leads off this machine. lost says
// that the address could not be built, which refuses nothing about the release.
// lifetime: url borrows archive_url or lives in allocator.
@(private)
archive_address :: proc(catalog_url, archive_url: string, allocator := context.allocator) -> (url: string, route: Route, lost: bool) {
	catalog := route_of(catalog_url)
	archive := route_of(archive_url)
	switch catalog {
	case .Https:
		if archive == .Https {return archive_url, .Https, false}
	case .Loopback:
		if archive == .Loopback {return archive_url, .Loopback, false}
		if archive == .Https {
			// A published address is served by the loopback mirror itself.
			mirror, _ := http.parse_uri(catalog_url, true)
			published, _ := http.parse_uri(archive_url, true)
			joined, joined_error := strings.concatenate({"http://", mirror.authority, published.origin}, allocator)
			if joined_error != nil || len(joined) != len("http://") + len(mirror.authority) + len(published.origin) {return "", .Refused, true}
			return joined, .Loopback, false
		}
	case .Refused:
	}
	return "", .Refused, false
}

@(private)
problem_of :: proc(prefix, reason: string) -> string {
	text, err := strings.concatenate({prefix, reason})
	// The caller tests for a non-empty problem.
	return err == nil ? text : prefix
}

// One GET without credential or extra header. The body is a copy owned by
// context.allocator.
@(private)
https_get :: proc(s: ^Session, url: string, limit: int, index: bool, prefix: string) -> (body: []u8, problem: string) {
	options := transport.Options{test = s.env.transport}
	hosts: [1]string
	request := transport.Request {
		method = .GET,
		url    = url,
		limits = {
			body     = u64(limit),
			connect  = 10 * time.Second,
			head     = 30 * time.Second,
			idle     = 30 * time.Second,
			total    = index ? 30 * time.Second : 120 * time.Second,
			attempts = 1,
		},
	}
	follow := !index
	when LOCAL_MUTANT == "follow_index" {
		follow = true
	}
	if follow {
		options.any_host = true
		request.limits.redirects = ARCHIVE_REDIRECTS
	} else {
		target, err := http.parse_uri(url, true)
		if err != .None {return nil, problem_of(prefix, "invalid request")}
		hosts[0] = strings.to_lower(target.host)
		// lifetime: hosts is a local array and outlives the client below.
		options.hosts = hosts[:]
	}

	client: transport.Client
	// The heap allocator is thread safe, as the transport requires.
	if code := transport.client_open(&client, options, runtime.heap_allocator()); code != .None {
		return nil, problem_of(prefix, transport.code_text(code))
	}
	defer transport.client_close(&client)
	response, failure := transport.perform(&client, request)
	// Declared after client_close, so the response is freed first.
	defer transport.response_destroy(&response)
	if failure.code != .None {return nil, problem_of(prefix, transport.code_text(failure.code))}
	if response.status != 200 {
		digits: [24]u8
		return nil, problem_of(prefix, problem_of("HTTP ", strconv.write_int(digits[:], i64(response.status), 10)))
	}
	if !index {
		if _, partial := transport.header(&response, "Content-Range"); partial {
			return nil, problem_of(prefix, transport.code_text(.Protocol))
		}
	}
	copied, copy_error := make([]u8, len(response.body))
	if copy_error != nil {return nil, problem_of(prefix, transport.code_text(.Memory))}
	copy(copied, response.body)
	return copied, ""
}

// The body is owned by context.allocator. problem is a complete message.
@(private)
fetch_index :: proc(s: ^Session, catalog: Catalog) -> (body: []u8, problem: string) {
	if f := s.env.fault; f != nil {
		f.fetches += 1
		if f.refuse_fetch {return nil, problem_of(INDEX_FAILED, "refused by the test")}
		if f.catalog_index != nil {return f.catalog_index, ""}
		if f.in_memory {return nil, problem_of(INDEX_FAILED, "no in-memory index")}
		f.transports += 1
	}
	switch route_of(catalog.url) {
	case .Refused:
		return nil, "invalid plugin catalog endpoint"
	case .Loopback:
		data, ok := fetch_loopback(catalog.url, px.MAX_INDEX_BYTES)
		if !ok {return nil, problem_of(INDEX_FAILED, "loopback request failed")}
		return data, ""
	case .Https:
		return https_get(s, catalog.url, px.MAX_INDEX_BYTES, true, INDEX_FAILED)
	}
	return nil, "invalid plugin catalog endpoint"
}

@(private)
fetch_archive :: proc(s: ^Session, offer: ^Offer) -> (body: []u8, problem: string) {
	if f := s.env.fault; f != nil {
		f.archive_fetches += 1
		if f.catalog_archive != nil {return f.catalog_archive, ""}
		if f.in_memory {return nil, problem_of(ARCHIVE_FAILED, "no in-memory archive")}
		f.transports += 1
	}
	switch offer.route {
	case .Refused:
		return nil, "invalid release archive address"
	case .Loopback:
		data, ok := fetch_loopback(offer.archive, MAX_ARCHIVE_BYTES)
		if !ok {return nil, problem_of(ARCHIVE_FAILED, "loopback request failed")}
		return data, ""
	case .Https:
		return https_get(s, offer.archive, MAX_ARCHIVE_BYTES, false, ARCHIVE_FAILED)
	}
	return nil, "invalid release archive address"
}
