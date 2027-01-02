package connector_thread

import "core:fmt"
import "core:mem"
import spec "spec"
import effects "../soceffects"
import secret "../secret"

@(private)
Buffer :: struct {data: []u8, used: int, failed: bool}

@(private)
put :: proc(b: ^Buffer, s: string) {
	if len(s) > len(b.data) - b.used {b.failed = true; return}
	b.used += copy(b.data[b.used:], s)
}

@(private)
put_byte :: proc(b: ^Buffer, c: u8) {
	if b.used == len(b.data) {b.failed = true; return}
	b.data[b.used] = c
	b.used += 1
}

@(private)
quoted :: proc(b: ^Buffer, s: string) {
	put_byte(b, '"')
	for c in transmute([]u8)s {
		switch c {
		case '"', '\\': put_byte(b, '\\'); put_byte(b, c)
		case 0 ..= 31:
			digits := "0123456789abcdef"
			put(b, "\\u00")
			put_byte(b, digits[c >> 4])
			put_byte(b, digits[c & 15])
		case: put_byte(b, c)
		}
	}
	put_byte(b, '"')
}

@(private)
encode :: proc(b: ^Buffer, value: string) {
	for c in transmute([]u8)value {
		switch c {
		case 'A'..='Z', 'a'..='z', '0'..='9', '*', '-', '.', '_': put_byte(b, c)
		case ' ': put_byte(b, '+')
		case:
			digits := "0123456789ABCDEF"
			put_byte(b, '%')
			put_byte(b, digits[c >> 4])
			put_byte(b, digits[c & 15])
		}
	}
}

@(private)
pair :: proc(b: ^Buffer, next: ^u8, key, value: string) {
	if next^ != 0 {put_byte(b, next^)}
	next^ = '&'
	put(b, key)
	put_byte(b, '=')
	encode(b, value)
}

// Caller owns the allocator and keeps it alive through transport. Credentials
// are supplied separately to avoid placing access tokens in ordinary URLs.
build_wire :: proc(id: spec.ID, operands: spec.Operands, token: secret.Secret,
                   allocator: mem.Allocator) -> (effects.Wire, bool) {
	r := spec.row(id)
	if !spec.valid(id, operands) || (r.mode != .Object && r.mode != .Collection && r.mode != .Effect) {
		return {}, false
	}
	b, err := make([]u8, spec.WIRE_BYTES, allocator)
	if err != nil {return {}, false}
	target := Buffer{data = b}
	put(&target, "/v1.0/")
	v := operands.values
	path_id: string
	for key in ([?]spec.Key{.User_Id, .Media_Id, .Reply_Id, .Container_Id, .Location_Id}) {
		if v[key] != "" {path_id = v[key]; break}
	}
	if path_id != "" {put(&target, path_id)}
	if id != .Me || path_id == "" {put(&target, r.path)}
	wire := effects.Wire{method = .GET, authority = spec.HOST, headers = content_type[:]}
	if id != .Oembed {
		wire.credential = effects.Credential{spec.HOST, "Authorization", "Bearer ", token}
	}
	if r.mode == .Effect {
		wire.method = .DELETE if id == .Delete else .POST
		if !mutation_form(id, operands, allocator, &wire) {return {}, false}
		if id != .Create {wire.correlation = spec.target(id, operands)}
	} else {
		query := u8('?')
		for name, key in QUERY_NAMES {
			if name == "" || v[key] == "" {continue}
			pair(&target, &query, "q" if key == .Query && id == .Keyword_Search else name, v[key])
		}
		fields := spec.default_fields(r.fields)
		if (id == .Insights || id == .User_Insights) && v[.Fields] == "" {fields = ""}
		if v[.Fields] == "" && fields != "" {pair(&target, &query, "fields", fields)}
		for key in ([?]spec.Key{.Before, .After, .Limit}) {
			if v[key] != "" {pair(&target, &query, spec.KEYS[key], v[key])}
		}
	}
	if target.failed {return {}, false}
	wire.target = string(target.data[:target.used])
	return wire, true
}

@(private, rodata)
content_type := [?]effects.Field{{"Content-Type", "application/x-www-form-urlencoded"}}

@(private, rodata)
QUERY_NAMES := #partial [spec.Key]string{
	.Approval_Status = "approval_status", .Author_Username = "author_username",
	.Breakdown = "breakdown", .Fields = "fields", .Latitude = "latitude",
	.Longitude = "longitude", .Max_Width = "maxwidth", .Media_Type = "media_type",
	.Metrics = "metric", .Query = "query", .Reverse = "reverse",
	.Search_Mode = "search_mode", .Search_Type = "search_type", .Since = "since",
	.Until = "until", .Url = "url", .Username = "username",
}

@(private)
Form_Field :: struct {name, value: string}

@(private)
mutation_form :: proc(id: spec.ID, operands: spec.Operands, allocator: mem.Allocator,
                      wire: ^effects.Wire) -> bool {
	v := operands.values
	#partial switch id {
	case .Delete, .Repost: return true
	case .Hide_Reply: wire.body = transmute([]u8)string("hide=true"); return true
	case .Unhide_Reply: wire.body = transmute([]u8)string("hide=false"); return true
	case .Approve_Reply: wire.body = transmute([]u8)string("approve=true"); return true
	case .Ignore_Reply: wire.body = transmute([]u8)string("approve=false"); return true
	}
	data, err := make([]u8, spec.WIRE_BYTES, allocator)
	if err != nil {return false}
	body := Buffer{data = data}
	next: u8
	if id == .Publish {
		pair(&body, &next, "creation_id", v[.Creation_Id])
	} else {
		scratch, scratch_error := make([]u8, spec.WIRE_BYTES, allocator)
		if scratch_error != nil {return false}
		// Field order is the provider form's canonical lexicographic order.
		for field in CREATE_FIELDS {
			value := v[field.key]
			name := field.name
			#partial switch field.key {
			case .Media_Type: value = spec.media_kind(value)
			case .Gif_Id, .Poll_Options, .Spoiler_Ranges, .Text_Attachment_Text:
				if value == "" {continue}
				json := Buffer{data = scratch}
				attachment(&json, field.key, v)
				if json.failed {return false}
				value = string(scratch[:json.used])
			}
			if value != "" {pair(&body, &next, name, value)}
		}
	}
	if body.failed {return false}
	wire.body = data[:body.used]
	return true
}

