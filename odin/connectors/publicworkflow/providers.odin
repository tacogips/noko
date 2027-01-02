package publicworkflow

import "core:encoding/entity"
import "core:encoding/json"
import "core:encoding/xml"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import fp "../../flowplan"

@(private)
Provider :: struct {host, path, key, extras, accept, scope: string}

@(private, rodata)
PROVIDERS := [fp.Public_Provider]Provider{
	.Invalid = {},
	.Bing_RSS = {"www.bing.com", "/search", "q", "&format=rss&cc=US&setlang=en-US", "application/rss+xml", "public-search-results"},
	.DuckDuckGo_HTML = {"html.duckduckgo.com", "/html/", "q", "&kl=us-en", "text/html", "public-search-results"},
	.GitHub_Repositories = {"api.github.com", "/search/repositories", "q", "&per_page=10", "application/vnd.github+json", "public-repositories"},
	.HN_Algolia = {"hn.algolia.com", "/api/v1/search", "query", "&tags=story&hitsPerPage=10", "application/json", "hn-indexed-stories"},
	.OpenRouter_Exa = {"openrouter.ai", "/api/v1/chat/completions", "", "", "application/json", "public-search-results"},
}

@(private)
provider_url :: proc(provider: Provider, query: string, out: []u8) -> string {
	if len(query) > 1202 || len(out) < 3840 {return ""}
	n := copy(out, "https://")
	n += copy(out[n:], provider.host)
	n += copy(out[n:], provider.path)
	if provider.key == "" {return string(out[:n])}
	n += copy(out[n:], "?")
	n += copy(out[n:], provider.key)
	n += copy(out[n:], "=")
	digits := "0123456789ABCDEF"
	for i in 0..<len(query) {
		c := query[i]
		switch c {
		case 'a'..='z', 'A'..='Z', '0'..='9', '*', '-', '.', '_':
			out[n] = c
			n += 1
		case ' ':
			out[n] = '+'
			n += 1
		case:
			out[n], out[n+1], out[n+2] = '%', digits[c>>4], digits[c&15]
			n += 3
		}
	}
	n += copy(out[n:], provider.extras)
	return string(out[:n])
}

@(private)
Candidate :: struct {url, title, snippet: string}

@(private)
json_text :: proc(v: json.Value) -> string {
	text, _ := v.(json.String)
	return string(text)
}

@(private)
json_optional_text :: proc(v: json.Value) -> bool {
	_, null := v.(json.Null)
	_, text := v.(json.String)
	return v == nil || null || text
}

// Limit nesting before handing untrusted data to the JSON decoder.
@(private)
json_bounded :: proc(body: []u8) -> bool {
	quoted, escape := false, false
	depth := 0
	for b in body {
		if quoted {
			if escape {escape = false; continue}
			if b == '\\' {escape = true; continue}
			if b == '"' {quoted = false}
			continue
		}
		switch b {
		case '"': quoted = true
		case '{', '[':
			depth += 1
			if depth > 32 {return false}
		case '}', ']':
			depth -= 1
			if depth < 0 {return false}
		}
	}
	return depth == 0 && !quoted
}

