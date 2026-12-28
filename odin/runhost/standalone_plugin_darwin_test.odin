#+test
package runhost

import "core:testing"

@(test)
standalone_plugin_owner_and_receipt :: proc(t: ^testing.T) {
	plugin: Standalone_Plugin_Run
	own := Standalone_Run{plugin = &plugin}
	intent: Launch_Intent
	run := Launch_Run{standalone = &own, intent = &intent}
	// No successful resolution. The first refusal consumes the permission.
	testing.expect(t, !standalone_plugin_before_create(&run, 0, 0) && plugin.spent)
	plugin.resolved = true
	testing.expect(t, !standalone_plugin_before_create(&run, 0, 0))
	allowed := false
	testing.expect(t, standalone_plugin_spend(&allowed) && allowed && !standalone_plugin_spend(&allowed))

	id :: "demo/send"
	digest := [32]u8{0 = 42}
	right := Request{plugins = true, plugin_dir = "/right"}
	wrong := Request{plugins = true, plugin_dir = "/wrong"}
	seal, ok := standalone_plugin_seal(&right, id, digest)
	other, valid := standalone_plugin_seal(&wrong, id, digest)
	testing.expect(t, ok && valid && seal != other)
	testing.expect(t, standalone_plugin_worker_grant(right.plugin_dir, id, digest, seal, seal))
	testing.expect(t, !standalone_plugin_worker_grant(wrong.plugin_dir, id, digest, seal, seal))
	testing.expect(t, !standalone_plugin_worker_grant(right.plugin_dir, id, digest, other, seal),
	               "different standalone worker binding accepted")
	testing.expect(t, !standalone_plugin_worker_grant(right.plugin_dir, id, digest, seal, other))
	testing.expect(t, standalone_plugin_receipt(true, seal, seal, false))
	testing.expect(t, !standalone_plugin_receipt(true, other, seal, false), "stale standalone plugin seal accepted")
	testing.expect(t, !standalone_plugin_receipt(false, seal, seal, false))
	testing.expect(t, !standalone_plugin_receipt(true, seal, seal, true))
}
