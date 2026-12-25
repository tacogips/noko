#+test
package runhost

import "core:testing"

// The expected view is written out here instead of reusing the helpers.
@(test)
test_historical_view_needs_every_fact :: proc(t: ^testing.T) {
	views := 0
	for op in Operation {
		for kind in Binding_Kind {
			for version in Policy_Version {
				for catalog in History_Catalog {
					for bits in 0 ..< 32 {
						f := History_Facts {
							cli = bits & 1 != 0, guarded = bits & 2 != 0, integrity = bits & 4 != 0,
							terminal = bits & 8 != 0, receipt = bits & 16 != 0,
							op = op, kind = kind, version = version, catalog = catalog,
						}
						got := history_decide(f)
						if catalog != .Historical {
							testing.expect(t, got == .Ordinary)
							continue
						}
						want := f.cli && !f.guarded && (op == .Status || op == .Resume) && kind == .Profile &&
							version == .Legacy && f.integrity && f.terminal && f.receipt
						testing.expect(t, got == (History_Decision.Final_View if want else History_Decision.Refused))
						if got == .Final_View {views += 1}
					}
				}
			}
		}
	}
	// Status and resume are the only two reachable views.
	testing.expect_value(t, views, 2)
}

@(test)
test_only_pre_plan_profile_bindings_are_candidates :: proc(t: ^testing.T) {
	testing.expect(t, history_binding(.Profile, .Legacy))
	testing.expect(t, !history_binding(.Profile, .Plan_1))
	testing.expect(t, !history_binding(.Ordinary, .Legacy))
	testing.expect(t, !history_binding(.Model, .Legacy))
	testing.expect(t, !history_binding(.Monitored, .Legacy))
}
