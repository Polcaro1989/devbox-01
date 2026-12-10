# Logical SQL recovery companion

The Btrfs Docker/containerd checkpoint is **crash-consistent**, not a universal ACID backup.

For every normal live five-minute checkpoint, `DEVBOX_DB_LOGICAL_BACKUP=1` exports running recognized MySQL/MariaDB and PostgreSQL containers to `.devbox-system-state/db-logical/current/` before publishing the encrypted DevBox snapshot. A failed or empty export aborts the checkpoint and retains the previous complete logical export.

- MySQL/MariaDB: `--single-transaction --quick --routines --events --triggers --hex-blob --all-databases`. Requires working root credentials and transactional tables (e.g. InnoDB); nontransactional tables are not consistent.
- PostgreSQL: enumerate every non-template database and capture each one independently with `pg_dump --clean --if-exists --no-owner --no-privileges`; capture roles/tablespaces separately with `pg_dumpall --globals-only --no-role-passwords`. This avoids destructive cluster-wide restore side effects while keeping each database logically consistent.
- SQLite, Redis, MongoDB, externally hosted databases, and unknown/nonstandard image names are **not covered** by this exporter.
- Exports are companion recovery artifacts inside the encrypted state. **Do not automatically replay** dumps onto restored live databases: this can overwrite newer data. Validate SHA-256 and import into a separate recovery environment after assessing transaction point and business RPO/RTO.
- The final save does not start SQL exports after Docker has been shut down; it retains the latest successful live export. Its timestamp may be earlier than the final Docker filesystem snapshot.
- SQL backups contain potentially sensitive data. Preserve encryption and least privilege.
- No data is purged from any customer/project branch by this implementation.

Validate: `bash tests/test-database-logical-state.sh`, full `devbox-ci`, plus isolated end-to-end Docker/MySQL and independent-runner restore before production use.
