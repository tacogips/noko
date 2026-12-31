package flowplan

import spec "../connectors/googlemarketing/spec"

googlemarketing_workflow_lookup :: proc(local: string) -> Social_Row {
	return googlemarketing_workflow_row(spec.resolve(local))
}

googlemarketing_workflow_row :: proc(id: spec.ID) -> Social_Row {
	row := spec.get(id)
	if !spec.saved(row) {return {}}
	return {u16(id), row.name, .Required if spec.effects(row) else .None}
}

@(private)
Google_Marketing_Decode :: struct {
	fields: spec.Fields,
	seen: [spec.Field]bool,
}

@(private)
googlemarketing_field_names :: #partial [spec.Field]string{
	.Customer_Id = "customerId", .Query = "query", .Request_Json = "requestJson",
	.Target_Account = "targetAccount", .Metric = "metric", .Dimension = "dimension",
	.Date_Range = "dateRange", .Api_Version = "apiVersion", .Property = "property", .Site = "site",
	.Name = "name", .Budget_Micros = "budgetMicros", .Resource_Name = "resourceName", .App = "app",
	.Manager_Customer_Id = "managerCustomerId", .Currency_Code = "currencyCode", .Time_Zone = "timeZone",
	.Client_Customer_Id = "clientCustomerId",
}

@(private)
googlemarketing_literal_field :: proc(ctx: rawptr, key: string, kind: Social_Literal_Kind, value: string) -> bool {
	d := (^Google_Marketing_Decode)(ctx)
	for name, field in googlemarketing_field_names {
		if name == "" || key != name {continue}
		if d.seen[field] || value == "" {return false}
		expected := Social_Literal_Kind.Text
		if field == .Request_Json {expected = .Object}
		if field == .Budget_Micros {expected = .Number}
		if kind != expected {return false}
		d.seen[field], d.fields[field] = true, value
		return true
	}
	return false
}

googlemarketing_workflow_decode :: proc(id: spec.ID, value: Social_Literal) -> (spec.Operands, bool) {
	if googlemarketing_workflow_row(id).id == 0 {return {}, false}
	decoded: Google_Marketing_Decode
	if social_literal_kind(value) != .Object {return {}, false}
	member: Social_Literal
	for {
		key, next, found := social_literal_next(value, member)
		if !found {break}
		member = next
		kind := social_literal_kind(member)
		text := social_literal_raw(member)
		if kind == .Text {text, _ = social_literal_text(member)}
		if !googlemarketing_literal_field(&decoded, key, kind, text) {return {}, false}
	}
	return spec.make_operands(id, decoded.fields)
}
