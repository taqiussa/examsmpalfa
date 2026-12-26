use chrono::{Datelike, Local};

pub fn data_tahun() -> String {
    let now = Local::now();
    let year = now.year();
    let month = now.month();

    let (start, end) = if month >= 7 {
        (year, year + 1)
    } else {
        (year - 1, year)
    };

    format_year(start, end)
}

pub fn format_year(start: i32, end: i32) -> String {
    if crate::utils::schema::canonical_year() {
        format!("{start:04}/{end:04}")
    } else {
        format!("{start:04} / {end:04}")
    }
}

/// Accept either representation at a form/query boundary, returning the
/// representation expected by the current shared DB schema.
pub fn normalize_year(value: &str) -> Option<String> {
    let (first, last) = value.trim().split_once('/')?;
    let (first, last) = (first.trim(), last.trim());
    if first.len() != 4
        || last.len() != 4
        || !first.bytes().all(|b| b.is_ascii_digit())
        || !last.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let start = first.parse::<i32>().ok()?;
    let end = last.parse::<i32>().ok()?;
    (end == start + 1 && start > 0).then(|| format_year(start, end))
}
pub fn filter_year(value: Option<String>) -> String {
    value
        .as_deref()
        .and_then(normalize_year)
        .unwrap_or_else(data_tahun)
}

#[cfg(test)]
mod tests {
    use super::{data_tahun, format_year};
    use chrono::{Datelike, Local};

    #[test]
    fn data_tahun_matches_expected_range() {
        let now = Local::now();
        let year = now.year();
        let month = now.month();

        let (start, end) = if month >= 7 {
            (year, year + 1)
        } else {
            (year - 1, year)
        };

        assert_eq!(data_tahun(), format_year(start, end));
    }
}
