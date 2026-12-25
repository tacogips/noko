// The client file of the user's own Google Cloud project. No client id or
// secret is in the source. Pure.
package connector_google

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import secret "../secret"

Client_Config :: struct {
	client_id:      string, // owned
	client_private: secret.Secret, // owned
	port:           u16, // 0: any free port
	path:           string, // owned, starts with "/"
}

Client_Error :: enum u8 {
	None,
	Malformed,
	Redirect,
	Memory,
}

MAX_CLIENT_FILE :: 64 * 1024

client_destroy :: proc(c: ^Client_Config) {
	delete(c.client_id)
	delete(c.path)
	secret.destroy(&c.client_private)
	c^ = {}
}

@(private)
text_member :: proc(o: json.Object, name: string) -> (string, bool) {
	v, has := o[name]
	if !has {return "", false}
	s, is_text := v.(json.String)
	return s, is_text
}

// "http://127.0.0.1:PORT/PATH" with an explicit port.
@(private)
loopback_redirect :: proc(uri: string) -> (port: u16, path: string, ok: bool) {
	PREFIX :: "http://127.0.0.1:"
	if !strings.has_prefix(uri, PREFIX) || strings.index_any(uri, "%?#@") >= 0 {return}
	rest := uri[len(PREFIX):]
	slash := strings.index_byte(rest, '/')
	if slash < 1 || slash > 5 {return}
	for c in rest[:slash] {
		if c < '0' || c > '9' {return}
	}
	n, parsed := strconv.parse_int(rest[:slash], 10)
	if !parsed || n < 1 || n > 65535 {return}
	path = rest[slash:]
	for i in 0 ..< len(path) {
		if path[i] < 0x21 || path[i] > 0x7e {return 0, "", false}
	}
	return u16(n), path, true
}

// data holds exactly one of "installed" (Desktop) and "web".
client_parse :: proc(data: []u8, out: ^Client_Config) -> Client_Error {
	out^ = {}
	if len(data) == 0 || len(data) > MAX_CLIENT_FILE {return .Malformed}
	doc: Json
	root, ok := json_open(&doc, data)
	defer json_close(&doc)
	if !ok {return doc.no_memory ? .Memory : .Malformed}

	installed, has_installed := root["installed"]
	web, has_web := root["web"]
	if has_installed == has_web {return .Malformed}
	body, is_object := (has_installed ? installed : web).(json.Object)
	if !is_object {return .Malformed}

	auth_uri, a_ok := text_member(body, "auth_uri")
	token_uri, t_ok := text_member(body, "token_uri")
	client_id, i_ok := text_member(body, "client_id")
	if !a_ok || !t_ok || !i_ok {return .Malformed}
	if auth_uri != "https://accounts.google.com/o/oauth2/auth" && auth_uri != AUTH_URL {return .Malformed}
	if token_uri != TOKEN_URL {return .Malformed}
	if client_id == "" || !secret.visible(client_id) || len(client_id) > 1024 {return .Malformed}

	private := ""
	if _, present := body["client_secret"]; present {
		s_ok: bool
		private, s_ok = text_member(body, "client_secret")
		if !s_ok || !secret.visible(private) || len(private) > 1024 {return .Malformed}
	}
	if has_web && private == "" {return .Malformed}

	list, has_list := body["redirect_uris"]
	uris, is_array := list.(json.Array)
	if !has_list || !is_array {return .Malformed}
	port: u16
	path := ""
	for item in uris {
		uri, is_text := item.(json.String)
		if !is_text {return .Malformed}
		p, where_, fine := loopback_redirect(uri)
		if fine {
			port, path = p, where_
			break
		}
	}
	if path == "" {
		if has_web {return .Redirect}
		bare := false
		for item in uris {
			uri, _ := item.(json.String)
			if uri == "http://localhost" || uri == "http://localhost/" || uri == "http://127.0.0.1" || uri == "http://127.0.0.1/" {
				bare = true
			}
		}
		if !bare {return .Redirect}
		path = "/"
	}

	id, id_err := strings.clone(client_id)
	where_, path_err := strings.clone(path)
	out.client_id, out.path, out.port = id, where_, port
	if id_err != nil || path_err != nil {
		client_destroy(out)
		return .Memory
	}
	if private != "" {
		s, made := secret.make_secret(private)
		if !made {
			client_destroy(out)
			return .Memory
		}
		out.client_private = s
	}
	return .None
}
