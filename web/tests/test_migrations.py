import sqlite3

import pytest


def test_failed_migration_rolls_back_schema_and_record():
    from app.migrations import _apply_migration

    conn = sqlite3.connect(":memory:")
    conn.execute("create table migrations (name text primary key, applied_at text not null)")
    conn.execute("create trigger fail_migration_record before insert on migrations begin select raise(abort, 'injected failure'); end")
    with pytest.raises(RuntimeError, match="Migration '022_test' failed"):
        _apply_migration(conn, "022_test", "create table transient_data (id integer)")
    assert conn.execute("select name from sqlite_master where type = 'table' and name = 'transient_data'").fetchone() is None
    assert conn.execute("select * from migrations").fetchall() == []
    conn.close()
