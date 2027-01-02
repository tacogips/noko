#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"

// Run the same strict checks against the actual mounted filesystem in all
// three phases. Frozen equality is checked after all tools, before Detach.
@(private)
engine_mounted :: proc(r: ^Engine_Run, expected: ^di.Final_Inventory,
                       app_id: dd.ID, fresh: ^di.Manifest_Observations) -> Engine_Outcome {
	app, mount, o := engine_walk(r, true, true)
	if engine_bad(o) do return o
	if !mount_current(r.attachment, mount) || app.inventory != expected^ do return engine_refuse(.Stale)
	for target, i in ENGINE_TARGETS {
		if o = engine_tool(r, .Verify_Signature, target, true); engine_bad(o) do return o
		fresh.signatures[di.Code_Target(i)], o = engine_signature(r, target, app, true)
		if engine_bad(o) do return o
	}
	if o = engine_tool(r, .Validate_Ticket, .App, true); engine_bad(o) do return o
	if o = engine_tool(r, .Assess, .App, true); engine_bad(o) do return o
	final, current, checked := engine_walk(r, true, true)
	if engine_bad(checked) do return checked
	if final != app do return engine_refuse(.Stale)
	vm, err := verify_mounted_app(r.attachment, r.tool_authority, app.subject, {
		mount = current, only_noko_app = true, strict_code = true, resource_seal = true,
		empty_entitlements = true, ticket = true, assessed = true, inventory = final.subject,
	})
	if err != .None do return engine_tool_error(r, err, false)
	r.verified_mount = vm
	fresh.inventory = final.inventory
	fresh.app_ticket = {app_id, final.subject, .Passed}
	fresh.app_assessment = {.Execute, final.subject, .Passed}
	return engine_ok()
}

@(private)
engine_final_dmg :: proc(r: ^Engine_Run, id: dd.ID, fresh: ^di.Manifest_Observations) -> Engine_Outcome {
	o := engine_tool(r, .Validate_Ticket, .DMG)
	if engine_bad(o) do return o
	if o = engine_tool(r, .Verify_Signature, .DMG); engine_bad(o) do return o
	fresh.signatures[.Image], o = engine_signature(r, .DMG, {}, false)
	if engine_bad(o) do return o
	if o = engine_tool(r, .Assess, .DMG); engine_bad(o) do return o
	if o = engine_tool(r, .Verify_Image, .DMG); engine_bad(o) do return o
	fresh.image_ticket = {id, r.image.digest, .Passed}
	fresh.image_assessment = {.Open_Primary_Signature, r.image.digest, .Passed}
	return engine_ok()
}
