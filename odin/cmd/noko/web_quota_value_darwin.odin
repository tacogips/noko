#+build darwin
package main

import q "../../agentquota"
import "../../quotacli"
import qq "../../quotaquery"
import gql "../../../vendor/odin-graphql/graphql"

// Storage stays in the request frame through gql.execute_single_json.
Quota_Graphql_Storage :: struct {
	outer: [4]gql.Field_Value,
	sample: [9]gql.Field_Value,
	windows: [2][7]gql.Field_Value,
	rows: [2]gql.Value,
	credits: [9]gql.Field_Value,
	headroom: [4]gql.Field_Value,
}

@(private = "file")
quota_number :: proc(value: u64, valid: ^bool) -> gql.Value {
	if value > qq.MAX_MEASURE {
		valid^ = false
		return gql.v_null()
	}
	return gql.v_int(i64(value))
}

@(private = "file")
quota_optional :: proc(value: q.Optional_U64, valid: ^bool) -> gql.Value {
	if !value.present {return gql.v_null()}
	return quota_number(value.value, valid)
}

@(private = "file")
quota_optional_bool :: proc(value: q.Optional_Bool) -> gql.Value {
	if !value.present {return gql.v_null()}
	return gql.v_bool(value.value)
}

@(private = "file")
quota_expired :: proc(reset: q.Optional_U64, received: u64) -> gql.Value {
	switch quotacli.reset_state(reset.present, reset.value, received) {
	case .Absent: return gql.v_null()
	case .Pending: return gql.v_bool(false)
	case .Expired: return gql.v_bool(true)
	}
	return gql.v_null()
}

// Encodes a checked quotaquery.view. No returned slice survives storage reuse.
graphql_value :: proc(view: qq.View, storage: ^Quota_Graphql_Storage) -> (gql.Value, bool) {
	if storage == nil {return {}, false}
	s := view.snapshot
	if s.window_count > len(storage.rows) {return {}, false}
	valid := true
	for i in 0 ..< int(s.window_count) {
		w := s.windows[i]
		storage.windows[i] = {
			{"name", gql.v_str(quotacli.window_name(w.name))},
			{"duration_seconds", quota_optional(w.duration_seconds, &valid)},
			{"used_percent", quota_optional(w.used_percent, &valid)},
			{"remaining_percent", quota_optional(w.remaining_percent, &valid)},
			{"hit", gql.v_bool(w.hit)},
			{"reset_ms", quota_optional(w.reset_ms, &valid)},
			{"expired", quota_expired(w.reset_ms, s.received_ms)},
		}
		storage.rows[i] = gql.v_obj(storage.windows[i][:])
	}
	c := s.credits
	credits := gql.v_null()
	if c.present {
		storage.credits = {
			{"unit", gql.v_str("usd" if c.unit == .USD else "provider_credits")},
			{"enabled", quota_optional_bool(c.enabled)},
			{"unlimited", quota_optional_bool(c.unlimited)},
			{"used", quota_optional(c.used, &valid)},
			{"limit", quota_optional(c.limit, &valid)},
			{"balance", quota_optional(c.balance, &valid)},
			{"used_percent", quota_optional(c.used_percent, &valid)},
			{"reset_ms", quota_optional(c.reset_ms, &valid)},
			{"expired", quota_expired(c.reset_ms, s.received_ms)},
		}
		credits = gql.v_obj(storage.credits[:])
	}
	storage.sample = {
		{"route", gql.v_str(quotacli.route_name(s.key.route))},
		{"source", gql.v_str(quotacli.source_name(s.key.source))},
		{"observed_ms", quota_number(s.observed_ms, &valid)},
		{"received_ms", quota_number(s.received_ms, &valid)},
		{"freshness", gql.v_str("fresh" if s.freshness == .Fresh else "stale")},
		{"any_limit_hit", gql.v_bool(s.any_limit_hit)},
		{"earliest_reset_ms", quota_optional(s.earliest_reset_ms, &valid)},
		{"windows", gql.v_list(storage.rows[:s.window_count])},
		{"credits", credits},
	}
	h := view.headroom
	headroom := gql.v_null()
	if h.present {
		storage.headroom = {
			{"remaining_numerator", quota_number(h.remaining_numerator, &valid)},
			{"remaining_denominator", quota_number(h.remaining_denominator, &valid)},
			{"rate_limited", gql.v_bool(h.rate_limited)},
			{"reset_ms", quota_optional(h.reset_ms, &valid)},
		}
		headroom = gql.v_obj(storage.headroom[:])
	}
	if !valid {return {}, false}
	storage.outer = {
		{"vendor", gql.v_str(view.vendor)},
		{"status", gql.v_str(view.status)},
		{"sample", gql.v_obj(storage.sample[:])},
		{"headroom", headroom},
	}
	return gql.v_obj(storage.outer[:]), true
}

// A conservative value for engine byte and node budgets. Non-null objects,
// widest field values, and false booleans cover every omitted or null member.
@(private)
quota_sizing_view :: proc() -> qq.View {
	digits := q.Optional_U64{true, qq.MAX_MEASURE}
	reset := q.Optional_U64{true, qq.MAX_EPOCH_MS}
	row := q.Window{
		name = .Billing_Cycle, duration_seconds = {true, u64(max(u32))},
		used_percent = digits, remaining_percent = {true, qq.PERCENT_FULL}, reset_ms = reset,
	}
	return {
		vendor = "antigravity", status = "available",
		snapshot = {
			key = {route = .Antigravity, source = .Allowance},
			observed_ms = qq.MAX_EPOCH_MS - 1, received_ms = qq.MAX_EPOCH_MS - 1,
			freshness = .Fresh, earliest_reset_ms = reset,
			windows = {row, row}, window_count = 2,
			credits = {
				present = true, unit = .Provider_Credits, enabled = {true, false}, unlimited = {true, false},
				used = digits, limit = digits, balance = digits, used_percent = digits, reset_ms = reset,
			},
		},
		headroom = {
			present = true, remaining_numerator = qq.PERCENT_FULL, remaining_denominator = qq.PERCENT_FULL,
			reset_ms = reset,
		},
	}
}
