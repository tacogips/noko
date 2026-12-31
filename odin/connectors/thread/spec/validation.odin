package thread_spec

import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

USER_FIELDS :: "id,username,name,threads_profile_picture_url,threads_biography,is_verified,recently_searched_keywords"
MEDIA_DEFAULT :: "id,text,media_product_type,media_type,media_url,permalink,username,timestamp,shortcode,is_quote_post,is_reply"
MEDIA_FIELDS :: MEDIA_DEFAULT + ",owner,thumbnail_url,children,alt_text,link_attachment_url,has_replies,is_reply_owned_by_me,root_post,replied_to,hide_status,reply_audience,quoted_post,reposted_post,gif_url,poll_attachment,topic_tag,is_spoiler_media,text_entities,text_attachment,ghost_post_status,ghost_post_expiration_timestamp,location_id,location,is_verified,profile_picture_url,reply_approval_status"
LOCATION_FIELDS :: "id,name,address,city,country,latitude,longitude,postal_code"
LIMIT_FIELDS :: "quota_usage,config,reply_quota_usage,reply_config,delete_quota_usage,delete_config,location_search_quota_usage,location_search_config"
STATUS_FIELDS :: "id,status,error_message"
REPLY_CONTROLS :: "everyone,accounts_you_follow,mentioned_only,parent_post_author_only,followers_only"
STYLES :: "bold,italic,highlight,underline,strikethrough"

default_fields :: proc(fields: Fields) -> string {
	switch fields {
	case .None, .Profile: return ""
	case .User: return USER_FIELDS
	case .Media: return MEDIA_DEFAULT
	case .Pending: return MEDIA_DEFAULT + ",reply_approval_status"
	case .Location: return LOCATION_FIELDS
	case .Limit: return LIMIT_FIELDS
	case .Status: return STATUS_FIELDS
	}
	return ""
}

field_set :: proc(fields: Fields) -> string {
	#partial switch fields {
	case .Profile: return USER_FIELDS
	case .Media, .Pending: return MEDIA_FIELDS
	case: return default_fields(fields)
	}
}

contains :: proc(list, value: string) -> bool {
	if value == "" {return false}
	rest := list
	for rest != "" {
		head, tail, _ := split_once(rest, ",")
		if head == value {return true}
		rest = tail
	}
	return false
}

identifier :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > ID_BYTES || s == "." || s == ".." {return false}
	for b in transmute([]u8)s {
		if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') ||
			(b >= 'A' && b <= 'Z') || b == '-' || b == '_' || b == '.') {return false}
	}
	return true
}

alias :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 64 {return false}
	for b, i in transmute([]u8)s {
		if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') ||
			i > 0 && (b == '-' || b == '_')) {return false}
	}
	return true
}

decimal :: proc "contextless" (s: string, bound: u64) -> (u64, bool) {
	if s == "" {return 0, false}
	value: u64
	for b in transmute([]u8)s {
		if b < '0' || b > '9' {return 0, false}
		digit := u64(b - '0')
		if digit > bound || value > (bound - digit) / 10 {return 0, false}
		value = value * 10 + digit
	}
	return value, true
}

boolean :: proc "contextless" (key: Key) -> bool {
	#partial switch key {
	case .Carousel_Item, .Spoiler_Media, .Auto_Publish_Text, .Ghost_Post,
		.Enable_Reply_Approvals, .Cross_Share_To_Instagram, .Cross_Share_Dark_Mode, .Reverse:
		return true
	}
	return false
}

number :: proc "contextless" (key: Key) -> bool {
	return key == .Limit || key == .Max_Width || key == .Latitude || key == .Longitude ||
		key == .Since || key == .Until
}

text_count :: proc(s: string) -> int {
	n := 0
	for _ in s {n += 1}
	return n
}

Range :: struct {offset, length: u64, styles: string}

text_range :: proc(value: string, count: int, styled: bool) -> (Range, bool) {
	first, tail, split := split_once(value, ":")
	second, styles, has_styles := split_once(tail, ":")
	if !split || has_styles != styled {return {}, false}
	offset, offset_ok := decimal(first, u64(count))
	length, length_ok := decimal(second, u64(count))
	if !offset_ok || !length_ok || length == 0 || length > u64(count) - offset {return {}, false}
	if styled && !list_valid(styles, "+", 1, 5, style_value) {return {}, false}
	return {offset, length, styles}, true
}

@(private)
style_value :: proc(s: string) -> bool {return contains(STYLES, s)}

@(private)
nonempty :: proc(s: string) -> bool {return strings.trim_space(s) != ""}

@(private)
id_value :: proc(s: string) -> bool {return identifier(s)}

@(private)
list_valid :: proc(s, sep: string, low, high: int, valid: proc(string) -> bool) -> bool {
	rest := s
	count := 0
	for {
		head, tail, split := split_once(rest, sep)
		count += 1
		if count > high || !valid(head) {return false}
		if !split {return count >= low}
		rest = tail
	}
}

@(private)
ranges_valid :: proc(s, text: string, styled: bool) -> bool {
	if s == "" {return true}
	if text == "" {return false}
	rest := s
	count := text_count(text)
	for {
		head, tail, more := split_once(rest, ",")
		if _, ok := text_range(head, count, styled); !ok {return false}
		if !more {return true}
		rest = tail
	}
}

@(private)
country :: proc(s: string) -> bool {
	return len(s) == 2 && s[0] >= 'A' && s[0] <= 'Z' && s[1] >= 'A' && s[1] <= 'Z'
}

