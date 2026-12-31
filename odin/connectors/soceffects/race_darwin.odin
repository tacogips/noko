package soc_effects

import "core:sys/posix"
import store "../intentstore"

when store.RACE_AUDIT {
	@(private)
	race_record :: proc(record: ^Record) {
		store.race_value(.Intent, record.id[:])
		store.race_value(.Previous, record.previous[:])
		store.race_value(.Plan, record.plan[:])
		store.race_value(.Tag, record.tag[:])
		store.race_value(.Parent, record.parent[:])
		store.race_value(.Generation, record.generation[:])
		store.race_value(.Wire, record.wire[:])
		store.race_value(.Evidence, record.evidence[:])
		store.race_value(.Launch, record.launch[:])
		store.race_value(.Owner, record.owner[:])
		store.race_value(.Rights, record.rights[:])
		if record.correlation_len <= MAX_ID {
			store.race_value(.Correlation, record.correlation[:record.correlation_len])
		}
		store.race_point(.Record_Fields, i64(record.category), {
			i64(record.kind), i64(record.ordinal), i64(record.phases),
			i64(record.issued), i64(record.expires), i64(record.acknowledged),
		})
	}

	@(private)
	race_authorization :: proc(auth: Authorization) {
		auth := auth
		store.race_value(.Intent, auth.intent[:])
		store.race_value(.Launch, auth.launch[:])
		store.race_value(.Wire, auth.wire[:])
		store.race_value(.Generation, auth.access.generation[:])
		store.race_value(.Owner, auth.access.owner[:])
		store.race_value(.Rights, auth.access.rights[:])
	}
}

@(private)
race_openat :: #force_inline proc(dir: posix.FD, name: cstring, flags: posix.O_Flags) -> posix.FD {
	when store.RACE_AUDIT {return store.race_openat(dir, name, flags)}
	else {return posix.openat(dir, name, flags)}
}

@(private)
race_close :: #force_inline proc(fd: posix.FD) -> posix.result {
	when store.RACE_AUDIT {return store.race_close(fd)}
	else {return posix.close(fd)}
}

@(private)
race_fsync :: #force_inline proc(fd: posix.FD) -> posix.result {
	when store.RACE_AUDIT {return store.race_fsync(fd)}
	else {return posix.fsync(fd)}
}

@(private)
race_predicate :: #force_inline proc(site: i64, value: bool, ordinal: u32 = 0) -> bool {
	when store.RACE_AUDIT {
		store.race_point(.Predicate, i64(value), {0 = site, 1 = i64(ordinal)})
	} else {
		_, _ = site, ordinal
	}
	return value
}

@(private)
race_record_check :: #force_inline proc(check: i64, kind: Kind, passed: bool) -> bool {
	when store.RACE_AUDIT {
		store.race_point(.Record_Check, i64(passed), {0 = check, 1 = i64(kind)})
		if !passed && check <= 8 {
			first := 1 if check == 8 else check + 1
			for skipped in first ..< 8 {
				store.race_point(.Record_Check, -1, {0 = skipped, 1 = i64(kind)})
			}
		}
	} else {
		_, _ = check, kind
	}
	return passed
}
