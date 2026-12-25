package pdfcli

// Argument decoding of the write commands (design section 2). Pure: no file is
// touched and nothing is allocated. Every string borrows argv.

import "core:unicode/utf8"
import "../pdfwrite"

Write_Verb :: enum u8 {
	None,
	Merge,
	Split,
	Extract_Pages,
	Delete_Pages,
	Reorder,
	Rotate,
	Set_Metadata,
	Clear_Metadata,
	Optimize,
	Encrypt,
	Decrypt,
}

Write_Stop :: enum u8 {
	None,
	Help,
	Option_Unknown,
	Option_Repeated,
	Option_Missing_Value,
	Output_Required,
	Dir_Required,
	File_Required,
	File_Count,
	File_Invalid,
	File_Stdin,
	File_Too_Long,
	File_Url,
	Output_Invalid,
	Pages_Required,
	Order_Required,
	Degrees_Required,
	Degrees_Invalid,
	Selection_Required,
	List_Invalid,
	Too_Many_Parts,
	Password_File_Required,
	Metadata_Required,
	Metadata_Conflict,
	Text_Invalid,
	Algorithm_Invalid,
	Legacy_Algorithm,
}

Write_Decision :: struct {
	verb:          Write_Verb,
	stop:          Write_Stop,
	files:         [pdfwrite.MAX_INPUTS]string,
	count:         int,
	output:        string, // the file, or for split the directory
	list:          string, // --pages, --order or --ranges
	each_page:     bool,
	clear:         bool,
	degrees:       i32,
	info:          [pdfwrite.Info_Key]Maybe(string),
	user_file:     string,
	owner_file:    string,
	has_owner:     bool,
	password_file: string,
	has_password:  bool,
	algorithm:     pdfwrite.Algorithm,
}

write_verb_of :: proc "contextless" (word: string) -> Write_Verb {
	switch word {
	case "merge":          return .Merge
	case "split":          return .Split
	case "extract-pages":  return .Extract_Pages
	case "delete-pages":   return .Delete_Pages
	case "reorder":        return .Reorder
	case "rotate":         return .Rotate
	case "set-metadata":   return .Set_Metadata
	case "clear-metadata": return .Clear_Metadata
	case "optimize":       return .Optimize
	case "encrypt":        return .Encrypt
	case "decrypt":        return .Decrypt
	}
	return .None
}

write_operation :: proc "contextless" (v: Write_Verb) -> string {
	switch v {
	case .None:           return ""
	case .Merge:          return "merge"
	case .Split:          return "split"
	case .Extract_Pages:  return "extract-pages"
	case .Delete_Pages:   return "delete-pages"
	case .Reorder:        return "reorder"
	case .Rotate:         return "rotate"
	case .Set_Metadata:   return "set-metadata"
	case .Clear_Metadata: return "clear-metadata"
	case .Optimize:       return "optimize"
	case .Encrypt:        return "encrypt"
	case .Decrypt:        return "decrypt"
	}
	return ""
}

@(private)
Write_Option :: enum u8 {
	None,
	Output,
	Output_Dir,
	Ranges,
	Each_Page,
	Pages,
	Order,
	Degrees,
	Title,
	Author,
	Subject,
	Keywords,
	Creator,
	Producer,
	Clear_Metadata,
	User_Password_File,
	Owner_Password_File,
	Algorithm,
	Password_File,
}

@(private)
write_option_of :: proc "contextless" (word: string) -> Write_Option {
	switch word {
	case "--output":              return .Output
	case "--output-dir":          return .Output_Dir
	case "--ranges":              return .Ranges
	case "--each-page":           return .Each_Page
	case "--pages":               return .Pages
	case "--order":               return .Order
	case "--degrees":             return .Degrees
	case "--title":               return .Title
	case "--author":              return .Author
	case "--subject":             return .Subject
	case "--keywords":            return .Keywords
	case "--creator":             return .Creator
	case "--producer":            return .Producer
	case "--clear-metadata":      return .Clear_Metadata
	case "--user-password-file":  return .User_Password_File
	case "--owner-password-file": return .Owner_Password_File
	case "--algorithm":           return .Algorithm
	case "--password-file":       return .Password_File
	}
	return .None
}

