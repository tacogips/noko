#+build darwin
#+test
package connector_host

import "core:testing"

@(test)
a_store_with_a_superseded_pin_opens_and_never_runs :: proc(t: ^testing.T) {
	// Pins from the shipped lock at 604dc737, before the PDF revision changed.
	OLD :: [2]string{
		"c3b2be1e2e4474cfac536f61907de80286fad04cfe5912784075760cbf3b7eca",
		"cf9b3845f145524ac499524c6cbd8f4f6931745219165d35410f4801c956b448",
	}
	CSV_ROUTE :: 0
	PDF_ROUTE :: 2
	csv_text := "name,value\nalpha,42\n"
	csv := transmute([]u8)csv_text
	pdf := two_page_pdf(context.allocator)
	defer delete(pdf)
	for literal, index in OLD {
		release := u32(index + 1)
		old, ok := hex_decode(literal)
		if !testing.expect(t, ok) {return}
		lab: Lab
		lab_make(t, &lab)
		fake := new_fake()
		// lifetime: this iteration owns fake through all calls using env.
		env := fake_env(&fake, context.allocator)
		if !testing.expect(t, write_file(lab.input, "a.csv", csv, 0o600)) {return}
		if !testing.expect(t, write_file(lab.input, "a.pdf", pdf, 0o600)) {return}
		csv_args := bring_up(t, &lab, CSV_ROUTE, release, "a.csv", csv, BASE_TIME + 60, env)
		pdf_args := bring_up(t, &lab, PDF_ROUTE, release, "a.pdf", pdf, BASE_TIME + 60, env)

		{
			s: Store
			if !testing.expect_value(t, store_open(&s, lab.store, false), Reason.None) {return}
			defer store_close(&s)
			image := s.img
			image.slots[PDF_ROUTE].pin = old
			p, why := publish(&s, image, false)
			if !testing.expect_value(t, p, Publish.Done) {return}
			testing.expect_value(t, why, Reason.None)

			image.slots[PDF_ROUTE].pin[0] ~= 1
			p, why = publish(&s, image, false)
			if !testing.expect_value(t, p, Publish.Failed) {return}
			testing.expect_value(t, why, Reason.Corrupt)
		}

		ins := inspect(t, &lab, PDF_ROUTE, env)
		testing.expect(t, !ins.verified)
		testing.expect_value(t, ins.slot.pin, old)
		testing.expect_value(t, ins.slot.state, Slot_State.Active)
		legacy := pdf_args
		legacy.pin = old
		{
			probe: Handler_Probe
			// lifetime: this block owns probe until the prior observation is restored.
			outer := observe(&probe)
			defer observe(outer)
			requests := [2]Args{legacy, pdf_args}
			for args in requests {
				_, why := invoke_in(&lab, PDF_ROUTE, args, env)
				testing.expect_value(t, why, Reason.Substituted)
				testing.expect_value(t, resolve_in(&lab, PDF_ROUTE, args, env), Reason.Substituted)
			}
			testing.expect_value(t, probe.calls[.Pdf_Info], 0)
		}
		_, csv_why := invoke_in(&lab, CSV_ROUTE, csv_args, env)
		testing.expect_value(t, csv_why, Reason.None)

		slot, why := change(t, &lab, .Revoke, PDF_ROUTE, legacy, env)
		testing.expect_value(t, why, Reason.None)
		legacy.generation = slot.generation
		legacy.expires = BASE_TIME + 60
		legacy.content = sha256(pdf)
		_, why = change(t, &lab, .Activate, PDF_ROUTE, legacy, env)
		testing.expect_value(t, why, Reason.Substituted)
		slot, why = change(t, &lab, .Remove, PDF_ROUTE, legacy, env)
		testing.expect_value(t, why, Reason.None)
		testing.expect_value(t, slot.state, Slot_State.Absent)
		slot, why = change(t, &lab, .Install, PDF_ROUTE, Args{
			generation = slot.generation, pin = pdf_args.pin, release = release,
		}, env)
		testing.expect_value(t, why, Reason.None)
		testing.expect_value(t, slot.pin, pdf_args.pin)
		testing.expect(t, inspect(t, &lab, PDF_ROUTE, env).verified)
	}
}
