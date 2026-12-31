package connector_transport

import "core:sys/posix"
import "core:strings"
import http "../../../vendor/odin-http-client/odin/http"
import secret "../secret"

// Stream into private staging under an already authorized parent descriptor.
// The caller owns parent throughout the call and supplies an admission that
// also verifies the named parent still refers to the held directory.
download_at :: proc(c: ^Client, r: Request, parent: posix.FD, leaf: string,
                    probe: Save_Probe = {}) -> (u64, string, int, Failure) {
	if c == nil || !c.ready || r.stream != nil || !admission_live(r.admission) {
		return 0, "", 0, {code = .Invalid_Request}
	}
	dir := posix.openat(parent, ".", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if dir < 0 {return 0, "", 0, {code = .File}}
	p: Part
	if !part_create_owned(&p, i32(dir), leaf, false, probe) {return 0, "", 0, {code = .File}}
	defer part_abort(&p)
	request := r
	request.whole = true
	sink := Checked_Download{fd = p.fd}
	if credential, present := r.credential.?; present {
		sink.token = secret.expose(credential.value)
	}
	// Build a prefix table once so a matching token split across arbitrary
	// transport chunks is refused without retaining the body in memory.
	if len(sink.token) > secret.MAX_BYTES {return 0, "", 0, {code = .Invalid_Request}}
	prefix, err := make([]u16, len(sink.token))
	if err != nil {return 0, "", 0, {code = .Memory}}
	defer delete(prefix)
	if len(sink.token) != 0 {
		k := 0
		for i in 1..<len(sink.token) {
			for k > 0 && sink.token[k] != sink.token[i] {k = int(prefix[k-1])}
			if sink.token[k] == sink.token[i] {k += 1}
			prefix[i] = u16(k)
		}
		sink.prefix = prefix
	}
	request.stream, request.stream_user = checked_download_write, &sink
	resp, fault := run(c, request, -1)
	defer response_destroy(&resp)
	if fault.code != .None {return 0, "", fault.status, fault}
	if resp.status != 200 || !admission_live(r.admission) {
		return 0, "", resp.status, {code = .Protocol, delivery = .Answered, status = resp.status}
	}
	content_type, count := header_counted(&resp, "Content-Type")
	if count > 1 || len(content_type) > 255 || !valid_value(content_type) ||
	   sink.token != "" && strings.contains(content_type, sink.token) {
		return 0, "", resp.status, {code = .Protocol, delivery = .Answered, status = resp.status}
	}
	// The response owns the header text. Return a copy in the caller's scratch.
	copied, copied_error := strings.clone(content_type, context.temp_allocator)
	if copied_error != nil {return 0, "", resp.status, {code = .Memory, delivery = .Answered, status = resp.status}}
	if !probe_passes(probe, .Close) || !part_seal(&p) ||
	   !probe_passes(probe, .Publish) || !admission_live(r.admission) || !part_publish(&p) {
		return 0, "", resp.status, {code = .File, delivery = .Answered, status = resp.status}
	}
	if !probe_passes(probe, .Sync_Dir) || posix.fsync(posix.FD(p.dir)) != .OK {
		return resp.count, "", resp.status, {code = .File, delivery = .Answered, status = resp.status, published = true}
	}
	return resp.count, copied, resp.status, {}
}

@(private)
Checked_Download :: struct {
	fd: i32,
	token: string,
	prefix: []u16,
	matched: int,
}

@(private)
checked_download_write :: proc(ctx: rawptr, data: []u8) -> http.Stream_Action {
	s := (^Checked_Download)(ctx)
	if s.token != "" {
		for byte in data {
			n := s.matched
			for n > 0 && s.token[n] != byte {n = int(s.prefix[n-1])}
			if s.token[n] == byte {n += 1}
			if n == len(s.token) {return .Stop}
			s.matched = n
		}
	}
	return .Continue if write_all(s.fd, data) else .Stop
}