@(private)
write_allows :: proc "contextless" (v: Write_Verb, o: Write_Option) -> bool {
	switch o {
	case .None:
		return false
	case .Output:
		return v != .Split
	case .Output_Dir, .Ranges, .Each_Page:
		return v == .Split
	case .Pages:
		return v == .Extract_Pages || v == .Delete_Pages || v == .Rotate
	case .Order:
		return v == .Reorder
	case .Degrees:
		return v == .Rotate
	case .Title, .Author, .Subject, .Keywords, .Creator, .Producer, .Clear_Metadata:
		return v == .Set_Metadata
	case .User_Password_File, .Owner_Password_File, .Algorithm:
		return v == .Encrypt
	case .Password_File:
		return v == .Decrypt
	}
	return false
}

// The rules every input file name follows.
@(private)
write_input_stop :: proc "contextless" (path: string) -> Write_Stop {
	if len(path) == 0 {
		return .File_Invalid
	}
	if path == "-" {
		return .File_Stdin
	}
	if len(path) > MAX_PATH_BYTES {
		return .File_Too_Long
	}
	for k in 0 ..< len(path) {
		if path[k] == 0 {
			return .File_Invalid
		}
	}
	if has_url_prefix(path) {
		return .File_Url
	}
	return .None
}

// An output name is reported in the result, so it is UTF-8, and it names a
// new entry of a directory.
@(private)
write_output_ok :: proc(path: string) -> bool {
	if len(path) == 0 || len(path) > MAX_PATH_BYTES || !utf8.valid_string(path) {
		return false
	}
	start := 0
	for k in 0 ..< len(path) {
		if path[k] == 0 {
			return false
		}
		if path[k] == '/' {
			start = k + 1
		}
	}
	leaf := path[start:]
	return leaf != "" && leaf != "." && leaf != ".."
}

// The number of `;` separated parts, or a stop.
@(private)
write_ranges_stop :: proc(spec: string) -> Write_Stop {
	parts := 0
	start := 0
	for k in 0 ..= len(spec) {
		if k < len(spec) && spec[k] != ';' {
			continue
		}
		if !pdfwrite.list_syntax(spec[start:k]) {
			return .List_Invalid
		}
		parts += 1
		if parts > pdfwrite.MAX_PARTS {
			return .Too_Many_Parts
		}
		start = k + 1
	}
	return .None
}

