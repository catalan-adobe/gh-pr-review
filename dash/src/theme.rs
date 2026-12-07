//! Colors and symbols. One accent color, a color and a symbol per label, a color per stage (whose cell says its name),
//! so meaning never depends on color alone. `NO_COLOR` strips every color after drawing (see `ui::strip_colors`);
//! `--ascii` swaps the Unicode symbols for ASCII ones.

use crate::config::{ThemeConfig, ThemeMode};
use crate::model::{Label, Severity, Stage};
use ratatui::style::{Color, Modifier, Style};
use std::str::FromStr;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Dark,
    Light,
}

#[derive(Debug, Clone)]
pub struct Theme {
    pub mode: Mode,
    pub accent: Color,
    /// False with `NO_COLOR`: every color is removed after drawing.
    pub color: bool,
    pub ascii: bool,
    green: Color,
    cyan: Color,
    yellow: Color,
    red: Color,
    magenta: Color,
    gray: Color,
}

impl Theme {
    pub fn new(mode: Mode, accent: &str, color: bool, ascii: bool) -> Theme {
        let (green, cyan, yellow, red, magenta, gray) = match mode {
            Mode::Dark => (Color::Green, Color::Cyan, Color::Yellow, Color::Red, Color::Magenta, Color::DarkGray),
            // Darker variants that stay readable on a light background.
            Mode::Light => (
                Color::Indexed(28),
                Color::Indexed(30),
                Color::Indexed(130),
                Color::Indexed(160),
                Color::Indexed(127),
                Color::Indexed(244),
            ),
        };
        let accent = match (mode, accent.trim().to_ascii_lowercase().as_str()) {
            (Mode::Light, "cyan") => cyan,
            (_, name) => Color::from_str(name).unwrap_or(cyan),
        };
        Theme { mode, accent, color, ascii, green, cyan, yellow, red, magenta, gray }
    }

    /// Resolves the config and the environment: `auto` reads `COLORFGBG` and falls back to dark.
    pub fn from_config(cfg: &ThemeConfig, mode_override: Option<ThemeMode>, no_color: bool, ascii: bool) -> Theme {
        let mode = match mode_override.unwrap_or(cfg.mode) {
            ThemeMode::Dark => Mode::Dark,
            ThemeMode::Light => Mode::Light,
            ThemeMode::Auto => detect_mode(std::env::var("COLORFGBG").ok().as_deref()),
        };
        Theme::new(mode, &cfg.accent, !no_color, ascii)
    }

    pub fn accent(&self) -> Style {
        Style::new().fg(self.accent)
    }
    pub fn muted(&self) -> Style {
        Style::new().fg(self.gray)
    }
    pub fn dim(&self) -> Style {
        Style::new().add_modifier(Modifier::DIM)
    }
    pub fn good(&self) -> Style {
        Style::new().fg(self.green)
    }
    pub fn bad(&self) -> Style {
        Style::new().fg(self.red)
    }
    pub fn warn(&self) -> Style {
        Style::new().fg(self.yellow)
    }
    pub fn bold(&self) -> Style {
        Style::new().add_modifier(Modifier::BOLD)
    }

    pub fn label(&self, label: Label) -> Style {
        match label {
            Label::Ready => Style::new().fg(self.green),
            Label::Converging => Style::new().fg(self.cyan),
            Label::Early => Style::new().fg(self.gray),
            Label::NitLoop => Style::new().fg(self.yellow),
            Label::Churning => Style::new().fg(self.red),
            Label::Stale | Label::Superseded => self.dim(),
            Label::New | Label::InReview | Label::Unknown | Label::Other => Style::new(),
        }
    }

    /// The stage cell: NOW bold yellow, HAND bold magenta (my move too, a hand-off), WAIT gray. Bold keeps my moves
    /// apart without color.
    pub fn stage(&self, stage: Stage) -> Style {
        match stage {
            Stage::Now => Style::new().fg(self.yellow).add_modifier(Modifier::BOLD),
            Stage::Hand => Style::new().fg(self.magenta).add_modifier(Modifier::BOLD),
            Stage::Wait => self.muted(),
        }
    }

    pub fn severity(&self, s: Severity) -> Style {
        match s {
            Severity::Critical => self.bad().add_modifier(Modifier::BOLD),
            Severity::Important => self.warn(),
            Severity::Minor => self.muted(),
        }
    }

