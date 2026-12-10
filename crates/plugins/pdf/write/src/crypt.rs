use crate::{plain, save_bounded};
use lopdf::{
    EncryptionState, EncryptionVersion, Permissions,
    encryption::crypt_filters::{Aes128CryptFilter, Aes256CryptFilter, CryptFilter},
};
use noko_plugin_pdf_core::{ErrorKind, Limits, PdfError, load::LoadedDocument};
use ring::rand::{SecureRandom, SystemRandom};
use std::{collections::BTreeMap, sync::Arc};
#[derive(Debug, Clone, Copy)]
pub enum Algorithm {
    Aes256,
    Aes128,
    Rc4_128,
}
pub struct EncryptRequest {
    pub algorithm: Algorithm,
    pub user_password: String,
    pub owner_password: Option<String>,
    pub allow_legacy_rc4: bool,
}
fn random(bytes: &mut [u8]) -> Result<(), PdfError> {
    SystemRandom::new()
        .fill(bytes)
        .map_err(|_| PdfError::new(ErrorKind::Internal, "random generator failed"))
}
pub fn decrypt(mut doc: LoadedDocument, limits: &Limits) -> Result<Vec<u8>, PdfError> {
    doc.doc.trailer.remove(b"Encrypt");
    doc.doc.prune_objects();
    save_bounded(&mut doc.doc, limits)
}
pub fn encrypt(
    mut doc: LoadedDocument,
    request: EncryptRequest,
    limits: &Limits,
) -> Result<Vec<u8>, PdfError> {
    plain(&doc)?;
    if matches!(request.algorithm, Algorithm::Rc4_128) && !request.allow_legacy_rc4 {
        return Err(PdfError::new(
            ErrorKind::Unsupported,
            "legacy encryption disabled",
        ));
    }
    let mut key = [0_u8; 32];
    random(&mut key)?;
    if !doc.doc.trailer.has(b"ID") {
        let mut random_id = [0_u8; 16];
        random(&mut random_id)?;
        let id = lopdf::Object::String(random_id.to_vec(), lopdf::StringFormat::Hexadecimal);
        doc.doc.trailer.set("ID", vec![id.clone(), id]);
    }
    let mut random_owner = [0_u8; 32];
    random(&mut random_owner)?;
    let generated: String = random_owner.iter().map(|b| format!("{b:02x}")).collect();
    let owner = request.owner_password.as_deref().unwrap_or(&generated);
    let user = &request.user_password;
    let permissions = Permissions::all();
    let filter: Arc<dyn CryptFilter> = match request.algorithm {
        Algorithm::Aes256 => Arc::new(Aes256CryptFilter),
        _ => Arc::new(Aes128CryptFilter),
    };
    let filters = BTreeMap::from([(b"StdCF".to_vec(), filter)]);
    let version = match request.algorithm {
        Algorithm::Aes256 => EncryptionVersion::V5 {
            encrypt_metadata: true,
            crypt_filters: filters,
            file_encryption_key: &key,
            stream_filter: b"StdCF".to_vec(),
            string_filter: b"StdCF".to_vec(),
            owner_password: owner,
            user_password: user,
            permissions,
        },
        Algorithm::Aes128 => EncryptionVersion::V4 {
            document: &doc.doc,
            encrypt_metadata: true,
            crypt_filters: filters,
            stream_filter: b"StdCF".to_vec(),
            string_filter: b"StdCF".to_vec(),
            owner_password: owner,
            user_password: user,
            permissions,
        },
        Algorithm::Rc4_128 => EncryptionVersion::V2 {
            document: &doc.doc,
            owner_password: owner,
            user_password: user,
            key_length: 128,
            permissions,
        },
    };
    let state = EncryptionState::try_from(version)
        .map_err(|_| PdfError::new(ErrorKind::Internal, "encryption setup failed"))?;
    doc.doc
        .encrypt(&state)
        .map_err(|_| PdfError::new(ErrorKind::Internal, "encryption failed"))?;
    save_bounded(&mut doc.doc, limits)
}
