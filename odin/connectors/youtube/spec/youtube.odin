// Pure YouTube Data API vocabulary shared by discovery, CLI and saved steps.
package youtube_spec

import "core:strings"
import "core:unicode/utf8"

VERSION :: 1
ORIGIN :: "www.googleapis.com"
RESPONSE_BYTES :: 64 * 1024 * 1024
COLLECT_BYTES :: 8 * 1024 * 1024
CAPTION_BYTES :: 100 * 1024 * 1024
VIDEO_BYTES :: 256 * u64(1024 * 1024 * 1024)
CHUNK_BYTES :: 8 * 1024 * 1024

ID :: enum u16 {
	Invalid, List, Videos, Channels, Playlist_Items, Captions, Collect,
	Insert, Delete, Video_Privacy, Caption_Upload, Video_Upload,
}
Role :: enum u8 {Invalid, Reader, Writer}
Effect :: enum u8 {Invalid, Read, Mutation}
Phase :: enum u8 {Invalid, Query, Change, Open_Session, Upload_Region}
Diagnostic :: enum u8 {OK, Operation, Operand, Bounds}
Selection :: enum u8 {Invalid, Json, Collection, Receipt}

Bounds :: struct {response, file: u64, requests: u32}
Row :: struct {
	id: ID,
	name, qualified: string,
	role: Role,
	effect: Effect,
	phase: Phase,
	path: string,
	bounds: Bounds,
	result: Selection,
	syntax, example: string,
}
@(rodata)
ROWS := [11]Row{
	{.List, "subscriptions", "noko.connector.youtube.subscriptions", .Reader, .Read, .Query, "/youtube/v3/subscriptions", {RESPONSE_BYTES, 0, 1}, .Json, "--part PART [--mine true]", "--part snippet --mine true"},
	{.Videos, "videos", "noko.connector.youtube.videos", .Reader, .Read, .Query, "/youtube/v3/videos", {RESPONSE_BYTES, 0, 1}, .Json, "--part PART --id ID[,ID...]", "--part snippet --id firstvideo1"},
	{.Channels, "channels", "noko.connector.youtube.channels", .Reader, .Read, .Query, "/youtube/v3/channels", {RESPONSE_BYTES, 0, 1}, .Json, "--part PART [--mine true]", "--part snippet --mine true"},
	{.Playlist_Items, "playlist-items", "noko.connector.youtube.playlist-items", .Reader, .Read, .Query, "/youtube/v3/playlistItems", {RESPONSE_BYTES, 0, 1}, .Json, "--part PART --playlistId ID", "--part snippet --playlistId LL"},
	{.Captions, "captions", "noko.connector.youtube.captions", .Reader, .Read, .Query, "/youtube/v3/captions", {RESPONSE_BYTES, 0, 1}, .Json, "--part PART --videoId ID", "--part snippet --videoId firstvideo1"},
	{.Collect, "collect", "noko.connector.youtube.collect", .Reader, .Read, .Query, "", {COLLECT_BYTES, COLLECT_BYTES, 1000}, .Collection, "--input PATH --read-grant PATH", "--input collect.json --read-grant collect.json"},
	{.Insert, "insert", "noko.connector.youtube.insert", .Writer, .Mutation, .Change, "/youtube/v3/subscriptions", {RESPONSE_BYTES, 0, 1}, .Receipt, "--channel-id ID", "--channel-id UCtarget"},
	{.Delete, "delete", "noko.connector.youtube.delete", .Writer, .Mutation, .Change, "/youtube/v3/subscriptions", {RESPONSE_BYTES, 0, 1}, .Receipt, "--subscription-id ID", "--subscription-id sub123"},
	{.Video_Privacy, "video-privacy", "noko.connector.youtube.video-privacy", .Writer, .Mutation, .Change, "/youtube/v3/videos", {RESPONSE_BYTES, 0, 1}, .Receipt, "--video-id ID --privacy private|unlisted|public", "--video-id firstvideo1 --privacy private"},
	{.Caption_Upload, "caption-upload", "noko.connector.youtube.caption-upload", .Writer, .Mutation, .Change, "/upload/youtube/v3/captions", {RESPONSE_BYTES, CAPTION_BYTES, 1}, .Receipt, "--video-id ID --name NAME --language CODE --media-type TYPE --input PATH --read-grant PATH", "--video-id firstvideo1 --name English --language en --media-type text/vtt --input captions.vtt --read-grant captions.vtt"},
	{.Video_Upload, "video-upload", "noko.connector.youtube.video-upload", .Writer, .Mutation, .Open_Session, "/upload/youtube/v3/videos", {RESPONSE_BYTES, VIDEO_BYTES, 32769}, .Receipt, "--title TITLE --media-type TYPE --input PATH --read-grant PATH [--description TEXT]", "--title Example --media-type video/mp4 --input video.mp4 --read-grant video.mp4"},
}

Pair :: struct {key, value: string}
Query :: struct {
	pairs: [16]Pair,
	count: u8,
}
FileRef :: struct {
	path: string,
	length: u64,
	sha256: [32]u8,
}
Collect :: struct {file: FileRef}
Insert :: struct {expected_channel, channel_id: string}
Delete :: struct {expected_channel, subscription_id: string}
Privacy :: struct {expected_channel, video_id, privacy: string}
Caption :: struct {
	expected_channel, video_id, name, language, media_type: string,
	file: FileRef,
}
Upload :: struct {
	expected_channel, title, description, media_type, correlation: string,
	file: FileRef,
}
Operands :: union #no_nil {Query, Collect, Insert, Delete, Privacy, Caption, Upload}

