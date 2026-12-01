use super::HostEngineConfig;
use std::{ops::Deref, sync::Arc};

pub(super) enum AttemptConfig<'a> {
    Borrowed(&'a HostEngineConfig),
    Owned(Arc<HostEngineConfig>),
}

impl Deref for AttemptConfig<'_> {
    type Target = HostEngineConfig;

    fn deref(&self) -> &Self::Target {
        match self {
            Self::Borrowed(config) => config,
            Self::Owned(config) => config,
        }
    }
}
