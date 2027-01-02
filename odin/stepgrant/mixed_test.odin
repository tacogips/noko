#+test
package stepgrant

import "core:testing"

@(test)
mixed_exact_grants :: proc(t: ^testing.T) {
	need := Needs{.Command,.Plugin}
	testing.expect(t,admit_run(need,need) == .Granted)
	for given in ([4]Needs{{},{.Command},{.Plugin},{.Command,.Plugin,.Records}}) {
		testing.expect(t,admit_run(need,given) == .Refused,"mixed admission needs both and only those grants")
	}
	grant, live := admit_resume(need,need,true,false)
	testing.expect(t,grant == .Granted && live == need)
	refusal, no_grant := admit_resume(need,need,false,false)
	testing.expect(t,refusal == .Refused && no_grant == {})
	_, safety := admit_resume(need,need,true,true)
	testing.expect(t,safety == {})
	child, allowed := narrow(live,{.Plugin})
	testing.expect(t,allowed && child == {.Plugin})
}
