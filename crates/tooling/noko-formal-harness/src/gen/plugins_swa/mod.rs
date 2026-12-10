pub mod apple_platform_gate;
pub mod pdf_policy;
pub mod s3_anydoc_policy;
pub mod social_tier_policy;
pub mod web_public_ip_guard;
pub mod webhooky_security;
pub mod x_author_collection;
pub mod x_digest;
pub mod x_following_timeline;
pub mod x_lookup_collection;

pub(crate) const GENERATORS: &[super::Generator] = &[
    apple_platform_gate::GENERATOR,
    pdf_policy::GENERATOR,
    s3_anydoc_policy::GENERATOR,
    social_tier_policy::GENERATOR,
    web_public_ip_guard::GENERATOR,
    webhooky_security::GENERATOR,
    x_author_collection::GENERATOR,
    x_digest::GENERATOR,
    x_following_timeline::GENERATOR,
    x_lookup_collection::GENERATOR,
];