@(private)
Create_Field :: struct {key: spec.Key, name: string}

@(private, rodata)
CREATE_FIELDS := [?]Create_Field{
	{.Allowlisted_Country_Codes, "allowlisted_country_codes"}, {.Alt_Text, "alt_text"},
	{.Auto_Publish_Text, "auto_publish_text"}, {.Children, "children"},
	{.Cross_Share_To_Instagram, "crossreshare_to_ig"}, {.Cross_Share_Dark_Mode, "crossreshare_to_ig_dark_mode"},
	{.Enable_Reply_Approvals, "enable_reply_approvals"}, {.Gif_Id, "gif_attachment"},
	{.Image_Url, "image_url"}, {.Carousel_Item, "is_carousel_item"}, {.Ghost_Post, "is_ghost_post"},
	{.Spoiler_Media, "is_spoiler_media"}, {.Link_Attachment, "link_attachment"}, {.Location_Id, "location_id"},
	{.Media_Type, "media_type"}, {.Poll_Options, "poll_attachment"}, {.Quote_Post_Id, "quote_post_id"},
	{.Reply_Control, "reply_control"}, {.Reply_To_Id, "reply_to_id"}, {.Text, "text"},
	{.Text_Attachment_Text, "text_attachment"}, {.Spoiler_Ranges, "text_entities"},
	{.Topic_Tag, "topic_tag"}, {.Video_Url, "video_url"},
}

@(private)
attachment :: proc(b: ^Buffer, key: spec.Key, v: [spec.Key]string) {
	#partial switch key {
	case .Gif_Id:
		put(b, `{"gif_id":`)
		quoted(b, v[.Gif_Id])
		put(b, `,"provider":`)
		quoted(b, v[.Gif_Provider])
		put_byte(b, '}')
	case .Poll_Options:
		put_byte(b, '{')
		rest := v[.Poll_Options]
		for option, index in ([?]string{"option_a", "option_b", "option_c", "option_d"}) {
			if rest == "" {break}
			if index != 0 {put_byte(b, ',')}
			part, tail, _ := spec.split_once(rest, ",")
			quoted(b, option)
			put_byte(b, ':')
			quoted(b, part)
			rest = tail
		}
		put_byte(b, '}')
	case .Spoiler_Ranges:
		ranges(b, v[.Spoiler_Ranges], v[.Text], false)
	case .Text_Attachment_Text:
		put_byte(b, '{')
		if v[.Text_Attachment_Url] != "" {
			put(b, `"link_attachment_url":`)
			quoted(b, v[.Text_Attachment_Url])
			put_byte(b, ',')
		}
		put(b, `"plaintext":`)
		quoted(b, v[.Text_Attachment_Text])
		if v[.Text_Attachment_Styles] != "" {
			put(b, `,"text_with_styling_info":`)
			ranges(b, v[.Text_Attachment_Styles], v[.Text_Attachment_Text], true)
		}
		put_byte(b, '}')
	case: b.failed = true
	}
}

@(private)
ranges :: proc(b: ^Buffer, value, text: string, styled: bool) {
	put_byte(b, '[')
	rest := value
	for rest != "" {
		if len(rest) != len(value) {put_byte(b, ',')}
		part, tail, _ := spec.split_once(rest, ",")
		range, ok := spec.text_range(part, spec.text_count(text), styled)
		if !ok {b.failed = true; return}
		put_byte(b, '{')
		if !styled {put(b, `"entity_type":"SPOILER",`)}
		number: [100]u8
		put(b, fmt.bprintf(number[:], `"length":%d,"offset":%d`, range.length, range.offset))
		if styled {
			put(b, `,"styling_info":[`)
			styles := range.styles
			for styles != "" {
				if len(styles) != len(range.styles) {put_byte(b, ',')}
				style, more, _ := spec.split_once(styles, "+")
				quoted(b, style)
				styles = more
			}
			put_byte(b, ']')
		}
		put_byte(b, '}')
		rest = tail
	}
	put_byte(b, ']')
}

intent_link :: proc(id: spec.ID, operands: spec.Operands, out: []u8) -> (int, bool) {
	r := spec.row(id)
	if r.mode != .Intent || !spec.valid(id, operands) {return 0, false}
	b := Buffer{data = out}
	put(&b, "https://www.threads.com/intent/")
	put(&b, r.path)
	query := u8('?')
	for key in ([?]spec.Key{.Username, .Text, .Url, .Tag, .Reply_Control, .Reply_Post_Shortcode, .Quote_Post_Shortcode}) {
		if value := operands.values[key]; value != "" {
			name := QUERY_NAMES[key]
			#partial switch key {
			case .Text: name = "text"
			case .Tag: name = "tag"
			case .Reply_Control: name = "reply_control"
			case .Reply_Post_Shortcode: name = "reply_post_shortcode"
			case .Quote_Post_Shortcode: name = "quote_post_shortcode"
			}
			pair(&b, &query, name, value)
		}
	}
	put_byte(&b, '\n')
	if b.failed {return 0, false}
	return b.used, true
}
