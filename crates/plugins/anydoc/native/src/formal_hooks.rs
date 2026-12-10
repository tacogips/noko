//! Narrow access to native parsers for the formal conformance harness.

use noko_plugin_anydoc_core::{ErrorKind, Format};

/// Runs the production DEFLATE decoder with its output cap.
pub fn inflate(input: &[u8], cap: usize) -> Result<Vec<u8>, ErrorKind> {
    crate::deflate::inflate(input, cap)
}

/// Extracts all entries using the production archive parser.
pub fn archive_extract(input: &[u8]) -> Result<Vec<(String, Vec<u8>)>, ErrorKind> {
    crate::archive::extract(input, |_| true)
}

/// Extracts a legacy compound document.
pub fn legacy_extract(input: &[u8], format: Format) -> Result<String, ErrorKind> {
    crate::legacy::extract(input, format)
}

/// Extracts text from PDF streams.
pub fn pdf_stream_extract(input: &[u8]) -> Result<String, ErrorKind> {
    crate::pdf_stream::extract(input)
}

/// Decodes a PDF content stream's text.
pub fn pdf_text(input: &[u8]) -> Result<String, ErrorKind> {
    crate::pdf_stream::text(input)
}

/// Extracts text from RTF.
pub fn rtf_extract(input: &[u8]) -> Result<String, ErrorKind> {
    crate::rtf::extract(input)
}

/// Extracts spreadsheet cells from archive parts.
pub fn spreadsheet_extract(parts: &[(String, Vec<u8>)]) -> Result<String, ErrorKind> {
    crate::spreadsheet::extract(parts)
}

/// Decodes the entities handled by the native XML parser.
pub fn decode_xml_entities(input: &str) -> Result<String, ErrorKind> {
    crate::decode_xml_entities(input)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inflate_enforces_the_output_limit() {
        // A final, uncompressed DEFLATE block containing `abc`.
        let input = [1, 3, 0, 0xfc, 0xff, b'a', b'b', b'c'];
        assert_eq!(inflate(&input, 3), Ok(b"abc".to_vec()));
        assert!(inflate(&input, 2).is_err());
    }

    #[test]
    fn xml_entities_do_not_expand_external_names() {
        assert_eq!(
            decode_xml_entities("&external; &#65;"),
            Ok("&external; A".into())
        );
        assert!(decode_xml_entities("&#1114112;").is_err());
        assert!(decode_xml_entities("&#1;").is_err());
        assert!(decode_xml_entities("\u{1}").is_err());
        assert_eq!(decode_xml_entities("&#9;").as_deref(), Ok("\t"));
    }

    #[test]
    fn pdf_escape_divergence_fixtures() {
        // P9-DIV-ANYDOC-PDF-ESCAPE: preserve observed behavior alongside PDF expectations.
        let fixtures: &[(&[u8], &str, &str)] = &[
            (br"(a\nb) Tj", "a\nb", "anb"),
            (br"(\101) Tj", "A", "101"),
            (br"<41> Tj", "A", ""),
        ];
        for (input, expected, _) in fixtures {
            assert_eq!(pdf_text(input).as_deref(), Ok(*expected));
        }
        assert_eq!(pdf_text(br"/ToUnicode <4> Tj").as_deref(), Ok("@"));
    }

    #[test]
    fn parser_hooks_reject_empty_archives_and_legacy_documents() {
        assert!(archive_extract(&[]).is_err());
        assert!(legacy_extract(&[], Format::Doc).is_err());
    }
    #[test]
    fn hostile_parser_regressions() {
        // Highly compressible 4096-byte payload, with its output limit one byte short.
        let bomb = [
            237, 193, 1, 13, 0, 0, 0, 194, 160, 108, 239, 95, 202, 30, 14, 40, 0, 0, 0, 224, 221, 0,
        ];
        assert_eq!(inflate(&bomb, 4096).map(|v| v.len()), Ok(4096));
        assert!(inflate(&bomb, 4095).is_err());
        let depth = format!("{{\\rtf1{}x{}}}", "{".repeat(10_000), "}".repeat(10_000));
        // P9-DIV-ANYDOC-RTF-DEPTH: this currently accepts depth 10,000.
        assert!(rtf_extract(depth.as_bytes()).is_ok());
        let billion = "<!DOCTYPE a [<!ENTITY a '1234567890'><!ENTITY b '&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;'>]>&b;";
        assert_eq!(decode_xml_entities(billion).as_deref(), Ok(billion));
        // Malformed octal is observed as digits, and an odd CMap is ignored.
        assert_eq!(pdf_text(br"(\89) Tj").as_deref(), Ok("89"));
        assert_eq!(pdf_stream_extract(b"<< /ToUnicode 1 0 R >>\nstream\n1 beginbfchar <01> <0041> endbfchar <01> Tj\nendstream").as_deref(), Ok("A"));
        assert_eq!(pdf_stream_extract(b"<< >>\nstream\n1 beginbfchar <01> <0041> endbfchar\nendstream\n<< >>\nstream\n<01> Tj\nendstream").as_deref(), Ok("A"));
    }
}
