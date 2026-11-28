//! Google authentication primitives.
#![forbid(unsafe_code)]

pub mod bootstrap;
pub mod callback;
pub mod client_config;
pub mod env;
pub mod error;
pub mod gcloud;
pub mod http_auth;
pub mod oauth_client;
pub mod product;
pub mod rs256;
pub mod storage;

pub use noko_oauth::SecretString;

pub use oauth_client::{OAuthClient, OAuthClientError, OAuthErrorDetail, OAuthTokenResponse};
pub use rs256::{Rs256Error, Rs256Signer, ServiceAccountClaims};
