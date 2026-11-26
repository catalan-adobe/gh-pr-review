//! Review bodies and descriptions, rendered with `tui-markdown` in the theme's colors.

use crate::theme::Theme;
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span, Text};
use tui_markdown::{Options, StyleSheet, from_str_with_options};

#[derive(Debug, Clone)]
struct Sheet {
    accent: Color,
    code: Style,
    muted: Style,
}

impl StyleSheet for Sheet {
    fn heading(&self, level: u8) -> Style {
        let s = Style::new().fg(self.accent).add_modifier(Modifier::BOLD);
        match level {
            1 => s.add_modifier(Modifier::UNDERLINED),
            2 | 3 => s,
            _ => Style::new().add_modifier(Modifier::BOLD),
        }
    }

    fn code(&self) -> Style {
        self.code
    }

    fn link(&self) -> Style {
        Style::new().fg(self.accent).add_modifier(Modifier::UNDERLINED)
    }

    fn blockquote(&self) -> Style {
        self.muted
    }

    fn html(&self) -> Style {
        self.muted
    }
}

/// Renders Markdown into owned text, so it can be kept between frames.
pub fn render(md: &str, theme: &Theme) -> Text<'static> {
    // `\r\n` from GitHub bodies would show as stray characters.
    // Variation selector 16 asks for emoji presentation (`⚠️`): terminals then draw two columns
    // where the width tables say one, and the row shifts. Text presentation is enough here.
    let md = md.replace("\r\n", "\n").replace('\u{FE0F}', "");
    let sheet = Sheet { accent: theme.accent, code: theme.warn(), muted: theme.muted() };
    let text = from_str_with_options(&md, &Options::new(sheet));
    let lines: Vec<Line<'static>> = text
        .lines
        .into_iter()
        .map(|l| {
            let spans: Vec<Span<'static>> =
                l.spans.into_iter().map(|s| Span::styled(s.content.into_owned(), s.style)).collect();
            Line::from(spans).style(l.style).alignment(l.alignment.unwrap_or_default())
        })
        .collect();
    Text::from(lines).style(text.style)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::theme::Mode;

    #[test]
    fn renders_review_sections() {
        let theme = Theme::new(Mode::Dark, "cyan", true, false);
        let md = "### Issues\r\n\r\n#### \u{26A0}\u{FE0F} Critical\r\n\r\n- **[a.rs:1]** Broken `x`.\r\n";
        let text = render(md, &theme);
        let plain: Vec<String> = text.lines.iter().map(|l| l.to_string()).collect();
        assert!(plain.iter().any(|l| l.contains("Issues")), "{plain:?}");
        assert!(plain.iter().any(|l| l.contains("[a.rs:1]") && l.contains("Broken")), "{plain:?}");
        assert!(!plain.iter().any(|l| l.contains('\r') || l.contains('\u{FE0F}')));
        let heading = text.lines.iter().find(|l| l.to_string().contains("Issues")).unwrap();
        let cyan = |s: &Style| s.fg == Some(Color::Cyan);
        assert!(cyan(&heading.style) || heading.spans.iter().any(|s| cyan(&s.style)), "{heading:?}");
    }
}
