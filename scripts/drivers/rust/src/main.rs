//! rusqlite on whichever sqlite3 library sits next to the program: the gate
//! (scripts/sqlite_drivers.py) runs it on the facade and on SQLite and
//! compares what each check prints, one `name<TAB>answer` line per check.

use rusqlite::{backup, functions::FunctionFlags, params, Connection, Error, OpenFlags, MAIN_DB};
use std::time::Duration;

fn show<T: std::fmt::Debug>(name: &str, value: rusqlite::Result<T>) {
    let answer = match value {
        Ok(v) => format!("{:?}", v),
        Err(Error::SqliteFailure(e, message)) => format!("error {:?} {} {:?}", e.code, e.extended_code, message),
        Err(e) => format!("error {}", e),
    };
    println!("{}\t{}", name, answer.replace('\n', " "));
}

fn main() {
    let path = std::env::args().nth(1).expect("a database path");
    let backup_path = format!("{}.backup", path);
    let conn = Connection::open(&path).expect("open");
    conn.busy_timeout(Duration::from_millis(500)).unwrap();
    show("source_id", conn.query_row("SELECT sqlite_source_id()", [], |r| r.get::<_, String>(0)));
    show("version", conn.query_row("SELECT sqlite_version()", [], |r| r.get::<_, String>(0)));
    show("create", conn.execute_batch(
        "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, score REAL, data BLOB, note TEXT, n INTEGER DEFAULT 7);
         CREATE INDEX t_score ON t (score);"));
    show("insert with each type", (|| {
        let mut stmt = conn.prepare("INSERT INTO t (name, score, data, note) VALUES (?1, ?2, ?3, ?4)")?;
        let mut ids = vec![];
        for i in 0..5i64 {
            let note: Option<String> = if i % 2 == 0 { Some(format!("n{}", i)) } else { None };
            stmt.execute(params![format!("row{}", i), i as f64 * 1.5, vec![i as u8, 0, 255], note])?;
            ids.push(conn.last_insert_rowid());
        }
        Ok((ids, conn.changes(), conn.total_changes()))
    })());
    show("read back with types", (|| {
        let mut stmt = conn.prepare("SELECT id, name, score, data, note, n, typeof(score) FROM t ORDER BY id")?;
        let rows = stmt.query_map([], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?, r.get::<_, f64>(2)?, r.get::<_, Vec<u8>>(3)?,
                r.get::<_, Option<String>>(4)?, r.get::<_, i64>(5)?, r.get::<_, String>(6)?))
        })?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
    })());
    show("column names and declared types", (|| {
        let stmt = conn.prepare("SELECT id, name AS label, score * 2, n FROM t")?;
        Ok(stmt.columns().iter().map(|c| (c.name().to_string(), c.decl_type().map(|s| s.to_string()))).collect::<Vec<_>>())
    })());
    show("a unique violation", conn.execute("INSERT INTO t (name) VALUES ('row1')", []));
    show("a NOT NULL violation", conn.execute("INSERT INTO t (name) VALUES (NULL)", []));
    show("a syntax error", conn.execute("SELEC 1", []));
    show("a missing table", conn.prepare("SELECT * FROM missing_table").map(|_| ()));
    show("a transaction rolled back", (|| {
        let mut c2 = Connection::open(&path)?;
        let tx = c2.transaction()?;
        tx.execute("DELETE FROM t", [])?;
        tx.rollback()?;
        conn.query_row("SELECT count(*) FROM t", [], |r| r.get::<_, i64>(0))
    })());
    show("a savepoint", (|| {
        let mut c2 = Connection::open(&path)?;
        let mut tx = c2.transaction()?;
        tx.execute("UPDATE t SET n = 1 WHERE id = 1", [])?;
        {
            let sp = tx.savepoint()?;
            sp.execute("UPDATE t SET n = 2 WHERE id = 2", [])?;
        }
        tx.commit()?;
        let mut stmt = conn.prepare("SELECT n FROM t ORDER BY id")?;
        let ns = stmt.query_map([], |r| r.get::<_, i64>(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(ns)
    })());
    show("a scalar function", (|| {
        conn.create_scalar_function("twice", 1, FunctionFlags::SQLITE_UTF8 | FunctionFlags::SQLITE_DETERMINISTIC, |ctx| {
            Ok(ctx.get::<i64>(0)? * 2)
        })?;
        conn.query_row("SELECT sum(twice(id)) FROM t", [], |r| r.get::<_, i64>(0))
    })());
    show("an aggregate through a window", (|| {
        let mut stmt = conn.prepare("SELECT name, sum(score) OVER (ORDER BY id ROWS 1 PRECEDING) FROM t ORDER BY id")?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, f64>(1)?)))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
    })());
    show("a collation", (|| {
        conn.create_collation("backwards", |a, b| b.cmp(a))?;
        let mut stmt = conn.prepare("SELECT name FROM t ORDER BY name COLLATE backwards LIMIT 3")?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
    })());
    show("incremental blob I/O", (|| {
        let mut blob = conn.blob_open(MAIN_DB, "t", "data", 1, false)?;
        use std::io::{Read, Seek, SeekFrom, Write};
        blob.write_all(&[9, 8]).map_err(|e| Error::ToSqlConversionFailure(Box::new(e)))?;
        blob.seek(SeekFrom::Start(0)).map_err(|e| Error::ToSqlConversionFailure(Box::new(e)))?;
        let mut out = vec![0u8; blob.len()];
        blob.read_exact(&mut out).map_err(|e| Error::ToSqlConversionFailure(Box::new(e)))?;
        Ok(out)
    })());
    show("json", conn.query_row("SELECT json_object('a', 1, 'b', json_array(2, 3)) ->> '$.b[1]'", [], |r| r.get::<_, i64>(0)));
    show("pragmas", (|| {
        // journal_mode is left out: the facade's file journal is truncated, not
        // deleted, and says so (DE-114).
        let fk: i64 = conn.query_row("PRAGMA foreign_keys", [], |r| r.get(0))?;
        let mut stmt = conn.prepare("SELECT name, type, \"notnull\", dflt_value, pk FROM pragma_table_info('t')")?;
        let info = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?,
                                              r.get::<_, Option<String>>(3)?, r.get::<_, i64>(4)?)))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok((fk, info))
    })());
    show("a backup", (|| {
        let _ = std::fs::remove_file(&backup_path);
        let mut copy = Connection::open(&backup_path)?;
        {
            let job = backup::Backup::new(&conn, &mut copy)?;
            job.run_to_completion(5, Duration::from_millis(0), None)?;
        }
        copy.query_row("SELECT count(*), sum(id) FROM t", [], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?)))
    })());
    show("read only refuses a write", (|| {
        let ro = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        ro.execute("DELETE FROM t", [])
    })());
    show("a reopen sees the rows", (|| {
        drop(Connection::open(&path)?);
        let again = Connection::open(&path)?;
        again.query_row("SELECT group_concat(name, ',') FROM (SELECT name FROM t ORDER BY id)", [], |r| r.get::<_, String>(0))
    })());
}
