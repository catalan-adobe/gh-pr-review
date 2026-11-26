//! A one-line sparkline of blocking findings per round. A round without a code review
//! (Rethink) or without a count is a gap.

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
pub fn sparkline(values: &[Option<u32>], width: usize, ascii: bool) -> String {
    if width == 0 || values.is_empty() {
        return String::new();
    }
    let bars = if ascii { ASCII_BARS } else { BARS };
    let max = values.iter().flatten().copied().max().unwrap_or(0);
    let (cut, shown) =
        if values.len() > width { (true, &values[values.len() - (width - 1)..]) } else { (false, values) };
    let mut out = String::new();
    if cut {
        out.push(if ascii { '<' } else { '…' });
    }
    for v in shown {
        out.push(match v {
            None => ' ',
            Some(_) if max == 0 => bars[0],
            Some(v) => bars[((*v as u64 * 7 + max as u64 / 2) / max as u64).min(7) as usize],
        });
    }
    out
}

pub fn trend(values: &[Option<u32>]) -> Trend {
    let mut counted = values.iter().flatten();
    match (counted.next(), counted.next_back()) {
        (Some(first), Some(last)) if last < first => Trend::Down,
        (Some(_), Some(_)) => Trend::NotDown,
        _ => Trend::Unknown,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scales_to_the_max_and_leaves_gaps() {
        assert_eq!(sparkline(&[Some(0), Some(7), None, Some(14)], 12, false), "▁▅ █");
        assert_eq!(sparkline(&[Some(0), Some(7), None, Some(14)], 12, true), "_= #");
        assert_eq!(sparkline(&[Some(0), Some(0)], 12, false), "▁▁");
        assert_eq!(sparkline(&[None], 12, false), " ");
        assert_eq!(sparkline(&[], 12, false), "");
    }

    #[test]
    fn cuts_old_rounds_behind_an_ellipsis() {
        let v: Vec<Option<u32>> = (1..=14).map(Some).collect();
        let s = sparkline(&v, 12, false);
        assert_eq!(s.chars().count(), 12);
        assert!(s.starts_with('…') && s.ends_with('█'));
        assert!(sparkline(&v, 12, true).starts_with('<'));
    }

    #[test]
    fn trend_compares_first_and_last_counted_rounds() {
        assert_eq!(trend(&[Some(9), Some(7)]), Trend::Down);
        assert_eq!(trend(&[Some(9), None, Some(10)]), Trend::NotDown);
        assert_eq!(trend(&[Some(3), Some(3)]), Trend::NotDown);
        assert_eq!(trend(&[None, Some(3), None]), Trend::Unknown);
        assert_eq!(trend(&[]), Trend::Unknown);
    }
}
