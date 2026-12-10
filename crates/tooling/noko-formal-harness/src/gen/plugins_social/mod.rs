mod instagram;
mod meta_journal;
mod meta_policy;
mod threads;
mod tik_tok;
mod x_core;
mod x_read_guards;
mod x_write;

pub(crate) const GENERATORS: &[super::Generator] = &[
    instagram::GENERATOR,
    meta_journal::GENERATOR,
    meta_policy::GENERATOR,
    threads::GENERATOR,
    tik_tok::GENERATOR,
    x_core::GENERATOR,
    x_write::GENERATOR,
    x_read_guards::GENERATOR,
];
