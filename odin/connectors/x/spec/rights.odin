package x_spec

// These identities are not commands. The digest numbers remain reserved in
// ID for callers using the old constants. Policy-only numbers are outside ID.
Secondary_Right :: enum u16 {
	Invalid = 0,
	Digest_Read_State = 11,
	Digest_Normalize_Fetched_Posts = 12,
	Digest_Validate_Summary_Output = 13,
	Digest_Persist_State = 14,
	Digest_No_Digest_Output = 15,
	Rules_Validate = 76,
	Media_Initialize = 77,
	Media_Status = 78,
	Cache_Author_Read = 79,
	Cache_Author_Write = 80,
	Cache_Usage_Read = 81,
	Cache_Usage_Write = 82,
	Memory_Read = 83,
}

Right :: struct {id: u16, name: string}
MAX_RELATED_RIGHTS :: 16

@(private)
RIGHTS := [?]Right{
	{u16(Secondary_Right.Digest_Read_State), "digest.read-state"},
	{u16(Secondary_Right.Digest_Normalize_Fetched_Posts), "digest.normalize-fetched-posts"},
	{u16(Secondary_Right.Digest_Validate_Summary_Output), "digest.validate-summary-output"},
	{u16(Secondary_Right.Digest_Persist_State), "digest.persist-state"},
	{u16(Secondary_Right.Digest_No_Digest_Output), "digest.no-digest-output"},
	{u16(Secondary_Right.Rules_Validate), "rules.validate"},
	{u16(Secondary_Right.Media_Initialize), "media.initialize"},
	{u16(Secondary_Right.Media_Status), "media.status"},
	{u16(Secondary_Right.Cache_Author_Read), "cache.author.read"},
	{u16(Secondary_Right.Cache_Author_Write), "cache.author.write"},
	{u16(Secondary_Right.Cache_Usage_Read), "cache.usage.read"},
	{u16(Secondary_Right.Cache_Usage_Write), "cache.usage.write"},
	{u16(Secondary_Right.Memory_Read), "memory.read"},
}

@(private)
internal_action_id :: proc "contextless" (id: u16) -> bool {
	return id >= u16(Secondary_Right.Digest_Read_State) && id <= u16(Secondary_Right.Digest_No_Digest_Output)
}

secondary_right :: proc "contextless" (id: Secondary_Right) -> Right {
	for right in RIGHTS {
		if right.id == u16(id) {return right}
	}
	return {}
}

operation_right :: proc "contextless" (id: ID) -> Right {
	row := get(id)
	if row.id == .Invalid || row.effect == .Unavailable {return {}}
	return {u16(id), row.name}
}

resolve_right :: proc "contextless" (name: string) -> Right {
	for right in RIGHTS {
		if right.name == name {return right}
	}
	return operation_right(resolve(name))
}

right_valid :: proc "contextless" (right: Right) -> bool {
	return right.id != 0 && right == resolve_right(right.name)
}

digest_action_right :: proc "contextless" (action: Digest_Action) -> Right {
	switch action {
	case .Read_State: return secondary_right(.Digest_Read_State)
	case .Normalize_Fetched_Posts: return secondary_right(.Digest_Normalize_Fetched_Posts)
	case .Validate_Summary_Output: return secondary_right(.Digest_Validate_Summary_Output)
	case .Persist_State: return secondary_right(.Digest_Persist_State)
	case .No_Digest_Output: return secondary_right(.Digest_No_Digest_Output)
	case .Invalid: return {}
	}
	return {}
}

// Secondary requirements known from the operands. Binding still checks
// aliases, roots, subjects, generations, limits and file coordinates.
Right_Needs :: struct {
	primary, actor: Right,
	related: [MAX_RELATED_RIGHTS]Right,
	count: u8,
}

rights_for :: proc(o: ^Operands) -> (Right_Needs, bool) {
	primary := primary_right(o)
	if primary.id == 0 {return {}, false}
	needs := Right_Needs{primary = primary}
	if actor_required(o.id) {needs.actor = operation_right(.account_me)}
	#partial switch o.id {
	case .digest:
		needs.related[0] = digest_action_right(o.local.mode.(Digest_Action))
		needs.count = 1
	case .collect:
		mode := o.local.mode.(Collect_Input_Mode)
		if !mode.empty_lookup {
			needs.related[0] = operation_right(.account_me)
			needs.related[1] = operation_right(.posts if mode.mode == .Lookup else .search_posts)
			needs.count = 2
		}
		if mode.user_cache {
			needs.related[needs.count] = secondary_right(.Cache_Author_Read)
			needs.related[needs.count+1] = secondary_right(.Cache_Author_Write)
			needs.count += 2
		}
		if mode.usage_cache {
			needs.related[needs.count] = secondary_right(.Cache_Usage_Read)
			needs.related[needs.count+1] = secondary_right(.Cache_Usage_Write)
			needs.count += 2
		}
	case .create_post, .reply_to_post, .quote_post, .create_direct_message,
	     .create_direct_message_in_conversation, .create_direct_message_conversation:
		if o.attachments != nil {
			needs.related[0] = secondary_right(.Media_Initialize)
			needs.related[1] = operation_right(.upload_media)
			needs.related[2] = operation_right(.append_media_upload)
			needs.related[3] = operation_right(.finalize_media_upload)
			needs.related[4] = secondary_right(.Media_Status)
			needs.count = 5
			if o.id == .create_post || o.id == .reply_to_post || o.id == .quote_post {
				for item in o.attachments {
					if item.alt == nil {continue}
					needs.related[needs.count] = operation_right(.create_media_metadata)
					needs.count += 1
					break
				}
			}
		}
	}
	return needs, true
}

@(private)
right_table_valid :: proc "contextless" () -> bool {
	for right, i in RIGHTS {
		if right.id == 0 || right.name == "" || get(ID(right.id)).id != .Invalid ||
		   resolve(right.name) != .Invalid {return false}
		for prior in RIGHTS[:i] {
			if prior.id == right.id || prior.name == right.name {return false}
		}
	}
	return true
}
