#+test
package soc_effects

import "core:crypto/cert_store"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:sys/posix"
import "core:time"
import "core:testing"
import secret "../secret"
import transport "../transport"

when #config(NOKO_X_PROCESSING_TLS_TEST, false) {
	@(test)
	x_processing_tls_sends_suffix_only_after_live_resolution :: proc(t: ^testing.T) {
		with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
			endpoint, fixture := os.lookup_env_alloc("NOKO_X_PROCESSING_TLS_PORT", context.allocator)
			defer delete(endpoint)
			port, valid := strconv.parse_u64(endpoint, 10)
			if !testing.expect(t, fixture && valid && port > 0 && port <= u64(max(u16))) {return}
			path, pinned := os.lookup_env_alloc("NOKO_X_PROCESSING_TLS_CA", context.allocator)
			defer delete(path)
			if !testing.expect(t, pinned && path != "") {return}
			cert, loaded := os.read_entire_file(path, context.allocator)
			if !testing.expect(t, loaded == nil) {return}
			defer delete(cert)
			roots: cert_store.Store
			cert_store.init(&roots)
			defer cert_store.destroy(&roots)
			if !testing.expect(t, cert_store.append_pem(&roots, cert) == nil) {return}
			token, ok := secret.make_secret("synthetic-processing-credential")
			if !testing.expect(t, ok) {return}
			defer secret.destroy(&token)

			f: Processing_Fixture
			f.token = token
			if !testing.expect(t, processing_fixture(&f, dir)) {return}
			grants := [1]transport.Test_Grant{{host = "api.x.com", address = {127, 0, 0, 1}, port = u16(port)}}
			f.setup.grants, f.setup.roots = grants[:], &roots
			f.ctx.fault = nil
			f.plan.materialize_prefix = proc(user: rawptr, ordinal: u32, _: Phase, prefix: []Phase_Result,
			                                 _: mem.Allocator) -> (Wire, bool) {
				f := (^Processing_Fixture)(user)
				wire := f.wire
				if len(prefix) != int(ordinal)-1 {return {}, false}
				if ordinal == 1 {return wire, true}
				id := string(prefix[0].correlation[:prefix[0].correlation_len])
				if id != "71" || prefix[0].evidence == {} {return {}, false}
				for &entry in prefix[1:] {
					if entry.evidence == {} || string(entry.correlation[:entry.correlation_len]) != id {return {}, false}
				}
				wire.correlation = id
				switch ordinal {
				case 2: wire.target, wire.body = "/2/media/upload/71/append", transmute([]u8)string("synthetic-segment")
				case 3: wire.target = "/2/media/upload/71/finalize"
				case 4:
					if prefix[2].evidence != (Digest{0 = 49}) || prefix[2].acknowledged != 17 {return {}, false}
					wire.target, wire.correlation = "/2/tweets", ""
					wire.body = transmute([]u8)string(`{"media":{"media_ids":["71"]}}`)
				case: return {}, false
				}
				return wire, true
			}
			f.plan.match = proc(_: rawptr, ordinal: u32, _: Phase, _: ^Wire, reply: ^Response,
			                    _: mem.Allocator) -> Receipt {
				if reply.status != 200 {return {}}
				body := string(reply.body)
				switch ordinal {
				case 1: if body == `{"id":"71"}` {return {.Complete, "71", {0 = 41}, 0}}
				case 2: if body == `{}` {return {.Complete, "71", {0 = 42}, 17}}
				case 3: if body == `{"state":"pending"}` {return {.Pending, "71", {0 = 43}, 17}}
				case 4: if body == `{"id":"81"}` {return {.Complete, "81", {0 = 44}, 17}}
				}
				return {}
			}
			f.plan.match_check = proc(_: rawptr, prior: ^Outcome, reply: ^Response, _: mem.Allocator) -> (Verified_Verdict, Receipt, time.Duration) {
				if reply.status == 200 && string(reply.body) == `{"id":"71","state":"succeeded"}` &&
				   prior.category == .Pending && prior.confirmed == 2 && prior.acknowledged == 17 {
					return .Effect, {.Complete, "71", {0 = 49}, 17}, 0
				}
				return .Invalid, {}, 0
			}
			for run in 0 ..< 4 {
				f.plan.action[1] += 1
				// The host interrupt is selected by which independently sealed
				// run it is handling.
				f.ctx.fault = proc(user: rawptr, at: Fault, ordinal: u32) -> bool {
					f := (^Processing_Fixture)(user)
					switch f.plan.action[1] {
					case 2: return at != .After_Receipt || ordinal != 3
					case 3: return at != .After_Resolution || ordinal != 3
					case 4: return at != .After_Wire || ordinal != 4
					}
					return true
				}
				approval, issued := issue(&f.ctx, &f.plan)
				if !testing.expect_value(t, issued, Category.Complete) {return}
				_, live := execute(&f.ctx, &f.plan, approval, {}, nil, context.allocator)
				_, fresh := status(&f.ctx, f.plan.access, approval.id, nil, context.allocator)
				switch run {
				case 0:
					testing.expect(t, live.category == .Complete && fresh.category == .Complete && fresh.confirmed == 4)
				case 1:
					testing.expect(t, live.category == .Unknown && fresh.category == .Pending && fresh.confirmed == 2)
					_, fresh = reconcile_processing(&f.ctx, &f.plan, approval.id, nil, context.allocator)
					testing.expect(t, fresh.category == .Partial && fresh.confirmed == 3)
				case 2:
					testing.expect(t, live.category == .Pending && fresh.category == .Partial && fresh.confirmed == 3)
				case 3:
					testing.expect(t, live.category == .Unknown && fresh.category == .Unknown && fresh.confirmed == 3)
				}
				_, reopened := execute(&f.ctx, &f.plan, approval, {}, nil, context.allocator)
				testing.expect(t, reopened.category == fresh.category && reopened.confirmed == fresh.confirmed)
			}
			testing.expect_value(t, f.resolve_count, 0)
		})
	}
}
