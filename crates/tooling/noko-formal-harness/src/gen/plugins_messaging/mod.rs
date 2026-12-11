mod resend;
mod webhooky;

pub(crate) const GENERATORS: &[super::Generator] = &[resend::GENERATOR, webhooky::GENERATOR];