@(private)
json_candidates :: proc(provider: fp.Public_Provider, body: []u8, dst: ^[30]Candidate, a: mem.Allocator) -> (int, bool) {
	if !json_bounded(body) {return 0, false}
	parsed, err := json.parse(body, .JSON, true, a)
	root, is_object := parsed.(json.Object)
	if err != .None || !is_object {return 0, false}
	items: json.Array
	ok: bool
	#partial switch provider {
	case .GitHub_Repositories: items, ok = root["items"].(json.Array)
	case .HN_Algolia: items, ok = root["hits"].(json.Array)
	case .OpenRouter_Exa:
		choices, has_choices := root["choices"].(json.Array)
		if !has_choices || len(choices) == 0 {return 0, false}
		choice, has_choice := choices[0].(json.Object)
		if !has_choice {return 0, false}
		message, has_message := choice["message"].(json.Object)
		if !has_message {return 0, false}
		if _, present := message["annotations"]; !present {return 0, true}
		items, ok = message["annotations"].(json.Array)
	case: return 0, false
	}
	if !ok {return 0, false}
	n := 0
	for raw in items[:min(len(items), len(dst))] {
		item, object := raw.(json.Object)
		if !object {continue}
		#partial switch provider {
		case .GitHub_Repositories:
			private_repo, is_bool := item["private"].(json.Boolean)
			_, named := item["full_name"].(json.String)
			_, linked := item["html_url"].(json.String)
			if !is_bool || bool(private_repo) || !json_optional_text(item["description"]) || !named || !linked {continue}
			dst[n] = {json_text(item["html_url"]), json_text(item["full_name"]), json_text(item["description"])}
		case .HN_Algolia:
			if !json_optional_text(item["title"]) || !json_optional_text(item["story_text"]) {continue}
			url := json_text(item["url"])
			if url == "" {
				id := json_text(item["objectID"])
				if len(id) == 0 || len(id) > 32 {continue}
				digits := true
				for i in 0..<len(id) {if id[i] < '0' || id[i] > '9' {digits = false; break}}
				if !digits {continue}
				var_err: mem.Allocator_Error
				url, var_err = strings.concatenate({"https://news.ycombinator.com/item?id=", id}, a)
				if var_err != nil {return 0, false}
			}
			dst[n] = {url, json_text(item["title"]), json_text(item["story_text"])}
		case .OpenRouter_Exa:
			if json_text(item["type"]) != "url_citation" {continue}
			cite, citation := item["url_citation"].(json.Object)
			if !citation || json_text(cite["url"]) == "" {continue}
			dst[n].url = json_text(cite["url"])
		case: return 0, false
		}
		n += 1
		if provider == .OpenRouter_Exa && n == 5 {break}
	}
	return n, true
}

@(private)
xml_named :: proc(doc: ^xml.Document, id: xml.Element_ID, name: string) -> bool {
	el := &doc.elements[id]
	return el.kind == .Element && el.ident == name
}

@(private)
rss_candidates :: proc(body: string, dst: ^[30]Candidate, a: mem.Allocator) -> (int, bool) {
	if strings.contains(body, "<!DOCTYPE") {return 0, false}
	text := body
	if strings.has_prefix(text, "<?xml") {
		end := strings.index(text, "?>")
		if end < 0 {return 0, false}
		text = text[end+2:]
	}
	context.allocator = a
	doc, err := xml.parse_string(text, {flags = {.Ignore_Unsupported, .Decode_SGML_Entities}}, "", nil)
	defer xml.destroy(doc)
	if err != .None || doc == nil || doc.element_count == 0 || !xml_named(doc, 0, "rss") {return 0, false}
	n, examined := 0, 0
	for part in doc.elements[0].value {
		channel, c := part.(xml.Element_ID)
		if !c || !xml_named(doc, channel, "channel") {continue}
		for child in doc.elements[channel].value {
			item, has_item := child.(xml.Element_ID)
			if !has_item || !xml_named(doc, item, "item") {continue}
			if examined == len(dst) {return n, true}
			examined += 1
			row: Candidate
			for value in doc.elements[item].value {
				id, element := value.(xml.Element_ID)
				if !element || len(doc.elements[id].value) == 0 {continue}
				field, plain := doc.elements[id].value[0].(string)
				if !plain {continue}
				switch doc.elements[id].ident {
				case "link": row.url = strings.trim_space(field)
				case "title": row.title = field
				case "description": row.snippet = field
				}
			}
			if row.url != "" {dst[n] = row; n += 1}
		}
	}
	return n, true
}

@(private)
html_tag_end :: proc(text: string) -> int {
	quote: u8
	for i in 0..<len(text) {
		c := text[i]
		if quote != 0 {
			if c == quote {quote = 0}
		} else if c == '"' || c == '\'' {
			quote = c
		} else if c == '>' {return i}
	}
	return -1
}

@(private)
html_space :: proc(r: rune) -> bool {
	return r == ' ' || r == '\t' || r == '\r' || r == '\n' || r == '\f'
}

@(private)
html_attr_end :: proc(r: rune) -> bool {
	return html_space(r) || r == '=' || r == '/'
}