media_kind :: proc(s: string) -> string {
	for kind in ([?]string{"TEXT", "IMAGE", "VIDEO", "CAROUSEL"}) {
		if strings.equal_fold(s, kind) {return kind}
	}
	return ""
}

@(private)
create_valid :: proc(v: [Key]string) -> bool {
	kind := media_kind(v[.Media_Type])
	if kind == "" || (kind == "IMAGE") != (v[.Image_Url] != "") ||
		(kind == "VIDEO") != (v[.Video_Url] != "") ||
		(kind == "CAROUSEL") != (v[.Children] != "") ||
		text_count(v[.Text]) > 500 {return false}
	if v[.Children] != "" && !list_valid(v[.Children], ",", 2, 20, id_value) {return false}
	if v[.Poll_Options] != "" && !list_valid(v[.Poll_Options], ",", 2, 4, nonempty) {return false}
	if v[.Allowlisted_Country_Codes] != "" &&
		!list_valid(v[.Allowlisted_Country_Codes], ",", 1, 249, country) {return false}
	if (v[.Gif_Id] != "") != (v[.Gif_Provider] != "") ||
		(v[.Text_Attachment_Text] == "" && (v[.Text_Attachment_Url] != "" || v[.Text_Attachment_Styles] != "")) ||
		(v[.Auto_Publish_Text] == "true" && kind != "TEXT") ||
		(v[.Cross_Share_Dark_Mode] == "true" && v[.Cross_Share_To_Instagram] != "true") {return false}
	return ranges_valid(v[.Spoiler_Ranges], v[.Text], false) &&
		ranges_valid(v[.Text_Attachment_Styles], v[.Text_Attachment_Text], true)
}

@(private)
value_valid :: proc(key: Key, value: string) -> bool {
	if boolean(key) {return value == "true" || value == "false"}
	#partial switch key {
	case .User_Id, .Media_Id, .Creation_Id, .Container_Id, .Reply_Id, .Location_Id,
		.Reply_To_Id, .Quote_Post_Id, .Username, .Author_Username,
		.Reply_Post_Shortcode, .Quote_Post_Shortcode, .Client_Id, .Gif_Id:
		return identifier(value)
	case .Before, .After:
		return len(value) <= CURSOR_BYTES
	case .Limit:
		_, ok := decimal(value, 100)
		return ok
	case .Max_Width:
		n, ok := decimal(value, 658)
		return ok && n >= 320
	case .Latitude, .Longitude:
		used: int
		x, ok := strconv.parse_f64(value, &used)
		maximum := 90.0 if key == .Latitude else 180.0
		return ok && used == len(value) && !math.is_nan(x) && x >= -maximum && x <= maximum
	case .Since, .Until:
		_, ok := decimal(value, u64(max(i64)))
		return ok
	case .Reply_Control: return contains(REPLY_CONTROLS, value)
	case .Creation_Receipt: return hex(value, 32)
	case .Mode: return value == "subscribe"
	case .Input:
		return file_path(value)
	}
	return true
}

file_path :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 1023 {return false}
	rest := s
	for {
		part, tail, more := split_once(rest, "/")
		if part == "" || part == "." || part == ".." || strings.contains(part, "\\") {return false}
		if !more {return true}
		rest = tail
	}
}

valid :: proc(id: ID, operands: Operands) -> bool {
	entry := row(id)
	if entry.id == .Invalid {return false}
	v := operands.values
	for value, key in v {
		if value == "" {
			if key in entry.required {return false}
			continue
		}
		if key not_in (entry.required | entry.optional) || len(value) > WIRE_BYTES ||
			!utf8.valid_string(value) || strings.index_byte(value, 0) >= 0 || !value_valid(key, value) {return false}
	}
	if v[.Before] != "" && v[.After] != "" {return false}
	if v[.Fields] != "" {
		allowed := field_set(entry.fields)
		rest := v[.Fields]
		for {
			name, tail, more := split_once(rest, ",")
			if !contains(allowed, strings.trim_space(name)) {return false}
			if !more {break}
			rest = tail
		}
	}
	#partial switch id {
	case .Create: return create_valid(v)
	case .Location_Search:
		return (v[.Latitude] != "") == (v[.Longitude] != "") && (v[.Query] != "" || v[.Latitude] != "")
	}
	return true
}

reader_need :: proc "contextless" (id: ID, operands: Operands) -> (ID, string) {
	#partial switch id {
	case .Publish: return .Container_Status, operands.values[.Creation_Id]
	case .Create: return .Me, operands.values[.User_Id]
	case .Repost, .Delete: return .Post, operands.values[.Media_Id]
	case .Hide_Reply, .Unhide_Reply, .Approve_Reply, .Ignore_Reply: return .Post, operands.values[.Reply_Id]
	}
	return .Invalid, ""
}

extra_publish :: proc "contextless" (id: ID, operands: Operands) -> bool {
	return id == .Create && (operands.values[.Auto_Publish_Text] == "true" ||
	       operands.values[.Cross_Share_To_Instagram] == "true")
}

// The results borrow s. A trailing empty part differs from no separator.
split_once :: proc(s, separator: string) -> (string, string, bool) {
 at := strings.index(s, separator)
 if at < 0 {return s, "", false}
 return s[:at], s[at+len(separator):], true
}

related_need :: proc "contextless" (id: ID, operands: Operands) -> (ID, string) {
	if extra_publish(id, operands) {return .Publish, operands.values[.User_Id]}
	if id == .Publish && operands.values[.Creation_Receipt] != "" {return .Create, operands.values[.User_Id]}
	return .Invalid, ""
}
