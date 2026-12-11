use noko_plugin_anydoc_core::ErrorKind;

#[derive(Clone, Copy)]
struct Group {
    skip: bool,
    unicode_fallback: usize,
}

pub(crate) fn extract(bytes: &[u8]) -> Result<String, ErrorKind> {
    if !bytes.starts_with(b"{\\rtf") {
        return Err(ErrorKind::Malformed);
    }
    let mut state = Group {
        skip: false,
        unicode_fallback: 1,
    };
    let mut stack = Vec::new();
    let mut out = String::new();
    let mut index = 0;
    let mut fallback = 0;
    let mut high_surrogate = None;
    while index < bytes.len() {
        let byte = bytes[index];
        index += 1;
        match byte {
            b'{' => {
                stack.push(state);
            }
            b'}' => {
                state = stack.pop().ok_or(ErrorKind::Malformed)?;
                high_surrogate = None;
            }
            b'\\' => {
                let Some(&next) = bytes.get(index) else {
                    return Err(ErrorKind::Malformed);
                };
                index += 1;
                if next == b'*' {
                    state.skip = true;
                    continue;
                }
                if matches!(next, b'\\' | b'{' | b'}' | b'\'') {
                    let value = if next == b'\'' {
                        let digits = bytes.get(index..index + 2).ok_or(ErrorKind::Malformed)?;
                        index += 2;
                        let hex = std::str::from_utf8(digits).map_err(|_| ErrorKind::Malformed)?;
                        let value =
                            u8::from_str_radix(hex, 16).map_err(|_| ErrorKind::Malformed)?;
                        cp1252(value)
                    } else {
                        char::from(next)
                    };
                    if fallback > 0 {
                        fallback -= 1;
                    } else if !state.skip {
                        out.push(value);
                    }
                    continue;
                }
                if !next.is_ascii_alphabetic() {
                    continue;
                }
                let start = index - 1;
                while bytes.get(index).is_some_and(u8::is_ascii_alphabetic) {
                    index += 1;
                }
                let word = &bytes[start..index];
                let number_start = index;
                if bytes.get(index) == Some(&b'-') {
                    index += 1;
                }
                while bytes.get(index).is_some_and(u8::is_ascii_digit) {
                    index += 1;
                }
                let number = std::str::from_utf8(&bytes[number_start..index])
                    .ok()
                    .and_then(|n| n.parse::<i32>().ok());
                if bytes.get(index) == Some(&b' ') {
                    index += 1;
                }
                if matches!(
                    word,
                    b"fonttbl" | b"colortbl" | b"stylesheet" | b"info" | b"pict" | b"object"
                ) {
                    state.skip = true;
                }
                if state.skip {
                    continue;
                }
                match word {
                    b"uc" => {
                        if let Some(n) = number.and_then(|n| usize::try_from(n).ok()) {
                            state.unicode_fallback = n;
                        }
                    }
                    b"u" => {
                        if let Some(n) = number.and_then(|n| i16::try_from(n).ok()) {
                            let unit = n as u16;
                            if (0xd800..=0xdbff).contains(&unit) {
                                high_surrogate = Some(unit);
                            } else if (0xdc00..=0xdfff).contains(&unit) {
                                if let Some(high) = high_surrogate.take()
                                    && let Some(ch) =
                                        char::decode_utf16([high, unit]).next().and_then(Result::ok)
                                {
                                    out.push(ch);
                                }
                            } else if let Some(ch) = char::from_u32(u32::from(unit)) {
                                high_surrogate = None;
                                out.push(ch);
                            }
                            fallback = state.unicode_fallback;
                        }
                    }
                    b"par" | b"line" => out.push('\n'),
                    b"tab" => out.push('\t'),
                    _ => {}
                }
            }
            b'\r' | b'\n' => {}
            _ => {
                if fallback > 0 {
                    fallback -= 1;
                } else if !state.skip {
                    out.push(cp1252(byte));
                }
            }
        }
    }
    if !stack.is_empty() {
        return Err(ErrorKind::Malformed);
    }
    Ok(out.trim().to_owned())
}

fn cp1252(byte: u8) -> char {
    const SPECIAL: [char; 32] = [
        '€', '\u{81}', '‚', 'ƒ', '„', '…', '†', '‡', 'ˆ', '‰', 'Š', '‹', 'Œ', '\u{8d}', 'Ž',
        '\u{8f}', '\u{90}', '‘', '’', '“', '”', '•', '–', '—', '˜', '™', 'š', '›', 'œ', '\u{9d}',
        'ž', 'Ÿ',
    ];
    if (0x80..=0x9f).contains(&byte) {
        SPECIAL[usize::from(byte - 0x80)]
    } else {
        char::from(byte)
    }
}