@(private)
duck_link :: proc(raw: string, a: mem.Allocator) -> (string, bool) {
	href, _, err := entity.unescape_html(raw, a)
	if err != nil {return "", false}
	rest := href
	if strings.has_prefix(rest, "https:") {rest = rest[6:]}
	for prefix in ([3]string{"//duckduckgo.com/l/?", "//html.duckduckgo.com/l/?", "/l/?"}) {
		if !strings.has_prefix(rest, prefix) {continue}
		query := rest[len(prefix):]
		found := false
		buf: [4096]u8
		decoded: string
		for pair in strings.split_iterator(&query, "&") {
			key, _, value := strings.partition(pair, "=")
			if key != "uddg" {continue}
			if found {return "", false}
			decoded, found = decode_query(value, buf[:])
			if !found {return "", false}
		}
		if !found {return "", false}
		value, problem := strings.clone(decoded, a)
		return value, problem == nil
	}
	if strings.has_prefix(href, "//") {
		joined, problem := strings.concatenate({"https:", href}, a)
		return joined, problem == nil
	}
	return href, true
}

@(private)
duck_attrs :: proc(tag: string) -> (href: string, result: bool) {
	rest := strings.trim_space(tag)
	for len(rest) != 0 {
		end := strings.index_proc(rest, html_attr_end)
		if end < 0 {break}
		if end == 0 {rest = rest[1:]; continue}
		name := rest[:end]
		rest = strings.trim_left_space(rest[end:])
		if !strings.has_prefix(rest, "=") {continue}
		rest = strings.trim_left_space(rest[1:])
		if len(rest) == 0 {break}
		value: string
		if rest[0] == '"' || rest[0] == '\'' {
			end = strings.index_byte(rest[1:], rest[0])
			if end < 0 {break}
			value, rest = rest[1:1+end], rest[2+end:]
		} else {
			end = strings.index_proc(rest, html_space)
			if end < 0 {end = len(rest)}
			value, rest = rest[:end], rest[end:]
		}
		if strings.equal_fold(name, "href") && href == "" {href = value}
		if strings.equal_fold(name, "class") {
			for class in strings.fields_iterator(&value) {if class == "result__a" {result = true}}
		}
		rest = strings.trim_left_space(rest)
	}
	return
}

@(private)
duck_candidates :: proc(body: string, dst: ^[30]Candidate, a: mem.Allocator) -> (int, bool) {
	if !utf8.valid_string(body) {return 0, false}
	text := body
	hidden: [64]string
	depth, n := 0, 0
	active := false
	pending: Candidate
	title: [2400]u8
	used := 0
	for n < len(dst) {
		open := strings.index_byte(text, '<')
		if open < 0 {break}
		if active && depth == 0 {used += copy(title[used:], text[:open])}
		text = text[open:]
		if strings.has_prefix(text, "<!--") {
			close := strings.index(text, "-->")
			if close < 0 {break}
			text = text[close+3:]
			continue
		}
		close := html_tag_end(text[1:])
		if close < 0 {break}
		tag := text[1:1+close]
		text = text[close+2:]
		closing := strings.has_prefix(tag, "/")
		if closing {tag = tag[1:]}
		end := strings.index_proc(tag, html_attr_end)
		if end < 0 {end = len(tag)}
		name, attrs := tag[:end], tag[end:]
		if depth > 0 {
			if closing && strings.equal_fold(name, hidden[depth-1]) {depth -= 1; continue}
			if strings.equal_fold(hidden[depth-1], "script") || strings.equal_fold(hidden[depth-1], "style") {continue}
		}
		if !closing && (strings.equal_fold(name, "script") || strings.equal_fold(name, "style") ||
			strings.equal_fold(name, "template") || strings.equal_fold(name, "noscript")) {
			if depth == len(hidden) {return 0, false}
			hidden[depth] = name
			depth += 1
			continue
		}
		if depth != 0 || !strings.equal_fold(name, "a") {continue}
		if closing {
			if !active {continue}
			active = false
			raw := string(title[:used])
			decoded, _, err := entity.unescape_html(raw, a)
			if err != nil {return 0, false}
			pending.title, err = strings.clone(decoded, a)
			if err != nil {return 0, false}
			dst[n] = pending
			n += 1
		} else {
			href, result := duck_attrs(attrs)
			active, used, pending = result, 0, {}
			if active {pending.url, _ = duck_link(href, a)}
		}
	}
	return n, true
}
