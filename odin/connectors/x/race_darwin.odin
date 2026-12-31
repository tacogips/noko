package x

import soc "../soceffects"

import auth "../auth"
import store "../intentstore"
import sa "../socialauth"

// These imports are used by the audit build.
_ :: soc

when store.RACE_AUDIT {
	@(private)
	race_x_authorization :: proc(request: soc.Authorization) {
		request := request
		store.race_value(.Intent, request.intent[:])
		store.race_value(.Launch, request.launch[:])
		store.race_value(.Wire, request.wire[:])
		store.race_value(.Generation, request.access.generation[:])
		store.race_value(.Owner, request.access.owner[:])
		store.race_value(.Rights, request.access.rights[:])
	}
}

@(private)
race_x_check :: #force_inline proc(site: i64, passed: bool) -> bool {
	when store.RACE_AUDIT {store.race_point(.Predicate, i64(passed), {0 = site})}
	else {_ = site}
	return passed
}

@(private)
race_revalidate :: #force_inline proc(env: ^sa.Env, binding: ^sa.Binding, role: i64) -> auth.Status {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Account_Revalidation, {0 = role})
	}
	status := sa.revalidate(env, binding)
	when store.RACE_AUDIT {store.race_end(scope, i64(status))}
	else {_ = role}
	return status
}
