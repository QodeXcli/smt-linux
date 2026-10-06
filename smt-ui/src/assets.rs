//! The front end, embedded in the binary.
//!
//! Three files, compiled in with `include_str!`, so the console is one executable with
//! nothing to install beside it and no directory of assets to lose. The page is Persian
//! and right-to-left, and it renders [`crate::state::ConsoleState`] and nothing else — a
//! label that the Rust side cannot account for would be a claim nobody can check.

/// The page.
pub const INDEX_HTML: &str = include_str!("../assets/index.html");

/// Its styles.
pub const APP_CSS: &str = include_str!("../assets/app.css");

/// Its behaviour: poll `/api/state`, render, post actions.
pub const APP_JS: &str = include_str!("../assets/app.js");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_page_is_right_to_left_persian() {
        assert!(INDEX_HTML.contains("dir=\"rtl\""));
        assert!(INDEX_HTML.contains("lang=\"fa\""));
    }

    #[test]
    fn the_page_loads_its_own_assets_and_nothing_from_the_internet() {
        // The machine PC is on a factory network that may have no route out, and a
        // console that waits on a font CDN is a console that does not open.
        assert!(!INDEX_HTML.contains("http://"), "no external resource");
        assert!(!INDEX_HTML.contains("https://"), "no external resource");
    }
}
