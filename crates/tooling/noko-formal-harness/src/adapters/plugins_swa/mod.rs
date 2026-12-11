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

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    let mut entries = Vec::new();
    entries.extend_from_slice(apple_platform_gate::ENTRIES);
    entries.extend_from_slice(pdf_policy::ENTRIES);
    entries.extend_from_slice(s3_anydoc_policy::ENTRIES);
    entries.extend_from_slice(social_tier_policy::ENTRIES);
    entries.extend_from_slice(web_public_ip_guard::ENTRIES);
    entries.extend_from_slice(webhooky_security::ENTRIES);
    entries.extend_from_slice(x_author_collection::ENTRIES);
    entries.extend_from_slice(x_digest::ENTRIES);
    entries.extend_from_slice(x_following_timeline::ENTRIES);
    entries.extend_from_slice(x_lookup_collection::ENTRIES);
    entries
}
