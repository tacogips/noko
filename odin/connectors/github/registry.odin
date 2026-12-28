// Anonymous registry reads. The snapshot client has its own host policy.
package connector_github

import "core:mem"
import "core:strings"
import "core:time"
import reg "../../pkgregistry"
import transport "../transport"
import http "../../../vendor/odin-http-client/odin/http"

@(private)
Registry_Stream :: struct {
	sink: reg.Sink,
	cancel: ^transport.Cancel,
}

@(private)
registry_stream :: proc(ctx: rawptr, bytes: []u8) -> http.Stream_Action {
	s := (^Registry_Stream)(ctx)
	if transport.cancelled(s.cancel) || !s.sink.write(s.sink.ctx, bytes) {return .Stop}
	return .Continue
}

@(private)
asset_location :: proc(value: string) -> bool {
	canonical := strings.has_prefix(value, "https://release-assets.githubusercontent.com/")
	with_default_port := strings.has_prefix(value, "https://release-assets.githubusercontent.com:443/")
	if (!canonical && !with_default_port) || strings.contains(value, "#") || strings.contains(value, "\\") {return false}
	uri, err := http.parse_uri(value, false)
	return err == .None && uri.port == 443 && uri.host == "release-assets.githubusercontent.com"
}

// Fetch through the production transport with the host policy of this operation.
fetch_registry :: proc(request: reg.Acquisition, sink: reg.Sink, cancel: ^transport.Cancel, allocator := context.allocator) -> transport.Code {
	return fetch_registry_with(request, sink, cancel, open_registry_client, nil, allocator)
}

@(private)
open_registry_client :: proc(_: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code {
	return transport.client_open(client, {hosts = hosts}, allocator)
}

Registry_Client_Open :: proc(ctx: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code

// The opener initializes the client in place, borrowing hosts until close.
// The caller owns ctx, cancel and sink for the duration of the fetch.
fetch_registry_with :: proc(request: reg.Acquisition, sink: reg.Sink, cancel: ^transport.Cancel,
                            open: Registry_Client_Open, ctx: rawptr, allocator := context.allocator) -> transport.Code {
	if open == nil || sink.write == nil {return .Invalid_Request}
	if transport.cancelled(cancel) {return .Cancelled}
	url := request.url
	host := "raw.githubusercontent.com"
	total := 30 * time.Second
	switch request.purpose {
	case .Denied: return .Invalid_Request
	case .Index:
		bound := reg.index_request(request.row, request.generation, request.limit, context.temp_allocator)
		if bound.purpose != .Index || bound.url != url {return .Invalid_Request}
	case .Release:
		bound := reg.release_request(request.row, request.name, request.version, url, request.digest, request.generation, context.temp_allocator)
		if bound.purpose != .Release || request.limit != reg.RELEASE_LIMIT || request.digest != bound.digest {return .Invalid_Request}
		host = "github.com"
		total = transport.MAX_TOTAL
	}
	s := Registry_Stream{sink, cancel}
	hosts := [1]string{host}
	client: transport.Client
	if error := open(ctx, &client, hosts[:], allocator); error != .None {return error}
	defer transport.client_close(&client)
	start := time.tick_now()
	response, failure := transport.perform(&client, {
		method = .GET, url = url, cancel = cancel, whole = true,
		limits = {body = request.limit, total = total},
		stream = registry_stream, stream_user = &s,
	})
	defer transport.response_destroy(&response)
	if failure.code != .None {return failure.code}
	if transport.cancelled(cancel) {return .Cancelled}
	if response.status == 200 {return .None}
	if request.purpose != .Release ||
	   (response.status != 301 && response.status != 302 && response.status != 303 &&
	    response.status != 307 && response.status != 308) {return .Protocol}
	location, count := transport.header_counted(&response, "Location")
	if count != 1 || len(location) > transport.MAX_LOCATION || !asset_location(location) {return .Redirect_Refused}
	left := total - time.tick_since(start)
	if left <= 0 {return .Timeout}

	// Location borrows the first response and never leaves this call.
	asset_hosts := [1]string{"release-assets.githubusercontent.com"}
	asset: transport.Client
	if error := open(ctx, &asset, asset_hosts[:], allocator); error != .None {return error}
	defer transport.client_close(&asset)
	body, asset_failure := transport.perform(&asset, {
		method = .GET, url = location, cancel = cancel, whole = true,
		limits = {body = request.limit, total = left},
		stream = registry_stream, stream_user = &s,
	})
	defer transport.response_destroy(&body)
	if asset_failure.code != .None {return asset_failure.code}
	if transport.cancelled(cancel) {return .Cancelled}
	return .None if body.status == 200 else .Protocol
}
