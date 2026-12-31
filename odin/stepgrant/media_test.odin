#+test
package stepgrant

import "core:testing"

@(test)
media_mask_has_one_canonical_version :: proc(t: ^testing.T) {
	for raw in 0 ..< 256 {
		encoded := [2]u8{1, u8(raw)}
		mask, ok := media_from_bits(encoded)
		testing.expect_value(t, ok, raw >= 1 && raw <= 15)
		if !ok {continue}
		check, valid := media_bits(mask)
		testing.expect(t, valid && check == encoded)
		testing.expect(t, admit_media(mask, mask, mask))
		for other in 0 ..< 256 {
			candidate := transmute(Media_Needs)u8(other)
			testing.expect_value(t, admit_media(mask, mask, candidate), other == raw)
			testing.expect_value(t, admit_media(mask, candidate, mask), other == raw)
		}
	}
	_, ok := media_from_bits({2, 1})
	testing.expect_value(t, ok, false)
	for op in Media_Authority {
		wire, valid := media_bits({op})
		testing.expect(t, valid && wire == [2]u8{1, u8(1) << u8(op)})
	}
}

@(test)
forged_legacy_bits_never_grant_access :: proc(t: ^testing.T) {
	for position in 0 ..< 16 {
		hole := transmute(Needs)(u16(1) << uint(position))
		if hole - ALL == {} {continue}
		for forged in ([2]Needs{hole, hole + ALL}) {
			testing.expect(t, !valid_needs(forged))
			testing.expect_value(t, admit_run(forged, forged), Verdict.Refused)
			testing.expect_value(t, admit_run({}, forged), Verdict.Refused)
			testing.expect_value(t, admit_run(forged, {}), Verdict.Refused)
			for safety in ([2]bool{false, true}) {
				verdict, live := admit_resume(forged, forged, true, safety)
				testing.expect(t, verdict == .Refused && live == {})
				verdict, live = admit_resume(forged, {}, true, safety)
				testing.expect(t, verdict == .Refused && live == {})
			}
			_, narrows := narrow(forged, forged)
			testing.expect_value(t, narrows, false)
			_, narrows = narrow(forged, {})
			testing.expect_value(t, narrows, false)
			g := Grant{given = forged}
			_, sealed := seal(&g)
			testing.expect_value(t, sealed, false)
		}
	}
}
