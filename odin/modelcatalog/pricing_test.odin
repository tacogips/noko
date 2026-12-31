#+test
package modelcatalog

import "core:testing"
import mc "../modelconfig"
import pv "../providers"

@(test)
pricing_pins_the_instance_declaration_and_the_listing :: proc(t: ^testing.T) {
	snap, err := new(pv.Snapshot)
	if !testing.expect(t, err == nil) {return}
	defer free(snap)
	snap.revision, snap.reg_count = 7, 3
	model :: "fixture/rate"
	other :: "fixture/no-rate"
	for id, i in ([?]string{"fixture-another", "fixture-openai", "fixture-selected"}) {
		snap.regs[i].id, _ = pv.text_make(id)
		snap.regs[i].driver = .OpenAI if i == 1 else .OpenRouter
	}
	_ = pv.models_add(&snap.regs[1].custom, model)
	_ = pv.models_add(&snap.regs[2].custom, model)
	_ = pv.models_add(&snap.regs[0].custom, other)
	config := mc.Config{revision = 12}
	config.routes[.OpenRouter] = {source = .Test_Loopback, at = 1, models = {model, other}}
	select :: proc(s: ^pv.Snapshot, c: ^mc.Config, id, model: string, port: u16, at: i64) -> (Pricing_Pin, Pricing_Reason) {
		return pricing_admit(s, c, id, model, .OpenRouter, .OpenRouter_Api, port, at, context.allocator)
	}
	pin, reason := select(snap, &config, "fixture-selected", model, 1337, 2)
	testing.expect_value(t, reason, Pricing_Reason.Ready)
	testing.expect_value(t, pin, Pricing_Pin{"fixture-selected", model, .OpenRouter, .OpenRouter,
		.OpenRouter_Api, .Test_Loopback, 1337, 7, 12, 1})
	for denied in ([?]string{"fixture-another", "fixture-openai", "openrouter", "missing"}) {
		_, why := select(snap, &config, denied, model, 1337, 2)
		testing.expect_value(t, why, Pricing_Reason.Denied)
	}
	_, reason = select(snap, &config, "fixture-selected", model, 0, 2)
	testing.expect_value(t, reason, Pricing_Reason.Refresh_Required)
	_, reason = select(snap, &config, "fixture-selected", model, 1337, 0)
	testing.expect_value(t, reason, Pricing_Reason.Stale)

	// An explicit default can qualify along with membership, but a stale
	// declaration or default by itself is insufficient.
	config.routes[.OpenRouter].user = other
	_, reason = select(snap, &config, "fixture-selected", other, 1337, 2)
	testing.expect_value(t, reason, Pricing_Reason.Ready)
	config.routes[.OpenRouter].models = {model}
	_, reason = select(snap, &config, "fixture-selected", other, 1337, 2)
	testing.expect_value(t, reason, Pricing_Reason.Refresh_Required)
	snap.obs_count = 1
	snap.obs[0] = {id = snap.regs[2].id, driver = .OpenRouter, state = .Failed, at = 2}
	_, reason = select(snap, &config, "fixture-selected", model, 1337, 2)
	testing.expect_value(t, reason, Pricing_Reason.Unavailable)
}
