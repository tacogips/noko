//! Implemented CLI bindings from the surface catalog.
use noko_surface::{Availability, Binding, SurfaceKind};
#[must_use]
pub fn cli_inventory() -> Vec<(&'static str, &'static [&'static str])> {
    noko_surface::catalog()
        .iter()
        .filter(|row| {
            row.availability.iter().any(|(kind, availability)| {
                *kind == SurfaceKind::Cli && *availability == Availability::Implemented
            })
        })
        .flat_map(|row| row.bindings.iter())
        .filter_map(|binding| match binding {
            Binding::Cli { path, options } => Some((*path, *options)),
            _ => None,
        })
        .collect()
}