    pub fn label_symbol(&self, label: Label) -> &'static str {
        match (label, self.ascii) {
            (Label::Ready, false) => "✓",
            (Label::Ready, true) => "+",
            (Label::Converging, false) => "○",
            (Label::Converging, true) => "o",
            (Label::Early, false) => "◐",
            (Label::Early, true) => "-",
            (Label::NitLoop, false) => "◆",
            (Label::NitLoop, true) => "~",
            (Label::Churning, false) => "●",
            (Label::Churning, true) => "!",
            (Label::New, false) => "◇",
            (Label::New, true) => "*",
            (Label::InReview, false) => "◌",
            (Label::InReview, true) => ".",
            (Label::Stale, false) => "…",
            (Label::Stale, true) => "z",
            (Label::Superseded, false) => "↷",
            (Label::Superseded, true) => ">",
            (Label::Unknown, _) => "?",
            (Label::Other, false) => "·",
            (Label::Other, true) => "#",
        }
    }

    pub fn severity_symbol(&self, s: Severity) -> &'static str {
        match s {
            Severity::Critical => "C",
            Severity::Important => "I",
            Severity::Minor => "m",
        }
    }

    pub fn sym(&self, unicode: &'static str, ascii: &'static str) -> &'static str {
        if self.ascii { ascii } else { unicode }
    }

    /// The selection bar on the left of the selected row.
    pub fn bar(&self) -> &'static str {
        self.sym("▌", ">")
    }
    pub fn flag(&self) -> &'static str {
        self.sym("⚑", "!")
    }
    pub fn arrow(&self) -> &'static str {
        self.sym("→", "->")
    }
    pub fn ellipsis(&self) -> &'static str {
        self.sym("…", "~")
    }
    pub fn dot(&self) -> &'static str {
        self.sym("·", "-")
    }
    pub fn cross(&self) -> &'static str {
        self.sym("✗", "x")
    }
    pub fn spinner(&self) -> &'static str {
        // Not `*`: that's unread's mark, in the same place on a row.
        self.sym("⟳", "@")
    }
}

/// `COLORFGBG` is `fg;bg` (sometimes `fg;x;bg`); a background of 7 or 15 is light.
pub fn detect_mode(colorfgbg: Option<&str>) -> Mode {
    match colorfgbg.and_then(|v| v.rsplit(';').next()).and_then(|bg| bg.parse::<u8>().ok()) {
        Some(7) | Some(15) => Mode::Light,
        _ => Mode::Dark,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_mode_reads_colorfgbg_and_falls_back_to_dark() {
        assert_eq!(detect_mode(Some("0;15")), Mode::Light);
        assert_eq!(detect_mode(Some("15;0")), Mode::Dark);
        assert_eq!(detect_mode(Some("0;default;7")), Mode::Light);
        assert_eq!(detect_mode(None), Mode::Dark);
    }

    #[test]
    fn accent_from_config() {
        assert_eq!(Theme::new(Mode::Dark, "magenta", true, false).accent, Color::Magenta);
        assert_eq!(Theme::new(Mode::Dark, "#ff8800", true, false).accent, Color::Rgb(255, 136, 0));
        assert_eq!(Theme::new(Mode::Dark, "nonsense", true, false).accent, Color::Cyan);
    }

    #[test]
    fn every_stage_has_its_own_color_in_both_modes() {
        use std::collections::HashSet;
        for mode in [Mode::Dark, Mode::Light] {
            let t = Theme::new(mode, "cyan", true, false);
            let colors: HashSet<_> = Stage::ALL.iter().map(|s| t.stage(*s).fg).collect();
            assert_eq!(colors.len(), 3, "{mode:?}");
            assert!(t.stage(Stage::Now).add_modifier.contains(Modifier::BOLD));
        }
    }

    #[test]
    fn every_label_has_a_distinct_symbol() {
        use std::collections::HashSet;
        for ascii in [false, true] {
            let t = Theme::new(Mode::Dark, "cyan", true, ascii);
            let labels = [
                Label::Ready,
                Label::Converging,
                Label::Early,
                Label::NitLoop,
                Label::Churning,
                Label::Unknown,
                Label::New,
                Label::InReview,
                Label::Stale,
                Label::Superseded,
                Label::Other,
            ];
            let syms: HashSet<_> = labels.iter().map(|l| t.label_symbol(*l)).collect();
            assert_eq!(syms.len(), labels.len());
            if ascii {
                assert!(syms.iter().all(|s| s.is_ascii()));
            }
        }
    }
}
