//! PDF plugin core.
#![forbid(unsafe_code)]
pub use lopdf;
pub mod error;
pub mod guard;
pub mod limits;
pub mod load;
pub mod names;
pub mod policy;
pub mod selection;
#[doc(hidden)]
pub mod synth;
pub use error::{ErrorKind, PdfError, exit_code, kind_name};
pub use limits::Limits;
