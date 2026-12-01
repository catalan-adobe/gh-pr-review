//! A one-line sparkline of blocking findings per round. A round without a code review
//! (Rethink) is a gap; a code review whose count is unknown is a `?`, never a 0.

use crate::model::Blocking;

const BARS: [char; 8] = ['▁', '▂', '▃', '▄', '▅', '▆', '▇', '█'];
const ASCII_BARS: [char; 8] = ['_', '.', '-', '~', '=', '+', '*', '#'];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Trend {
    /// The last value is lower than the first: green.
    Down,
    /// The last value is not lower than the first: red.
    NotDown,
    /// Fewer than two counted rounds.
    Unknown,
}

/// Renders at most `width` characters; older rounds are cut first, behind an ellipsis.
pub fn sparkline(values: &[Blocking], width: usize, ascii: bool) -> String {
    if width == 0 || values.is_empty() {
        return String::new();
    }
    let bars = if ascii { ASCII_BARS } else { BARS };
    let max = values.iter().filter_map(|v| v.count()).max().unwrap_or(0);
    let (cut, shown) =
        if values.len() > width { (true, &values[values.len() - (width - 1)..]) } else { (false, values) };
    let mut out = String::new();
    if cut {
        out.push(if ascii { '<' } else { '…' });
    }
    for v in shown {
        out.push(match v {
            Blocking::NoReview => ' ',
            Blocking::Unknown => '?',
            Blocking::Count(_) if max == 0 => bars[0],
            Blocking::Count(v) => bars[((*v as u64 * 7 + max as u64 / 2) / max as u64).min(7) as usize],
        });
    }
    out
}

/// The first and the last counted rounds compared; rounds without a count are skipped.
pub fn trend(values: &[Blocking]) -> Trend {
    let mut counted = values.iter().filter_map(|v| v.count());
    match (counted.next(), counted.next_back()) {
        (Some(first), Some(last)) if last < first => Trend::Down,
        (Some(_), Some(_)) => Trend::NotDown,
        _ => Trend::Unknown,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Blocking::{Count, NoReview, Unknown};

    #[test]
    fn scales_to_the_max_and_leaves_gaps() {
        assert_eq!(sparkline(&[Count(0), Count(7), NoReview, Count(14)], 12, false), "▁▅ █");
        assert_eq!(sparkline(&[Count(0), Count(7), NoReview, Count(14)], 12, true), "_= #");
        assert_eq!(sparkline(&[Count(0), Count(0)], 12, false), "▁▁");
        assert_eq!(sparkline(&[NoReview], 12, false), " ");
        assert_eq!(sparkline(&[], 12, false), "");
    }

    #[test]
    fn an_unknown_count_is_a_question_mark_never_a_zero() {
        assert_eq!(sparkline(&[Count(3), Unknown], 12, false), "█?");
        assert_eq!(sparkline(&[Count(3), Unknown], 12, true), "#?");
        assert_eq!(sparkline(&[Unknown], 12, false), "?");
    }

    #[test]
    fn cuts_old_rounds_behind_an_ellipsis() {
        let v: Vec<Blocking> = (1..=14).map(Count).collect();
        let s = sparkline(&v, 12, false);
        assert_eq!(s.chars().count(), 12);
        assert!(s.starts_with('…') && s.ends_with('█'));
        assert!(sparkline(&v, 12, true).starts_with('<'));
    }

    #[test]
    fn trend_compares_first_and_last_counted_rounds() {
        assert_eq!(trend(&[Count(9), Count(7)]), Trend::Down);
        assert_eq!(trend(&[Count(9), NoReview, Count(10)]), Trend::NotDown);
        assert_eq!(trend(&[Count(3), Count(3)]), Trend::NotDown);
        assert_eq!(trend(&[Count(5), Count(3), Unknown]), Trend::Down);
        assert_eq!(trend(&[NoReview, Count(3), Unknown]), Trend::Unknown);
        assert_eq!(trend(&[]), Trend::Unknown);
    }
}
