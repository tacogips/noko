package connector_transport

import "core:time"
import http "../../../vendor/odin-http-client/odin/http"

// The HTTP caller borrows Hop_Ctx; its TLS and deadline workers keep using
// the original connection. Only the foreground exchange enters this gate.
@(private)
gate_first_write :: proc(ctx: ^Hop_Ctx, connection: http.Conn) -> http.Conn {
	ctx.send_conn = connection
	return {
		user = ctx, start = connection.start,
		read = proc(user: rawptr, bytes: []u8) -> (int, http.Io_Status) {
			c := &(^Hop_Ctx)(user).send_conn
			return c.read(c.user, bytes)
		},
		write = proc(user: rawptr, bytes: []u8) -> (int, http.Io_Status) {
			hop := (^Hop_Ctx)(user)
			c := &hop.send_conn
			if !hop.send_started {
				if !admission_live(hop.before_send) {
					hop.send_refused = true
					return 0, .Error
				}
				hop.send_started = true
				test := hop.client.options.test
				if test != nil && test.first_write_admitted != nil {test.first_write_admitted(test.ctx)}
			} else if !admission_live(hop.admission) {
				// A later write belongs to the same launched effect. Its
				// authority must still be live, independent of plan expiry.
				return 0, .Error
			}
			return c.write(c.user, bytes)
		},
		set_timeout = proc(user: rawptr, duration: time.Duration) -> bool {
			c := &(^Hop_Ctx)(user).send_conn
			return c.set_timeout(c.user, duration)
		},
		set_deadline = proc(user: rawptr, deadline: i64) {
			c := &(^Hop_Ctx)(user).send_conn
			c.set_deadline(c.user, deadline)
		},
		fired = proc(user: rawptr) -> bool {
			c := &(^Hop_Ctx)(user).send_conn
			return c.fired(c.user)
		},
		close = proc(user: rawptr) {
			c := &(^Hop_Ctx)(user).send_conn
			c.close(c.user)
		},
		now = proc(user: rawptr) -> i64 {
			c := &(^Hop_Ctx)(user).send_conn
			return c.now(c.user)
		},
	}
}
