#+build darwin
#+test
package runhost

import "core:sys/posix"
import "core:testing"

pin_of :: proc(b: u8) -> (p: [32]u8) {
	for i in 0 ..< 32 {p[i] = b + u8(i)}
	return
}

// The final checkpoint of session_read and model_operation shares this
// recheck. Loss, substitution and a wrong pin all fail.
@(test)
instance_pin_final_recheck_rejects_loss_and_substitution :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-pin-XXXXXX")
	root_fd, device, _, rr := walk_root(root)
	if !testing.expect(t, rr == .None) {return}
	defer close_fd(root_fd)
	pin := pin_of(1)
	testing.expect(t, write_immutable(root_fd, INSTANCE_PIN_NAME, pin[:], device) == .None)
	got: [32]u8
	fd, r := session_open_file(root_fd, INSTANCE_PIN_NAME, device, got[:])
	if !testing.expect(t, r == .None && got == pin) {return}
	defer close_fd(fd)
	testing.expect(t, instance_pin_final_ok(root_fd, fd, device, pin))
	testing.expect(t, !instance_pin_final_ok(root_fd, fd, device, pin_of(9)))
	// Substitute a different file under the same name.
	testing.expect(t, posix.unlinkat(posix.FD(root_fd), INSTANCE_PIN_NAME, {}) == .OK)
	other := pin_of(7)
	testing.expect(t, write_immutable(root_fd, INSTANCE_PIN_NAME, other[:], device) == .None)
	testing.expect(t, !instance_pin_final_ok(root_fd, fd, device, pin))
	// Delete it.
	testing.expect(t, posix.unlinkat(posix.FD(root_fd), INSTANCE_PIN_NAME, {}) == .OK)
	testing.expect(t, !instance_pin_final_ok(root_fd, fd, device, pin))
	// The model checkpoint fails closed on the same loss and on a nil context.
	mf := Model_Final{root = root_fd, host = root_fd, device = device, pin_fd = fd, pin = pin, has_pin = true}
	testing.expect(t, !model_final_check(&mf))
	testing.expect(t, !model_final_check(nil))
}
