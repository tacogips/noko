mod collect;
mod strategy;

pub(crate) const GENERATORS: &[super::Generator] = &[collect::GENERATOR, strategy::GENERATOR];
