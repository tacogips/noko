package localweb

Account_Path_Bytes :: enum u8 {
	other, status, register_options, login_options, register_finish, login_finish, logout,
}

Account_Method_Bytes :: enum u8 {other, get, post}

Account_Line :: struct {
	method: Account_Method_Bytes,
	path:   Account_Path_Bytes,
}

// Borrow the parsed method and whole target for this call. The two byte
// observations are independent and returned by value.
account_request_line :: proc(method, target: string) -> Account_Line {
	line: Account_Line
	switch method {
	case "GET":  line.method = .get
	case "POST": line.method = .post
	}
	switch target {
	case "/api/v1/auth/status":           line.path = .status
	case "/api/v1/auth/register/options": line.path = .register_options
	case "/api/v1/auth/login/options":    line.path = .login_options
	case "/api/v1/auth/register/finish":  line.path = .register_finish
	case "/api/v1/auth/login/finish":     line.path = .login_finish
	case "/api/v1/auth/logout":           line.path = .logout
	}
	return line
}
