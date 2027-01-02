package googleanalytics

import "core:mem"
import "core:strings"
import strict "../../authusers/strictjson"
import secret "../secret"
import effects "../soceffects"
import social "../socialauth"
import spec "spec"

@(private)
under :: proc(child, target: string) -> bool {
	return target != "" && len(child) > len(target)+1 &&
	       strings.has_prefix(child, target) && child[len(target)] == '/'
}

@(private)
mutation_evidence :: proc(work: ^Work, wire: ^effects.Wire, response: ^effects.Response,
                           a: mem.Allocator) -> (string, effects.Category) {
	row := work.row
	target := work.binding.need.target
	ack := row.method == .DELETE
	switch row.field {
	case "gaArchiveAudience", "gaArchiveCustomDimension", "gaArchiveCustomMetric",
	     "gaAcknowledgeUserDataCollection", "gaReorderEventEditRules",
	     "gaBatchDeleteAccountAccessBindings", "gaBatchDeletePropertyAccessBindings":
		ack = true
	}
	if len(response.body) == 0 {
		if ack do return target, .Complete
		return "", .Unknown
	}
	root, valid := response_node(response, a)
	if !valid || !safe_reply(root, secret.expose(social.lease_secret(&work.lease))) do return "", .Unknown
	if ack {
		marker, has_marker := strict.member(root, "ok")
		if len(root.keys) == 0 || (len(root.keys) == 1 && has_marker && marker.kind == .Bool && marker.flag) {
			return target, .Complete
		}
	}
	switch row.field {
	case "gaProvisionAccountTicket":
		ticket, ok := strict.text_member(root, "accountTicketId")
		if ok && spec.safe_text(ticket, effects.MAX_ID) do return ticket, .Complete
		return "", .Unknown
	case "gaCreateRollupProperty":
		rollup, ok := strict.member(root, "rollupProperty")
		if ok do root = rollup
		name, named := strict.text_member(root, "name")
		if named && spec.resource_matches(name, "properties/{property}") do return name, .Complete
		return "", .Unknown
	case "gaSubmitUserDeletion":
		stamp, timed := strict.text_member(root, "deletionRequestTime")
		if timed && spec.safe_text(stamp, 64) do return target, .Complete
	case "gaBatchCreateAccountAccessBindings", "gaBatchCreatePropertyAccessBindings",
	     "gaBatchUpdateAccountAccessBindings", "gaBatchUpdatePropertyAccessBindings":
		bindings, ok := strict.member(root, "accessBindings")
		if !ok || bindings.kind != .Array || len(bindings.items) == 0 do return "", .Unknown
		for binding in bindings.items {
			name, named := strict.text_member(binding, "name")
			if !named || !under(name, target) || !strings.has_prefix(name[len(target)+1:], "accessBindings/") do return "", .Unknown
		}
		return target, .Complete
	case "gtmRevertTag", "gtmRevertTemplate", "gtmRevertTransformation",
	     "gtmRevertTrigger", "gtmRevertVariable", "gtmRevertZone":
		for key in ([]string{"tag", "template", "transformation", "trigger", "variable", "zone"}) {
			child, ok := strict.member(root, key)
			if ok do root = child
		}
	case "gaCreateAudienceList", "gaCreateRecurringAudienceList", "gaCreateReportTask", "gaCreateAudienceExport":
		name, named := strict.text_member(root, "name")
		done, has_done := strict.member(root, "done")
		if named && (spec.resource_matches(name, "operations/{id}") ||
		             (under(name, target) && strings.has_prefix(name[len(target)+1:], "operations/"))) {
			if !has_done || (done.kind == .Bool && !done.flag) do return name, .Pending
			if done.kind != .Bool do return "", .Unknown
			result, exists := strict.member(root, "response")
			if !exists || result.kind != .Object do return "", .Unknown
			root = result
		}
	}
	member := "path" if row.service == .Tag_Manager else "name"
	resource, found := strict.text_member(root, member)
	if !found || !spec.safe_text(resource, effects.MAX_ID) do return "", .Unknown
	if resource == target do return resource, .Complete
	// A collection create must return a child of the exact submitted
	// collection, even if its owning parent has several grants.
	if row.method == .POST && !strings.contains(row.route, ":") {
		path := wire.target[len(spec.prefix(row.service))+1:]
		if q := strings.index_byte(path, '?'); q >= 0 do path = path[:q]
		if under(resource, path) && strings.index_byte(resource[len(path)+1:], '/') < 0 do return resource, .Complete
	}
	if row.field == "gtmLinkDestination" && under(resource, target) &&
	   strings.has_prefix(resource[len(target)+1:], "destinations/") {return resource, .Complete}
	return "", .Unknown
}
