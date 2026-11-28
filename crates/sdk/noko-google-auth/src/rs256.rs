//! In-process RSA signing for service-account assertions.
use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use ring::{
    rand::SystemRandom,
    signature::{RSA_PKCS1_SHA256, RsaKeyPair},
};
use serde::Serialize;
use zeroize::Zeroizing;

use crate::SecretString;

/// Failure to load an RSA key, validate claims, or sign an assertion.
#[derive(Debug, thiserror::Error)]
pub enum Rs256Error {
    #[error("invalid RSA private key")]
    InvalidKey,
    #[error("invalid service account claims")]
    InvalidClaims,
    #[error("RSA signing failed")]
    Signing,
}

/// A parsed RSA key, with no raw private key retained by this wrapper.
pub struct Rs256Signer {
    key: RsaKeyPair,
}

/// Claims used in a Google service-account assertion.
#[derive(Debug, Clone, Serialize)]
pub struct ServiceAccountClaims {
    pub iss: String,
    pub scope: String,
    pub aud: String,
    pub iat: i64,
    pub exp: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sub: Option<String>,
}

impl Rs256Signer {
    /// Decode an unencrypted PKCS#8 or PKCS#1 PEM private key.
    pub fn from_pem(pem: &str) -> Result<Self, Rs256Error> {
        let mut lines = pem.trim().lines();
        let header = lines.next().ok_or(Rs256Error::InvalidKey)?.trim();
        let (footer, pkcs1) = match header {
            "-----BEGIN PRIVATE KEY-----" => ("-----END PRIVATE KEY-----", false),
            "-----BEGIN RSA PRIVATE KEY-----" => ("-----END RSA PRIVATE KEY-----", true),
            _ => return Err(Rs256Error::InvalidKey),
        };
        let mut encoded = Zeroizing::new(String::new());
        let mut ended = false;
        for line in lines {
            let line = line.trim();
            if ended {
                return Err(Rs256Error::InvalidKey);
            }
            if line == footer {
                ended = true;
                continue;
            }
            if line.is_empty() {
                return Err(Rs256Error::InvalidKey);
            }
            encoded.push_str(line);
        }
        if !ended || encoded.is_empty() {
            return Err(Rs256Error::InvalidKey);
        }
        let mut der = Zeroizing::new(Vec::new());
        STANDARD
            .decode_vec(encoded.as_bytes(), &mut der)
            .map_err(|_| Rs256Error::InvalidKey)?;
        let wrapped = if pkcs1 { Some(wrap_pkcs1(&der)) } else { None };
        let input = wrapped.as_deref().map_or(der.as_slice(), Vec::as_slice);
        let key = RsaKeyPair::from_pkcs8(input).map_err(|_| Rs256Error::InvalidKey)?;
        Ok(Self { key })
    }

    /// Sign arbitrary bytes using RSASSA-PKCS1-v1_5 with SHA-256.
    pub fn sign_bytes(&self, message: &[u8]) -> Result<Vec<u8>, Rs256Error> {
        let mut signature = vec![0; self.key.public().modulus_len()];
        self.key
            .sign(
                &RSA_PKCS1_SHA256,
                &SystemRandom::new(),
                message,
                &mut signature,
            )
            .map_err(|_| Rs256Error::Signing)?;
        Ok(signature)
    }

    /// Sign a one-hour service-account JWT.
    pub fn sign_jwt(
        &self,
        key_id: Option<&str>,
        claims: &ServiceAccountClaims,
    ) -> Result<SecretString, Rs256Error> {
        if claims.iat < 0 || claims.iat.checked_add(3600) != Some(claims.exp) {
            return Err(Rs256Error::InvalidClaims);
        }
        #[derive(Serialize)]
        struct Header<'a> {
            alg: &'static str,
            typ: &'static str,
            #[serde(skip_serializing_if = "Option::is_none")]
            kid: Option<&'a str>,
        }
        let header = serde_json::to_vec(&Header {
            alg: "RS256",
            typ: "JWT",
            kid: key_id,
        })
        .map_err(|_| Rs256Error::Signing)?;
        let payload = serde_json::to_vec(claims).map_err(|_| Rs256Error::Signing)?;
        let message = format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(header),
            URL_SAFE_NO_PAD.encode(payload)
        );
        let signature = self.sign_bytes(message.as_bytes())?;
        Ok(SecretString::new(format!(
            "{message}.{}",
            URL_SAFE_NO_PAD.encode(signature)
        )))
    }
}

fn append_length(output: &mut Vec<u8>, length: usize) {
    if length < 128 {
        output.push(length as u8);
    } else {
        let bytes = length.to_be_bytes();
        let first = bytes
            .iter()
            .position(|byte| *byte != 0)
            .unwrap_or(bytes.len());
        output.push(0x80 | (bytes.len() - first) as u8);
        output.extend_from_slice(&bytes[first..]);
    }
}

fn wrap_pkcs1(der: &[u8]) -> Zeroizing<Vec<u8>> {
    const PREFIX: &[u8] = &[
        0x02, 0x01, 0x00, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01,
        0x01, 0x05, 0x00,
    ];
    let mut inner = Zeroizing::new(Vec::new());
    inner.extend_from_slice(PREFIX);
    inner.push(0x04);
    append_length(&mut inner, der.len());
    inner.extend_from_slice(der);
    let mut result = Zeroizing::new(Vec::new());
    result.push(0x30);
    append_length(&mut result, inner.len());
    result.extend_from_slice(&inner);
    result
}
