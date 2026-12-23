#+build darwin
package providertransport

// Child side of the trust exchange (docs/migration/noko-transport-trust.md).
// Its only job is the blocking OS evaluation that the session owner must not
// run itself. It reads one request until EOF, evaluates with the OS server
// policy for the exact SNI name of the destination, system anchors, current
// dates and no network fetch, writes one reply and exits. There is no option,
// override or custom anchor. Every handle is released on every exit.

import "core:c"
import "core:mem"
import CF "core:sys/darwin/CoreFoundation"

foreign import childsec "system:Security.framework"
foreign import childcf "system:CoreFoundation.framework"

@(default_calling_convention = "c")
foreign childsec {
	@(private)
	SecCertificateCreateWithData :: proc(alloc: rawptr, data: rawptr) -> rawptr ---
	@(private)
	SecCertificateCopyData :: proc(cert: rawptr) -> rawptr ---
	@(private)
	SecTrustCreateWithCertificates :: proc(certs: rawptr, policies: rawptr, trust: ^rawptr) -> i32 ---
	@(private)
	SSLCopyPeerCertificates :: proc(ctx: rawptr, certs: ^rawptr) -> i32 ---
}

@(default_calling_convention = "c")
foreign childcf {
	@(private)
	CFDataCreate :: proc(alloc: rawptr, bytes: rawptr, n: int) -> rawptr ---
	@(private)
	CFDataGetLength :: proc(data: rawptr) -> int ---
	@(private)
	CFDataGetBytePtr :: proc(data: rawptr) -> rawptr ---
}

// Evaluates one chain, leaf first. Trusted only when every status and handle
// is good and the OS accepts. A refusal by the OS is Denied. A setup failure
// that proves nothing about the chain is Failed.
@(private)
trust_evaluate :: proc(dest: Destination, certs: [][]u8) -> Trust_Verdict {
	host := host_of(dest)
	if len(host) == 0 || len(host) >= 128 || len(certs) == 0 || len(certs) > TRUST_MAX_CERTS { return .Failed }
	hc: [128]u8
	copy(hc[:], host)

	refs: [TRUST_MAX_CERTS]rawptr
	made := 0
	defer for i in 0 ..< made { CFRelease(refs[i]) }
	for der in certs {
		data := CFDataCreate(nil, raw_data(der), len(der))
		if data == nil { return .Failed }
		ref := SecCertificateCreateWithData(nil, data)
		CFRelease(data)
		if ref == nil { return .Denied } // not a certificate
		refs[made] = ref
		made += 1
	}
	chain := CFArrayCreate(nil, &refs[0], made, nil) // the refs stay owned above
	if chain == nil { return .Failed }
	defer CFRelease(chain)

	name := rawptr(CF.StringCreateWithCString(nil, cstring(raw_data(hc[:])), CF.StringEncoding(CF_UTF8)))
	if name == nil { return .Failed }
	defer CFRelease(name)
	policy := SecPolicyCreateSSL(1, name)
	if policy == nil { return .Failed }
	defer CFRelease(policy)

	trust: rawptr
	if SecTrustCreateWithCertificates(chain, policy, &trust) != 0 || trust == nil { return .Failed }
	defer CFRelease(trust)
	if SecTrustSetNetworkFetchAllowed(trust, 0) != 0 { return .Failed }
	cferr: rawptr
	if SecTrustEvaluateWithError(trust, &cferr) != 0 {
		if cferr != nil { CFRelease(cferr) }
		return .Trusted
	}
	if cferr != nil { CFRelease(cferr) }
	return .Denied
}

// Serves the one exchange on fd and returns the process exit code. Blocking by
// design. The owner kills this process on any stop.
trust_child_serve :: proc(fd: c.int) -> c.int {
	buf := make([]u8, TRUST_REQUEST_MAX + 1)
	defer { mem.zero_explicit(raw_data(buf), len(buf)); delete(buf) }
	n := 0
	for {
		r := c_recv(fd, raw_data(buf[n:]), uint(len(buf[n:])), 0)
		if r == 0 { break }
		if r < 0 {
			if c_errno_loc()^ == EINTR { continue }
			return 1
		}
		n += r
		if n > TRUST_REQUEST_MAX { return 1 }
	}
	certs: [TRUST_MAX_CERTS][]u8
	id, count, ok := trust_request_decode(buf[:n], &certs)
	if !ok { return 1 }
	verdict := trust_evaluate(id.dest, certs[:count])
	reply: [TRUST_REPLY_BYTES]u8
	trust_reply_encode(&reply, id, verdict)
	sent := 0
	for sent < len(reply) {
		r := c_send(fd, raw_data(reply[sent:]), uint(len(reply) - sent), 0)
		if r > 0 {
			sent += r
		} else if r < 0 && c_errno_loc()^ == EINTR {
			continue
		} else {
			return 1
		}
	}
	return 0
}
