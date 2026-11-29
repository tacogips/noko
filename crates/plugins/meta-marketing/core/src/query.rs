//! Validated Graph query parameters.
use std::collections::BTreeMap;

/// User-supplied query parameters, excluding authentication and method controls.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct GraphQuery(BTreeMap<String, String>);

impl GraphQuery {
    /// Parse a percent-encoded query while rejecting malformed escapes and reserved names.
    pub fn parse(input: &str) -> Result<Self, &'static str> {
        let bytes = input.as_bytes();
        for (index, byte) in bytes.iter().enumerate() {
            if *byte == b'%'
                && (index + 2 >= bytes.len()
                    || !bytes[index + 1].is_ascii_hexdigit()
                    || !bytes[index + 2].is_ascii_hexdigit())
            {
                return Err("invalid query escape");
            }
        }
        let mut query = Self::default();
        if !input.is_empty() {
            for (name, value) in form_urlencoded::parse(input.as_bytes()) {
                query.insert(&name, &value)?;
            }
        }
        Ok(query)
    }

    /// Insert a query entry after validating its name and rejecting duplicates.
    pub fn insert(&mut self, name: &str, value: &str) -> Result<(), &'static str> {
        const RESERVED: &[&str] = &[
            "access_token",
            "appsecret_proof",
            "client_secret",
            "apikey",
            "code",
            "signed_request",
            "input_token",
            "method",
        ];
        if name.is_empty()
            || !name.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
            || RESERVED
                .iter()
                .any(|reserved| name.eq_ignore_ascii_case(reserved))
            || self.0.contains_key(name)
        {
            return Err("invalid or reserved query parameter");
        }
        self.0.insert(name.to_owned(), value.to_owned());
        Ok(())
    }

    /// Return percent-encoded parameters suitable for a URL query.
    #[must_use]
    pub fn encode(&self) -> String {
        let mut serializer = form_urlencoded::Serializer::new(String::new());
        for (key, value) in &self.0 {
            serializer.append_pair(key, value);
        }
        serializer.finish()
    }
}

#[cfg(test)]
mod tests {
    use super::GraphQuery;
    #[test]
    fn rejects_reserved_names_and_encodes_values() {
        let mut query = GraphQuery::default();
        for key in [
            "access_token",
            "ACCESS_TOKEN",
            "appsecret_proof",
            "method",
            "bad&name",
        ] {
            assert!(query.insert(key, "secret").is_err());
        }
        assert!(query.insert("fields", "id,name&value").is_ok());
        assert!(query.insert("fields", "other").is_err());
        assert_eq!(query.encode(), "fields=id%2Cname%26value");
        assert!(GraphQuery::parse("%61ccess_token=x").is_err());
        assert!(GraphQuery::parse("x=%zz").is_err());
        assert_eq!(
            GraphQuery::parse("fields=id%2Cname")
                .expect("query")
                .encode(),
            "fields=id%2Cname"
        );
    }
}
