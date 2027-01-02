package flowplan

import spec "../connectors/tiktokbusiness/spec"

tiktokbusiness_workflow_lookup :: proc(local: string) -> Social_Row {
	return tiktokbusiness_workflow_row(spec.resolve(local))
}

tiktokbusiness_workflow_row :: proc(id: spec.ID) -> Social_Row {
	row := spec.get(id)
	return {u16(row.id), row.name, .Required if row.role == .Writer else .None}
}

// The shared checked cursor supplies allocation-free member, item and scalar
// access. The returned operands borrow decoded strings from plan backing.
tiktokbusiness_workflow_decode :: proc(id: spec.ID, value: Social_Literal) -> (spec.Operands, bool) {
	if social_literal_kind(value) != .Object {return nil, false}
	operands: spec.Operands
	advertiser, advertiser_ok := tt_literal_text(value, "advertiserId")
	size := social_literal_len(value)
	row := spec.get(id)
	if row.role == .Writer {
		resource, resource_ok := tt_literal_text(value, "resourceId")
		family, family_ok := tt_literal_text(value, "resourceFamily")
		status, status_ok := tt_literal_text(value, "status")
		after := ""
		if _, selected := social_literal_member(value, "afterReceipt"); selected {
			ok: bool
			after, ok = tt_literal_text(value, "afterReceipt")
			if !ok || after == "" {return nil, false}
			size -= 1
		}
		if size != 4 || !advertiser_ok || !resource_ok || !family_ok || !status_ok {return nil, false}
		update := spec.Update{advertiser, resource, family, status, after}
		#partial switch id {
		case .Campaigns_Status_Update: operands = spec.Campaign_Update(update)
		case .Adgroups_Status_Update: operands = spec.Adgroup_Update(update)
		case .Ads_Status_Update: operands = spec.Ad_Update(update)
		}
	} else if id == .Advertisers_List {
		if size != 0 {return nil, false}
		operands = spec.Advertiser_List{}
	} else if id == .Advertisers_Get {
		if size != 1 || !advertiser_ok {return nil, false}
		operands = spec.Advertiser_Get{advertiser}
	} else {
		if !advertiser_ok {return nil, false}
		if file, has_file := social_literal_member(value, "input"); has_file {
			if id != .Reports_Integrated || size != 2 {return nil, false}
			ref, ok := social_literal_file_checked(file, spec.INPUT_LIMIT, spec.file_path)
			if !ok {return nil, false}
			operands = spec.Report_File{advertiser, {ref.path, ref.length, ref.sha256}}
		} else {
			page := spec.Pagination{1, 100}
			fields := 1
			for key, i in ([]string{"page", "pageSize"}) {
				entry, found := social_literal_member(value, key)
				if !found {continue}
				n, ok := social_literal_uint(entry, spec.PAGE_LIMIT)
				if !ok || n == 0 || n > spec.PAGE_LIMIT {return nil, false}
				if i == 0 {page.page = u32(n)} else {page.size = u32(n)}
				fields += 1
			}
			if id == .Reports_Integrated {
				report := spec.Report{advertiser = advertiser, page = page}
				start_ok, end_ok, level_ok: bool
				report.start_date, start_ok = tt_literal_text(value, "startDate")
				report.end_date, end_ok = tt_literal_text(value, "endDate")
				report.level, level_ok = tt_literal_text(value, "dataLevel")
				if !start_ok || !end_ok || !level_ok || size != fields+5 {return nil, false}
				report.dimension_count = tt_literal_array(value, "dimensions", report.dimensions[:])
				report.metric_count = tt_literal_array(value, "metrics", report.metrics[:])
				operands = report
			} else {
				list := spec.Campaigns{advertiser = advertiser, page = page}
				if _, found := social_literal_member(value, "ids"); found {
					list.selection.count = tt_literal_array(value, "ids", list.selection.ids[:])
					if list.selection.count < 1 {return nil, false}
					fields += 1
				}
				if size != fields {return nil, false}
				#partial switch id {
				case .Campaigns_List: operands = list
				case .Adgroups_List: operands = spec.Adgroups(list)
				case .Ads_List: operands = spec.Ads(list)
				}
			}
		}
	}
	if spec.validate(id, operands) != .Ok {return nil, false}
	return operands, true
}

@(private = "file")
tt_literal_text :: proc(obj: Social_Literal, name: string) -> (string, bool) {
	member, present := social_literal_member(obj, name)
	if !present {return "", false}
	return social_literal_text(member)
}

@(private = "file")
tt_literal_array :: proc(obj: Social_Literal, name: string, out: []string) -> int {
	array, present := social_literal_member(obj, name)
	if !present || social_literal_kind(array) != .Array {return 0}
	n := 0
	value: Social_Literal
	for {
		_, next, found := social_literal_next(array, value)
		if !found {return n}
		if n == len(out) {return 0}
		value = next
		text, ok := social_literal_text(value)
		if !ok {return 0}
		out[n] = text
		n += 1
	}
}