resolve :: proc(name: string) -> ID {
	for row in ROWS {
		if row.name == name {return row.id}
	}
	return .Invalid
}

get :: proc(id: ID) -> Row {
	if id == .Invalid || int(id) > len(ROWS) {return {}}
	return ROWS[int(id)-1]
}

identifier :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > 512 {return false}
	for c in transmute([]u8)value {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return true
}
video_id :: proc(value: string) -> bool {return len(value) == 11 && identifier(value)}

bounded_decimal :: proc(value: string, ceiling: u32) -> (u32, bool) {
	if len(value) == 0 {return 0, false}
	n: u32
	for c in transmute([]u8)value {
		if c < '0' || c > '9' {return 0, false}
		digit := u32(c-'0')
		if digit > ceiling || n > (ceiling-digit)/10 {return 0, false}
		n = n*10 + digit
	}
	return n, n > 0
}

query_key :: proc(id: ID, key: string) -> bool {
	switch key {
	case "part", "fields", "prettyPrint": return true
	case "maxResults", "pageToken": return id != .Captions
	case "id": return true
	case "mine": return id == .List || id == .Channels
	case "channelId", "forChannelId", "myRecentSubscribers", "mySubscribers", "order": return id == .List
	case "chart", "regionCode", "videoCategoryId", "myRating", "hl": return id == .Videos || key == "hl" && id == .Channels
	case "forHandle", "forUsername", "categoryId", "managedByMe": return id == .Channels
	case "playlistId": return id == .Playlist_Items
	case "videoId": return id == .Playlist_Items || id == .Captions
	}
	return false
}

query_valid :: proc(id: ID, query: Query) -> bool {
	if query.count == 0 || int(query.count) > len(query.pairs) {return false}
	for pair, i in query.pairs {
		if i >= int(query.count) {
			if pair != {} {return false}
			continue
		}
		if !query_key(id, pair.key) || len(pair.value) == 0 || len(pair.value) > 4096 ||
		   strings.has_prefix(pair.value, "--") || !utf8.valid_string(pair.value) {return false}
		for c in transmute([]u8)pair.value {
			if c < 32 || c == 127 {return false}
		}
		for j in 0..<i {
			if query.pairs[j].key == pair.key {return false}
		}
		if pair.key == "maxResults" {
			if _, ok := bounded_decimal(pair.value, 50); !ok && pair.value != "0" {return false}
		}
		if id == .Videos && pair.key == "id" {
			rest := pair.value
			for count := 1; ; count += 1 {
				item, suffix, more := split_once(rest, ',')
				if count > 50 || !video_id(item) {return false}
				if !more {break}
				rest = suffix
			}
		}
		if pair.key == "videoId" && !video_id(pair.value) {return false}
	}
	return true
}

file_valid :: proc(file: FileRef, limit: u64) -> bool {
	if file.path == "" || len(file.path) > 4096 || file.length > limit ||
	   (file.length == 0) != (file.sha256 == {}) || !utf8.valid_string(file.path) {return false}
	for c in transmute([]u8)file.path {
		if c < 32 || c == 127 || c == '\\' {return false}
	}
	rest := file.path
	for {
		component, tail, more := split_once(rest, '/')
		if component == "" || component == "." || component == ".." {return false}
		if !more {return true}
		rest = tail
	}
}

media_type :: proc(value: string) -> bool {
	a, b, found := split_once(value, '/')
	if !found || a == "" || b == "" || len(value) > 127 {return false}
	for c in transmute([]u8)value {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' ||
		     c == '-' || c == '_' || c == '+' || c == '.' || c == '/') {return false}
	}
	return !strings.contains(b, "/")
}

text_valid :: proc(value: string, limit: int) -> bool {
	return utf8.valid_string(value) && strings.trim_space(value) != "" &&
	       utf8.rune_count_in_string(value) <= limit && !strings.contains(value, "\x00")
}

validate :: proc(id: ID, value: Operands) -> Diagnostic {
	row := get(id)
	if row.id == .Invalid {return .Operation}
	switch v in value {
	case Query:
		if row.phase == .Query && id != .Collect && query_valid(id, v) {return .OK}
	case Collect:
		if id == .Collect && file_valid(v.file, row.bounds.file) {return .OK}
	case Insert:
		if id == .Insert && identifier(v.expected_channel) && identifier(v.channel_id) {return .OK}
	case Delete:
		if id == .Delete && identifier(v.expected_channel) && identifier(v.subscription_id) {return .OK}
	case Privacy:
		if id == .Video_Privacy && identifier(v.expected_channel) && video_id(v.video_id) &&
		   (v.privacy == "private" || v.privacy == "unlisted" || v.privacy == "public") {return .OK}
	case Caption:
		if id == .Caption_Upload && identifier(v.expected_channel) && video_id(v.video_id) &&
		   text_valid(v.name, 150) && identifier(v.language) && media_type(v.media_type) &&
		   file_valid(v.file, row.bounds.file) {return .OK}
	case Upload:
		if id == .Video_Upload && identifier(v.expected_channel) && text_valid(v.title, 100) &&
		   len(v.description) <= 5000 && utf8.valid_string(v.description) && !strings.contains(v.description, "\x00") &&
		   media_type(v.media_type) && identifier(v.correlation) && file_valid(v.file, row.bounds.file) {return .OK}
	}
	return .Operand
}

@(private)
split_once :: proc(value: string, separator: u8) -> (string, string, bool) {
	for c, i in transmute([]u8)value {
		if c == separator {return value[:i], value[i+1:], true}
	}
	return value, "", false
}
