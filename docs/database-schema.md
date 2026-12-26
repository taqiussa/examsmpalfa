# Exam SMP Alfa: shared database contract

The SIAKAD Laravel repo owns the coordinated schema migration. Do not run old SQLx migrations against the live shared database. Internal exam IDs (signed BIGINT/i64) and their foreign keys remain exactly compatible; cross-application foreign identifiers reference SIAKAD unsigned BIGINT parent keys. Current production and target year strings are compact YYYY/YYYY; historical local snapshots use YYYY / YYYY.

## Tables owned by the exam application

| Table | Standardized columns |
|---|---|
| ujians | id signed BIGINT, mata_pelajaran_id/user_id unsigned BIGINT; tahun CHAR(9) NOT NULL (legacy default preserved, forms require valid year); created_by nullable |
| hasil_nilais | id, ujian_id signed BIGINT; nis VARCHAR(30) NOT NULL, mata_pelajaran_id unsigned BIGINT, tahun CHAR(9) NOT NULL; existing exact DECIMAL(5,2) results and unique key unchanged |
| ujian_jawabans | internal signed BIGINT ids; nis VARCHAR(30) NOT NULL; existing scores, answer/status constraints preserved |
| ujian_pengerjaans | internal signed BIGINT ids; nis VARCHAR(30) NOT NULL, tahun CHAR(9) NULL, kelas_id BIGINT UNSIGNED NULL, session/gelombang unsigned tinyint NULL, existing status/deadline/total_nilai preserved |
| ujian_pesertas | id signed BIGINT; nis VARCHAR(30) NOT NULL, tahun CHAR(9) NOT NULL, kelas_id BIGINT UNSIGNED NULL, sesi/gelombang unsigned tinyint; production unique year/NIS; prior full-schedule unique dropped; group lookup index unchanged |
| ujian_tokens | id/ujian_id signed BIGINT; tahun CHAR(9) NULL; existing token and group data preserved |
| ujian_soals, soals | existing signed BIGINT internal identifiers, uniqueness and foreign keys, question and grading columns unchanged |

## Global exam participant registry

Each student has a single global assignment per academic year: `UNIQUE (tahun, nis)`. This constraint is owned by the coordinated SIAKAD migration, not an unattended SQLx migration. The previous unique key on year/NIS/lab/session/group becomes redundant; preserve the group lookup index. The owner-approved reconciliation removed 133 redundant assignment rows without matching exam attempts; verified backup and zero duplicate groups preceded the constraint application. Do not remove or rewrite historical exam attempts, answers or results: `ujian_pengerjaans` independently stores its exam/token and original schedule, with no foreign key to `ujian_pesertas.id`.

Upload locks the matching academic record before reading the participant registry. Repeat uploads of the same class/lab/session/group are no-op; different schedules for a student in the spreadsheet or persisted registry return an Indonesian explanation rather than creating duplicates or silently moving the student. An invalid/conflicting batch is rolled back. The database annual unique key supplies the final race and alternate-writer guard after cutover (completed 2026-12-26).

## Shared SIAKAD tables

- user_siswa, siswas, penilaians, nilai_rapors, biodatas, orang_tuas, absensis: NIS treated as a string, preserving leading zeros. Legacy numeric NIS is explicitly cast to CHAR when decoded by SQLx.
- Academic years CHAR(9); semester TINYINT UNSIGNED (1/2) for SIAKAD core tables. The report grade identity is `UNIQUE (tahun, semester, nis, mata_pelajaran_id)`, independent of class transfers; the old class-specific unique index is retained for lookup. Sync locks the current student enrollment and updates the single existing report row by ID, assigning the authoritative class; if multiple historical rows exist, it reports the conflict in Indonesian and rolls back the entire batch without merging or deleting data. Semester filters and grade-lock checks keep historical business rules. Grade sync accepts only valid exact integral grades in 0–100, and preserves transaction, update-or-insert, locked-grade, duplicate/conflict safeguards. No grade formula change.
- IDs pointing at unsigned parent keys are exact SQL unsigned types; existing UI/API identifiers are signed i64 in positive domain and explicit casts where reading mixed old/new schemas. No exam internal PK signedness is changed.

## Cutover

On process startup the app checks user_siswa.nis's schema type and the siswas year schema/actual stored values. Current production uses compact years and the physical CHAR(9) conversion. A restored legacy snapshot with spaced years uses spaced year form values and writes. Both entered variants normalize to whichever persisted representation is active; malformed/nonconsecutive years are rejected on write. Legacy MEDIUMINT mode constrains NIS creation to lossless positive range/no leading zero; target VARCHAR mode allows up to 30 digits and retains stored text. The exam application was restarted after coordinated DDL on 2026-12-26, enabling target NIS input validation. Both SIAKAD migration batches 226 and 227 are Ran; the Exam public login responds HTTP 200. Restart the exam application after any future relevant schema-type changes. Never permit writes during partially completed schema DDL.

## Verification

Offline compile: SQLX_OFFLINE=true cargo test. Set TEST_DATABASE_URL to an explicitly local MariaDB admin URL (never production); tests generate and drop independent named synthetic databases. Legacy fixtures use existing numeric/spaced schema. Set EXAM_TEST_CANONICAL=1 for the target fixture, including a leading-zero test student and CHAR/VARCHAR/unsigned types. Existing SQLx compile-time metadata applies to unchanged users/roles and kelas ID/name queries; changed academic queries use dynamic SQLx with explicit casts.
