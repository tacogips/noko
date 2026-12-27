#+build darwin
package settings_screen

import appmodel "../../appmodel"
import lc "../../localconfig"
import screenfence "../fence"
import screenprofiles "../profiles"

@(private)
Create_Attempt :: struct {
	ticket:     u64,
	name:       lc.Profile_Name,
	revision:   i64,
	generation: u64, // nonzero only when the effect committed
}

@(private)
can_create :: proc(part: ^Profile_Part) -> bool {
	return (part.state == .Absent || part.state == .Ready) &&
	       part.count > 0 && part.count < lc.CATALOG_MAX_PROFILES &&
	       part.catalog_revision >= 0 && part.catalog_revision < lc.CATALOG_MAX_REVISION &&
	       part.active >= 0 && part.active < part.count
}

@(private)
profile_named :: proc(part: ^Profile_Part, name: lc.Profile_Name) -> (int, bool) {
	for i in 0 ..< part.count {
		if part.names[i] == name {return i, true}
	}
	return 0, false
}

@(private)
matches_catalog :: proc(part: ^Profile_Part, observed: ^screenprofiles.Observed) -> bool {
	catalog := &observed.catalog
	if part.state != observed.state || part.catalog_revision != catalog.revision ||
	   part.count != catalog.count || part.names[part.active] != catalog.active {return false}
	for i in 0 ..< part.count {
		if part.names[i] != catalog.members[i].name ||
		   part.generations[i] != catalog.members[i].generation {return false}
	}
	return true
}

@(private)
create_profile :: proc(r: ^Reader, action: appmodel.Action) -> Code {
	_, opened := screenfence.key_open(action.key, r.stamp, 1)
	if !r.published || !opened || action.key != screenfence.key_make(r.stamp, 0) {return .Stale}
	if action.ticket == 0 || action.value_n == 0 || action.value_n > lc.MAX_NAME ||
	   !can_create(&r.last) || r.store.create == nil {return .Refused}
	if r.pending_create.ticket != 0 {return .Busy}
	value := action.value
	name, valid := lc.profile_name(string(value[:action.value_n]))
	if !valid {return .Refused}
	if _, exists := profile_named(&r.last, name); exists {return .Refused}

	r.store.observe(r.store.user, r.home, &r.observed)
	if r.observed.state == .Busy {return .Busy}
	if r.observed.state == .Refused {return .Refused}
	if !matches_catalog(&r.last, &r.observed) {return .Stale}
	input := lc.Catalog_Input{
		op = .Create,
		expected_revision = r.last.catalog_revision,
		expected_profile = lc.name_string(&r.last.names[r.last.active]),
		name = lc.name_string(&name),
	}
	result := r.store.create(r.store.user, r.home, r.last.state == .Absent, input, r.allocator)
	#partial switch result.code {
	case .Done:
		if result.generation == 0 || result.revision != input.expected_revision + 1 {return .Failed}
		r.pending_create = {action.ticket, name, result.revision, result.generation}
	case .Uncertain:
		r.pending_create = {ticket = action.ticket, name = name}
	case:
	}
	return result.code
}

@(private)
creation_readback :: proc(attempt: ^Create_Attempt, part: ^Profile_Part) -> Create_Readback {
	marker := Create_Readback{ticket = attempt.ticket}
	if attempt.generation != 0 && part.state == .Ready && part.catalog_revision == attempt.revision {
		index, found := profile_named(part, attempt.name)
		marker.match = found && part.generations[index] == attempt.generation
	}
	return marker
}
