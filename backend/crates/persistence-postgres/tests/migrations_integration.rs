//! Startup migration after a rollback: the previous image meets a database a
//! newer image has migrated (OT-014 7.1, `migrations/README.md`).

use persistence_postgres::Database;
use sqlx::PgPool;

/// Records a migration this binary doesn't have, as a newer image would.
async fn record_newer_migration(pool: &PgPool) {
    sqlx::query(
        "INSERT INTO _sqlx_migrations (version, description, success, checksum, execution_time)
         VALUES (99991231235959, 'from a newer image', TRUE, '\\x00', 0)",
    )
    .execute(pool)
    .await
    .unwrap();
}

#[sqlx::test(migrations = "../../migrations")]
async fn previous_image_starts_against_a_newer_schema(pool: PgPool) {
    record_newer_migration(&pool).await;

    Database::from_pool(pool.clone())
        .run_migrations()
        .await
        .expect("a migration from a newer image must not stop startup");

    let newer: i64 =
        sqlx::query_scalar("SELECT count(*) FROM _sqlx_migrations WHERE version = 99991231235959")
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(newer, 1, "the newer image's record stays");
}

#[sqlx::test(migrations = "../../migrations")]
async fn an_edited_migration_still_stops_startup(pool: PgPool) {
    record_newer_migration(&pool).await;
    sqlx::query(
        "UPDATE _sqlx_migrations SET checksum = '\\x00'
         WHERE version = (SELECT min(version) FROM _sqlx_migrations)",
    )
    .execute(&pool)
    .await
    .unwrap();

    let result = Database::from_pool(pool).run_migrations().await;
    assert!(result.is_err(), "a changed checksum must still fail");
}
