#[test]
#[allow(deprecated)]
fn rejects_legacy_encryption() {
    use lopdf::Document;
    use lopdf::encryption::crypt_filters::{Aes256CryptFilter, CryptFilter};
    use lopdf::{EncryptionState, EncryptionVersion, Permissions};
    use noko_plugin_pdf_core::{ErrorKind, Limits};
    use std::{collections::BTreeMap, sync::Arc};
    for legacy in [true, false] {
        let limits = Limits::default();
        let bytes = noko_plugin_pdf_core::synth::simple(1, "fixture");
        let mut doc = Document::load_mem(&bytes).unwrap();
        let id = lopdf::Object::string_literal("fixture-id");
        doc.trailer.set("ID", vec![id.clone(), id]);
        let key = [42u8; 32];
        let filters: BTreeMap<Vec<u8>, Arc<dyn CryptFilter>> = BTreeMap::from([(
            b"StdCF".to_vec(),
            Arc::new(Aes256CryptFilter) as Arc<dyn CryptFilter>,
        )]);
        let version = if legacy {
            EncryptionVersion::V1 {
                document: &doc,
                owner_password: "owner",
                user_password: "user",
                permissions: Permissions::all(),
            }
        } else {
            EncryptionVersion::R5 {
                encrypt_metadata: true,
                crypt_filters: filters,
                file_encryption_key: &key,
                stream_filter: b"StdCF".to_vec(),
                string_filter: b"StdCF".to_vec(),
                owner_password: "owner",
                user_password: "user",
                permissions: Permissions::all(),
            }
        };
        let state = EncryptionState::try_from(version).unwrap();
        doc.encrypt(&state).unwrap();
        let mut encrypted = Vec::new();
        doc.save_to(&mut encrypted).unwrap();
        let result =
            noko_plugin_pdf_core::load::load_document(&encrypted, &limits, Some("user"), false);
        assert_eq!(result.unwrap_err().kind, ErrorKind::Unsupported);
    }
}
