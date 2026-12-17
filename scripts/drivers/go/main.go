// database/sql with mattn/go-sqlite3 built with the libsqlite3 tag: it links
// the system's sqlite3 and runs on whichever sqlite3.dll sits next to it. The
// gate (scripts/sqlite_drivers.py) runs it on the facade and on SQLite and
// compares what each check prints, one `name<TAB>answer` line per check.
package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"strings"

	sqlite3 "github.com/mattn/go-sqlite3"
)

func show(name string, value any, err error) {
	answer := fmt.Sprintf("%#v", value)
	if err != nil {
		var e sqlite3.Error
		if errors.As(err, &e) {
			answer = fmt.Sprintf("error %d %d %s", int(e.Code), int(e.ExtendedCode), e.Error())
		} else {
			answer = "error " + err.Error()
		}
	}
	fmt.Printf("%s\t%s\n", name, strings.ReplaceAll(answer, "\n", " "))
}

func main() {
	path := os.Args[1]
	sql.Register("sqlite3_hooked", &sqlite3.SQLiteDriver{
		ConnectHook: func(conn *sqlite3.SQLiteConn) error {
			if err := conn.RegisterFunc("twice", func(x int64) int64 { return 2 * x }, true); err != nil {
				return err
			}
			return conn.RegisterCollation("backwards", func(a, b string) int { return strings.Compare(b, a) })
		},
	})
	db, err := sql.Open("sqlite3_hooked", "file:"+path+"?_busy_timeout=500&_foreign_keys=on")
	if err != nil {
		panic(err)
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	ctx := context.Background()

	var source, version string
	err = db.QueryRow("SELECT sqlite_source_id()").Scan(&source)
	show("source_id", source, err)
	err = db.QueryRow("SELECT sqlite_version()").Scan(&version)
	show("version", version, err)
	_, err = db.Exec(`CREATE TABLE p (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
		CREATE TABLE t (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id) ON DELETE CASCADE, score REAL, data BLOB, note TEXT, at TIMESTAMP);`)
	show("create", nil, err)

	ids := []int64{}
	err = func() error {
		if _, err := db.Exec("INSERT INTO p (name) VALUES ('a'), ('b')"); err != nil {
			return err
		}
		stmt, err := db.Prepare("INSERT INTO t (pid, score, data, note, at) VALUES (?, ?, ?, ?, ?)")
		if err != nil {
			return err
		}
		defer stmt.Close()
		for i := 0; i < 4; i++ {
			var note any
			if i%2 == 0 {
				note = fmt.Sprintf("n%d", i)
			}
			r, err := stmt.Exec(1+i%2, float64(i)*1.5, []byte{byte(i), 0, 255}, note, "2024-01-02 03:04:05")
			if err != nil {
				return err
			}
			id, _ := r.LastInsertId()
			ids = append(ids, id)
		}
		return nil
	}()
	show("insert with each type", ids, err)

	type row struct {
		ID    int64
		Score float64
		Data  []byte
		Note  sql.NullString
		Kind  string
	}
	rows := []row{}
	err = func() error {
		r, err := db.Query("SELECT id, score, data, note, typeof(at) FROM t ORDER BY id")
		if err != nil {
			return err
		}
		defer r.Close()
		for r.Next() {
			var x row
			if err := r.Scan(&x.ID, &x.Score, &x.Data, &x.Note, &x.Kind); err != nil {
				return err
			}
			rows = append(rows, x)
		}
		return r.Err()
	}()
	show("read back with types", rows, err)

	types := []string{}
	err = func() error {
		r, err := db.Query("SELECT id, score AS s, note, at FROM t LIMIT 1")
		if err != nil {
			return err
		}
		defer r.Close()
		cts, err := r.ColumnTypes()
		for _, c := range cts {
			types = append(types, c.Name()+":"+c.DatabaseTypeName())
		}
		return err
	}()
	show("column names and declared types", types, err)

	_, err = db.Exec("INSERT INTO p (name) VALUES ('a')")
	show("a unique violation", nil, err)
	_, err = db.Exec("INSERT INTO t (pid) VALUES (99)")
	show("a foreign key violation", nil, err)
	_, err = db.Exec("SELEC 1")
	show("a syntax error", nil, err)

	err = func() error {
		tx, err := db.BeginTx(ctx, nil)
		if err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM t"); err != nil {
			return err
		}
		return tx.Rollback()
	}()
	var count int64
	if err == nil {
		err = db.QueryRow("SELECT count(*) FROM t").Scan(&count)
	}
	show("a transaction rolled back", count, err)

	err = func() error {
		tx, err := db.BeginTx(ctx, nil)
		if err != nil {
			return err
		}
		if _, err := tx.Exec("UPDATE t SET note = 'kept' WHERE id = 1"); err != nil {
			return err
		}
		if _, err := tx.Exec("SAVEPOINT s; UPDATE t SET note = 'gone' WHERE id = 2; ROLLBACK TO s; RELEASE s"); err != nil {
			return err
		}
		return tx.Commit()
	}()
	notes := []sql.NullString{}
	if err == nil {
		r, qerr := db.Query("SELECT note FROM t ORDER BY id")
		err = qerr
		if qerr == nil {
			for r.Next() {
				var n sql.NullString
				r.Scan(&n)
				notes = append(notes, n)
			}
			r.Close()
		}
	}
	show("a savepoint", notes, err)

	var twice int64
	err = db.QueryRow("SELECT sum(twice(id)) FROM t").Scan(&twice)
	show("a scalar function", twice, err)
	names := []string{}
	err = func() error {
		r, err := db.Query("SELECT name FROM p ORDER BY name COLLATE backwards")
		if err != nil {
			return err
		}
		defer r.Close()
		for r.Next() {
			var n string
			r.Scan(&n)
			names = append(names, n)
		}
		return r.Err()
	}()
	show("a collation", names, err)

	_, err = db.Exec("DELETE FROM p WHERE name = 'b'")
	if err == nil {
		err = db.QueryRow("SELECT count(*) FROM t").Scan(&count)
	}
	show("a delete cascades", count, err)

	var upserted string
	_, err = db.Exec("INSERT INTO p (id, name) VALUES (1, 'z') ON CONFLICT(id) DO UPDATE SET name = excluded.name || '!'")
	if err == nil {
		err = db.QueryRow("SELECT name FROM p WHERE id = 1").Scan(&upserted)
	}
	show("an upsert", upserted, err)

	var j string
	err = db.QueryRow("SELECT json_group_array(id) FROM t").Scan(&j)
	show("json", j, err)

	var returned []int64
	err = func() error {
		r, err := db.Query("INSERT INTO p (name) VALUES ('r1'), ('r2') RETURNING id")
		if err != nil {
			return err
		}
		defer r.Close()
		for r.Next() {
			var id int64
			r.Scan(&id)
			returned = append(returned, id)
		}
		return r.Err()
	}()
	show("RETURNING", returned, err)

	err = func() error {
		conn, err := db.Conn(ctx)
		if err != nil {
			return err
		}
		defer conn.Close()
		backupPath := path + ".backup"
		os.Remove(backupPath)
		dest, err := sql.Open("sqlite3", backupPath)
		if err != nil {
			return err
		}
		defer dest.Close()
		destConn, err := dest.Conn(ctx)
		if err != nil {
			return err
		}
		defer destConn.Close()
		return destConn.Raw(func(d any) error {
			return conn.Raw(func(s any) error {
				b, err := d.(*sqlite3.SQLiteConn).Backup("main", s.(*sqlite3.SQLiteConn), "main")
				if err != nil {
					return err
				}
				if _, err := b.Step(-1); err != nil {
					return err
				}
				return b.Finish()
			})
		})
	}()
	var copied int64
	if err == nil {
		dest, _ := sql.Open("sqlite3", path+".backup")
		err = dest.QueryRow("SELECT count(*) FROM t").Scan(&copied)
		dest.Close()
	}
	show("a backup", copied, err)
}
