package gcsreader_spec

import "core:strings"
import "core:unicode/utf8"

FAMILY :: "google-storage"
HOST :: "storage.googleapis.com"
SCOPE :: "https://www.googleapis.com/auth/devstorage.read_only"

Grant :: enum u8 {Bucket, Object, List}
ALL :: bit_set[Grant]{.Bucket, .Object, .List}
NAMES :: [Grant]string{.Bucket = "buckets.get", .Object = "objects.get", .List = "objects.list"}

Location :: struct {bucket, key: string}

bucket_valid :: proc "contextless" (s: string) -> bool {
	if len(s) < 3 || len(s) > 63 {return false}
	for c, i in transmute([]u8)s {
		if c >= 'a' && c <= 'z' || c >= '0' && c <= '9' {continue}
		if c != '-' || i == 0 || i == len(s)-1 {return false}
	}
	return true
}

key_valid :: proc(s: string, prefix: bool) -> bool {
	if len(s) > 1024 || !utf8.valid_string(s) || prefix != strings.has_suffix(s, "/") {return false}
	text := s[:len(s)-1] if prefix else s
	if text == "" || strings.has_suffix(text, "/") {return false}
	for c in transmute([]u8)text {
		if c < 0x20 || c == 0x7f || c == '%' || c == '?' || c == '#' || c == '\\' {return false}
	}
	for part in strings.split_iterator(&text, "/") {
		if part == "" || part == "." || part == ".." {return false}
	}
	return true
}

parse :: proc(uri: string, prefix: bool) -> (Location, bool) {
	if !strings.has_prefix(uri, "gs://") {return {}, false}
	path := uri[5:]
	at := strings.index_byte(path, '/')
	if at < 0 {return {}, false}
	bucket, key := path[:at], path[at+1:]
	if !bucket_valid(bucket) || !key_valid(key, prefix) {return {}, false}
	return {bucket, key}, true
}
