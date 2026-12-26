//! Shared DB cutover mode. Detect the schema at process startup; restart after
//! the coordinated SIAKAD migration, before accepting requests again.
use std::sync::atomic::{AtomicBool, Ordering};
static CANONICAL: AtomicBool = AtomicBool::new(false);
static CANONICAL_YEAR: AtomicBool = AtomicBool::new(false);
pub fn canonical() -> bool {
    #[cfg(test)]
    if std::env::var_os("EXAM_TEST_CANONICAL").is_some() {
        return true;
    }
    CANONICAL.load(Ordering::Relaxed)
}
pub fn canonical_year() -> bool {
    #[cfg(test)]
    {
        std::env::var_os("EXAM_TEST_CANONICAL").is_some()
    }
    #[cfg(not(test))]
    {
        CANONICAL_YEAR.load(Ordering::Relaxed)
    }
}
pub async fn detect(pool: &sqlx::MySqlPool) -> Result<(), sqlx::Error> {
    let nis_columns: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='user_siswa' AND COLUMN_NAME='nis' AND DATA_TYPE='varchar' AND CHARACTER_MAXIMUM_LENGTH=30")
        .fetch_one(pool).await?;
    let year_columns: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='siswas' AND COLUMN_NAME='tahun' AND DATA_TYPE='char' AND CHARACTER_MAXIMUM_LENGTH=9")
        .fetch_one(pool).await?;
    // Production already stores compact years even before column changes.
    // Detect spaced legacy snapshots through actual persisted data.
    let spaced: i64 =
        sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM siswas WHERE tahun LIKE '% / %' LIMIT 1)")
            .fetch_one(pool)
            .await?;
    CANONICAL.store(nis_columns == 1, Ordering::Relaxed);
    CANONICAL_YEAR.store(year_columns == 1 || spaced == 0, Ordering::Relaxed);
    Ok(())
}
pub fn valid_nis(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 30
        && value.bytes().all(|b| b.is_ascii_digit())
        && value.bytes().any(|b| b != b'0')
        && (canonical()
            || (!value.starts_with('0') && value.parse::<u32>().is_ok_and(|n| n <= 16_777_215)))
}