// Pure. `tail` is argv after `noko pdf` and starts with a write verb.
write_decide :: proc(tail: []string) -> Write_Decision {
	d: Write_Decision
	if len(tail) == 0 {
		return d
	}
	d.verb = write_verb_of(tail[0])
	if d.verb == .None {
		return d
	}
	seen: bit_set[Write_Option]
	values: [Write_Option]string
	ended := false
	operands := 0
	k := 1
	for k < len(tail) {
		arg := tail[k]
		k += 1
		if !ended && len(arg) >= 2 && arg[0] == '-' {
			if arg == "--" {
				ended = true
				continue
			}
			if arg == "--help" || arg == "-h" {
				d.stop = .Help
				return d
			}
			option := write_option_of(arg)
			if option == .None || !write_allows(d.verb, option) {
				d.stop = .Option_Unknown
				return d
			}
			if option in seen {
				d.stop = .Option_Repeated
				return d
			}
			seen += {option}
			if option == .Each_Page || option == .Clear_Metadata {
				continue
			}
			if k >= len(tail) || (len(tail[k]) >= 2 && tail[k][:2] == "--") {
				d.stop = .Option_Missing_Value
				return d
			}
			values[option] = tail[k]
			k += 1
			continue
		}
		if operands < len(d.files) {
			d.files[operands] = arg
		}
		operands += 1
	}

	if operands == 0 {
		d.stop = .File_Required
		return d
	}
	if d.verb == .Merge ? (operands < 2 || operands > pdfwrite.MAX_INPUTS) : operands != 1 {
		d.stop = .File_Count
		return d
	}
	d.count = operands
	for path in d.files[:d.count] {
		if stop := write_input_stop(path); stop != .None {
			d.stop = stop
			return d
		}
	}

	if d.verb == .Split {
		if .Output_Dir not_in seen {
			d.stop = .Dir_Required
			return d
		}
		d.output = values[.Output_Dir]
	} else {
		if .Output not_in seen {
			d.stop = .Output_Required
			return d
		}
		d.output = values[.Output]
	}
	if !write_output_ok(d.output) {
		d.stop = .Output_Invalid
		return d
	}

	#partial switch d.verb {
	case .Split:
		if (.Each_Page in seen) == (.Ranges in seen) {
			d.stop = .Selection_Required
			return d
		}
		d.each_page = .Each_Page in seen
		d.list = values[.Ranges]
		if !d.each_page {
			d.stop = write_ranges_stop(d.list)
		}
	case .Extract_Pages, .Delete_Pages, .Rotate:
		if .Pages not_in seen {
			d.stop = .Pages_Required
			return d
		}
		d.list = values[.Pages]
		if !pdfwrite.list_syntax(d.list) {
			d.stop = .List_Invalid
			return d
		}
		if d.verb == .Rotate {
			if .Degrees not_in seen {
				d.stop = .Degrees_Required
				return d
			}
			switch values[.Degrees] {
			case "90":
				d.degrees = 90
			case "180":
				d.degrees = 180
			case "270":
				d.degrees = 270
			case "-90":
				d.degrees = -90
			case:
				d.stop = .Degrees_Invalid
			}
		}
	case .Reorder:
		if .Order not_in seen {
			d.stop = .Order_Required
			return d
		}
		d.list = values[.Order]
		if !pdfwrite.list_syntax(d.list) {
			d.stop = .List_Invalid
		}
	case .Set_Metadata:
		options := [pdfwrite.Info_Key]Write_Option {
			.Title    = .Title,
			.Author   = .Author,
			.Subject  = .Subject,
			.Keywords = .Keywords,
			.Creator  = .Creator,
			.Producer = .Producer,
		}
		any := false
		for option, key in options {
			if option not_in seen {
				continue
			}
			if !utf8.valid_string(values[option]) {
				d.stop = .Text_Invalid
				return d
			}
			d.info[key] = values[option]
			any = true
		}
		if .Clear_Metadata in seen {
			if any {
				d.stop = .Metadata_Conflict
				return d
			}
			d.verb = .Clear_Metadata
			d.clear = true
		} else if !any {
			d.stop = .Metadata_Required
		}
	case .Clear_Metadata:
		d.clear = true
	case .Encrypt:
		if .User_Password_File not_in seen {
			d.stop = .Password_File_Required
			return d
		}
		d.user_file = values[.User_Password_File]
		d.has_owner = .Owner_Password_File in seen
		d.owner_file = values[.Owner_Password_File]
		if write_input_stop(d.user_file) != .None || d.has_owner && write_input_stop(d.owner_file) != .None {
			d.stop = .File_Invalid
			return d
		}
		if .Algorithm in seen {
			switch values[.Algorithm] {
			case "aes-256", "aes256":
				d.algorithm = .Aes_256
			case "aes-128", "aes128":
				d.algorithm = .Aes_128
			case "rc4-128":
				d.stop = .Legacy_Algorithm
			case:
				d.stop = .Algorithm_Invalid
			}
		}
	case .Decrypt:
		d.has_password = .Password_File in seen
		d.password_file = values[.Password_File]
		if d.has_password && write_input_stop(d.password_file) != .None {
			d.stop = .File_Invalid
		}
	}
	return d
}

@(private)
write_stop_message :: proc "contextless" (s: Write_Stop) -> string {
	switch s {
	case .None, .Help:            return "help"
	case .Option_Unknown:         return "unknown option"
	case .Option_Repeated:        return "an option was given more than once"
	case .Option_Missing_Value:   return "an option needs a value"
	case .Output_Required:        return "--output is required"
	case .Dir_Required:           return "--output-dir is required"
	case .File_Required:          return "a file is required"
	case .File_Count:             return "merge takes 2 to 64 files, every other command exactly one"
	case .File_Invalid:           return "a file name is not usable"
	case .File_Stdin:             return "standard input is not supported; name a local file"
	case .File_Too_Long:          return "a file name is longer than 1023 bytes"
	case .File_Url:               return "URLs are not supported; name a local file"
	case .Output_Invalid:         return "the output name is not usable"
	case .Pages_Required:         return "--pages is required"
	case .Order_Required:         return "--order is required"
	case .Degrees_Required:       return "--degrees is required"
	case .Degrees_Invalid:        return "--degrees must be 90, 180, 270 or -90"
	case .Selection_Required:     return "exactly one of --each-page and --ranges is required"
	case .List_Invalid:           return "a page list must look like 1,3-5,8- with pages 1 to 100000"
	case .Too_Many_Parts:         return "more than 1000 parts"
	case .Password_File_Required: return "--user-password-file is required"
	case .Metadata_Required:      return "name at least one metadata value or --clear-metadata"
	case .Metadata_Conflict:      return "--clear-metadata cannot be combined with a metadata value"
	case .Text_Invalid:           return "a metadata value is not UTF-8"
	case .Algorithm_Invalid:      return "--algorithm must be aes-256 or aes-128"
	case .Legacy_Algorithm:       return "RC4 does not protect a new file; use aes-256 or aes-128"
	}
	return "invalid command line"
}
