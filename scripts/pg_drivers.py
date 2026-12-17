#!/usr/bin/env python3
"""A real driver and a real ORM against the server's PostgreSQL front.

psycopg 3 (the driver most Python programs use) and SQLAlchemy 2 on top of it
(the ORM, and the reflection Alembic and its autogenerate read) run a short
program each against a server of their own, on a database of their own:

  psycopg     parameters of every common type, in text and in binary, both
              ways; a list for `= ANY(%s)`; a parameter that does not read as
              its type answers an error and the connection goes on; COPY in
              and out through libpq; executemany, a rolled-back transaction,
              a prepared statement.
  SQLAlchemy  create_all and its reflection (tables, columns, keys, indexes,
              unique constraints, enums); a graph of objects inserted and read
              back with their types; selectinload and joinedload; an update, a
              unique violation, a savepoint, a cascade, a GROUP BY, text();
              drop_all.

Each check states what PostgreSQL answers. `--reference` runs the same checks
against a throwaway PostgreSQL cluster made with the installed initdb, as
pg_gaps.py does: every check must pass there too, so a check that asks for
something PostgreSQL does not answer is a broken check, not a gap.

The gate needs psycopg and SQLAlchemy installed for the Python that runs it
(`python -m pip install --user "psycopg[binary]" sqlalchemy`); scripts/ci.py
skips it, and says so, where they are not.

    python scripts/pg_drivers.py              # against bin/miraidb-server
    python scripts/pg_drivers.py --reference  # against PostgreSQL
"""

from __future__ import annotations

import argparse
import datetime
import decimal
import enum
import os
import shutil
import subprocess
import sys
import tempfile
import uuid

from broker_smoke import free_port
from pg_gaps import postgres_bin, wait_for_port

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class Report:
    def __init__(self) -> None:
        self.failures = 0
        self.count = 0

    def check(self, name: str, run, expected) -> None:
        """Runs one check: `expected` is the value, or a predicate on it."""
        self.count += 1
        try:
            got = run()
        except Exception as error:  # noqa: BLE001 -- a failed check is a report line
            self.failures += 1
            print(f"FAIL {name}: {type(error).__name__}: {str(error).splitlines()[0] if str(error) else ''}")
            return
        ok = expected(got) if callable(expected) else got == expected
        if ok:
            print(f"ok   {name}")
        else:
            self.failures += 1
            print(f"FAIL {name}: got {got!r}, want {expected!r}")


def psycopg_checks(report: Report, dsn: str) -> None:
    import psycopg
    from psycopg.types.json import Jsonb

    connection = psycopg.connect(dsn, autocommit=True)

    def run(sql, params=None, **kw):
        return connection.execute(sql, params, **kw).fetchall()

    connection.execute(
        "CREATE TABLE drv (id SERIAL PRIMARY KEY, name TEXT, born TIMESTAMP, day DATE, at TIME,"
        " price NUMERIC(10,2), flag BOOLEAN, data BYTEA, doc JSONB, ref UUID)"
    )
    # A text parameter is the text the client sent: 'null' and 'true' were
    # read as NULL and a boolean.
    for text in ("null", "true", "123", "00123"):
        report.check(f"text {text!r} comes back as itself",
                     lambda text=text: run("INSERT INTO drv (name) VALUES (%s) RETURNING name", (text,))[0][0], text)
    identifier = uuid.UUID("12345678-1234-5678-1234-567812345678")
    values = {
        "born": datetime.datetime(2020, 1, 2, 3, 4, 5, 6),
        "day": datetime.date(2020, 1, 2),
        "at": datetime.time(3, 4, 5),
        "price": decimal.Decimal("1.50"),
        "flag": True,
        "data": b"\x00\x01\xff",
        "doc": {"a": [1, 2]},
        "ref": identifier,
    }
    for column, value in values.items():
        sent = Jsonb(value) if column == "doc" else value
        report.check(f"{column} goes and comes back as {type(value).__name__}",
                     lambda column=column, sent=sent: run(f"INSERT INTO drv (name, {column}) VALUES ('typed', %s) RETURNING {column}", (sent,))[0][0],
                     value)
        report.check(f"{column} sent as text comes back",
                     lambda column=column, sent=sent: run(f"INSERT INTO drv (name, {column}) VALUES ('text', %t) RETURNING {column}", (sent,))[0][0],
                     value)
    report.check("a timestamp read in binary",
                 lambda: run("SELECT born FROM drv WHERE born IS NOT NULL LIMIT 1", binary=True)[0][0], values["born"])
    report.check("a whole row reads with its declared types",
                 lambda: run("SELECT born, day, at, price, doc FROM drv WHERE name = 'typed' AND day IS NOT NULL")[0],
                 (None, values["day"], None, None, None))
    # numeric is exact and keeps its scale (D10); a timestamp with a zone comes
    # back aware, in UTC.
    report.check("numeric(10,2) rounds half away from zero",
                 lambda: run("INSERT INTO drv (name, price) VALUES ('round', %s) RETURNING price", (decimal.Decimal("1.005"),))[0][0],
                 decimal.Decimal("1.01"))
    report.check("a numeric quotient has PostgreSQL's scale",
                 lambda: run("SELECT 7.0 / 2, 0.1 + 0.2")[0], (decimal.Decimal("3.5000000000000000"), decimal.Decimal("0.3")))
    report.check("a timestamptz is the instant in UTC",
                 lambda: run("SELECT '2020-01-02 03:04:05+02'::timestamptz, '2020-01-02 03:04:05+02'::timestamptz = '2020-01-02 01:04:05Z'")[0],
                 (datetime.datetime(2020, 1, 2, 1, 4, 5, tzinfo=datetime.timezone.utc), True))
    # A rollback does not give a SERIAL key or a sequence's value back
    # (DE-113).
    connection.execute("CREATE TABLE drv_serial (id SERIAL PRIMARY KEY, v TEXT)")
    connection.execute("CREATE SEQUENCE drv_seq")

    def after_rollback():
        with connection.transaction(force_rollback=True):
            connection.execute("INSERT INTO drv_serial (v) VALUES ('a')")
            connection.execute("SELECT nextval('drv_seq')")
        answer = run("INSERT INTO drv_serial (v) VALUES ('b') RETURNING id")[0][0], run("SELECT nextval('drv_seq')")[0][0]
        connection.execute("DROP TABLE drv_serial")
        connection.execute("DROP SEQUENCE drv_seq")
        return answer

    report.check("a rollback gives no SERIAL key or nextval back", after_rollback, (2, 2))
    report.check("a list for = ANY(%s)",
                 lambda: run("SELECT count(*) FROM drv WHERE id = ANY(%s)", ([1, 2, 3],))[0][0], 3)
    report.check("a list of text for = ANY(%s)",
                 lambda: run("SELECT count(*) FROM drv WHERE name = ANY(%s)", (["null", "true"],))[0][0], 2)

    def bad_parameter():
        # An int4 parameter that reads as no number: PostgreSQL answers 22P02
        # and the session goes on. The server used to close the connection.
        result = connection.pgconn.exec_params(b"SELECT $1", [b"abc"], [23])
        state = result.error_field(psycopg.pq.DiagnosticField.SQLSTATE)
        return state, run("SELECT 1")[0][0]

    report.check("a parameter that is not its type is an error, not a closed connection", bad_parameter, (b"22P02", 1))

    def copy_in():
        with connection.cursor().copy("COPY drv (name, flag) FROM STDIN") as copy:
            copy.write_row(("copied", True))
            copy.write_row(("copied", None))
        return run("SELECT count(*) FROM drv WHERE name = 'copied'")[0][0]

    report.check("COPY FROM STDIN through libpq", copy_in, 2)

    def copy_in_extended():
        # libpq's PQexecParams sends COPY as Parse, Bind, Describe, Execute and
        # Sync at once, then the rows, then another Sync: the server ignores
        # the first Sync in copy mode, as PostgreSQL does.
        pgconn = connection.pgconn
        started = pgconn.exec_params(b"COPY drv (name) FROM STDIN", [])
        status = started.status
        pgconn.put_copy_data(b"extended\n")
        pgconn.put_copy_end()
        done = pgconn.get_result()
        while pgconn.get_result() is not None:
            pass
        return status == psycopg.pq.ExecStatus.COPY_IN, done.status == psycopg.pq.ExecStatus.COMMAND_OK, run("SELECT count(*) FROM drv WHERE name = 'extended'")[0][0]

    report.check("COPY FROM STDIN through the extended protocol", copy_in_extended, (True, True, 1))

    def copy_out():
        with connection.cursor().copy("COPY (SELECT name, flag FROM drv WHERE name = 'copied' ORDER BY id) TO STDOUT") as copy:
            return list(copy.rows())

    report.check("COPY TO STDOUT, a row per message", copy_out, [("copied", "t"), ("copied", None)])

    def copy_failure():
        try:
            with connection.cursor().copy("COPY drv (id) FROM STDIN") as copy:
                copy.write_row(("not a number",))
        except psycopg.Error:
            pass
        return run("SELECT count(*) FROM drv WHERE name = 'copied'")[0][0]

    report.check("a failed COPY leaves the connection usable", copy_failure, 2)

    def rolled_back():
        with psycopg.connect(dsn) as other:
            other.execute("INSERT INTO drv (name) VALUES ('rolled back')")
            other.rollback()
        return run("SELECT count(*) FROM drv WHERE name = 'rolled back'")[0][0]

    report.check("a rolled-back transaction writes nothing", rolled_back, 0)

    def many():
        cursor = connection.cursor()
        cursor.executemany("INSERT INTO drv (name) VALUES (%s)", [("many",)] * 5)
        return run("SELECT count(*) FROM drv WHERE name = 'many'")[0][0]

    report.check("executemany", many, 5)
    report.check("a prepared statement runs again",
                 lambda: [run("SELECT %s::int + 1", (i,), prepare=True)[0][0] for i in range(4)], [1, 2, 3, 4])

    # What PostgreSQL keeps outside a transaction, and what it gives back at
    # its end or the session's (DE-108).
    def nextval_past_rollback():
        connection.execute("CREATE SEQUENCE drv_seq")
        with psycopg.connect(dsn) as other:
            other.execute("SELECT nextval('drv_seq')")
            other.rollback()
        taken = run("SELECT nextval('drv_seq')")[0][0]
        connection.execute("DROP SEQUENCE drv_seq")
        return taken

    report.check("a rollback does not give a nextval back", nextval_past_rollback, 2)

    def set_local():
        with psycopg.connect(dsn) as other:
            other.execute("SET application_name = 'outer'")
            other.execute("SET LOCAL application_name = 'inner'")
            inside = other.execute("SHOW application_name").fetchone()[0]
            other.commit()
            after = other.execute("SHOW application_name").fetchone()[0]
            other.commit()
            return inside, after

    report.check("SET LOCAL lasts to the end of the transaction", set_local, ("inner", "outer"))

    def advisory_released():
        locker = psycopg.connect(dsn, autocommit=True)
        locker.execute("SELECT pg_advisory_lock(4242)")
        held = run("SELECT pg_try_advisory_lock(4242)")[0][0]
        locker.close()
        # The server lets the lock go once it sees the connection close.
        import time
        free = False
        for _ in range(50):
            if run("SELECT pg_try_advisory_lock(4242)")[0][0]:
                free = True
                break
            time.sleep(0.05)
        run("SELECT pg_advisory_unlock(4242)")
        return held, free

    report.check("a closed connection lets its advisory lock go", advisory_released, (False, True))

    def xact_lock():
        with psycopg.connect(dsn) as other:
            other.execute("SELECT pg_advisory_xact_lock(77)")
            during = run("SELECT pg_try_advisory_lock(77)")[0][0]
            other.commit()
            after = run("SELECT pg_try_advisory_lock(77)")[0][0]
            run("SELECT pg_advisory_unlock(77)")
            return during, after

    report.check("pg_advisory_xact_lock goes with its transaction", xact_lock, (False, True))

    def deallocate(statement):
        connection.execute("PREPARE drv_plan AS SELECT 1")
        connection.execute(statement)
        try:
            connection.execute("EXECUTE drv_plan")
            return "still there"
        except psycopg.Error as error:
            return error.sqlstate

    report.check("DEALLOCATE drops what PREPARE kept", lambda: deallocate("DEALLOCATE drv_plan"), "26000")
    report.check("DEALLOCATE ALL drops what PREPARE kept", lambda: deallocate("DEALLOCATE ALL"), "26000")

    def comment_follows():
        connection.execute("CREATE TABLE drv_c (a INT)")
        connection.execute("COMMENT ON TABLE drv_c IS 'kept'")
        connection.execute("COMMENT ON COLUMN drv_c.a IS 'col'")
        connection.execute("ALTER TABLE drv_c RENAME TO drv_d")
        connection.execute("ALTER TABLE drv_d RENAME COLUMN a TO b")
        moved = run("SELECT obj_description('drv_d'::regclass, 'pg_class'), col_description('drv_d'::regclass, 1)")[0]
        connection.execute("DROP TABLE drv_d")
        connection.execute("CREATE TABLE drv_d (b INT)")
        gone = run("SELECT obj_description('drv_d'::regclass, 'pg_class')")[0][0]
        connection.execute("DROP TABLE drv_d")
        return tuple(moved), gone

    report.check("a comment follows a rename and goes with its table", comment_follows, (("kept", "col"), None))

    def null_order():
        rows = run("SELECT x, row_number() OVER (ORDER BY x), row_number() OVER (ORDER BY x DESC) "
                   "FROM (VALUES (2), (NULL), (1)) AS v(x) ORDER BY x")
        joined = run("SELECT string_agg(coalesce(x::text, 'n'), ',' ORDER BY x), string_agg(coalesce(x::text, 'n'), ',' ORDER BY x DESC) "
                     "FROM (VALUES (2), (NULL), (1)) AS v(x)")[0]
        return [tuple(r) for r in rows], tuple(joined)

    report.check("NULL sorts last in a window's and an aggregate's ORDER BY", null_order,
                 ([(1, 1, 3), (2, 2, 2), (None, 3, 1)], ("1,2,n", "n,2,1")))
    connection.execute("DROP TABLE drv")
    connection.close()


def sqlalchemy_checks(report: Report, url: str) -> None:
    from sqlalchemy import (Boolean, Date, DateTime, Enum, ForeignKey, Integer, JSON, LargeBinary, Numeric, String, Text,
                            create_engine, func, inspect, select, text)
    from sqlalchemy.exc import IntegrityError
    from sqlalchemy.orm import DeclarativeBase, Session, joinedload, mapped_column, relationship, selectinload

    class Kind(enum.Enum):
        a = "a"
        b = "b"

    class Base(DeclarativeBase):
        pass

    # Mapped without annotations: the module's `from __future__ import
    # annotations` turns them into strings this function's names do not reach.
    class User(Base):
        __tablename__ = "users"
        id = mapped_column(Integer, primary_key=True)
        name = mapped_column(String(50), unique=True, nullable=False)
        born = mapped_column(DateTime)
        day = mapped_column(Date)
        balance = mapped_column(Numeric(10, 2))
        active = mapped_column(Boolean, default=True, nullable=False)
        meta = mapped_column(JSON)
        blob = mapped_column(LargeBinary)
        kind = mapped_column(Enum(Kind))
        created = mapped_column(DateTime, server_default=func.now(), nullable=False)
        posts = relationship("Post", back_populates="user", cascade="all, delete-orphan")

    class Post(Base):
        __tablename__ = "posts"
        id = mapped_column(Integer, primary_key=True)
        user_id = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True, nullable=False)
        title = mapped_column(Text, nullable=False)
        user = relationship("User", back_populates="posts")

    engine = create_engine(url)
    report.check("create_all", lambda: Base.metadata.create_all(engine), None)
    report.check("create_all again finds the tables", lambda: Base.metadata.create_all(engine), None)
    report.check("reflected tables", lambda: sorted(inspect(engine).get_table_names()), ["posts", "users"])
    report.check("reflected columns",
                 lambda: [(c["name"], str(c["type"]), c["nullable"]) for c in inspect(engine).get_columns("users")],
                 [("id", "INTEGER", False), ("name", "VARCHAR(50)", False), ("born", "TIMESTAMP", True),
                  ("day", "DATE", True), ("balance", "NUMERIC(10, 2)", True), ("active", "BOOLEAN", False),
                  ("meta", "JSON", True), ("blob", "BYTEA", True), ("kind", "VARCHAR(1)", True),
                  ("created", "TIMESTAMP", False)])
    report.check("reflected primary key",
                 lambda: inspect(engine).get_pk_constraint("users")["constrained_columns"], ["id"])
    report.check("reflected foreign key",
                 lambda: [(f["constrained_columns"], f["referred_table"], f["referred_columns"], f["options"])
                          for f in inspect(engine).get_foreign_keys("posts")],
                 [(["user_id"], "users", ["id"], {"ondelete": "CASCADE"})])
    report.check("reflected index",
                 lambda: [(i["name"], i["unique"], i["column_names"]) for i in inspect(engine).get_indexes("posts")],
                 [("ix_posts_user_id", False, ["user_id"])])
    report.check("reflected unique constraint",
                 lambda: [(u["name"], u["column_names"]) for u in inspect(engine).get_unique_constraints("users")],
                 [("users_name_key", ["name"])])
    report.check("reflected enum",
                 lambda: [(e["name"], e["labels"]) for e in inspect(engine).get_enums()], [("kind", ["a", "b"])])

    def insert_graph():
        with Session(engine) as session:
            user = User(name="ann", born=datetime.datetime(2020, 1, 2, 3, 4, 5), day=datetime.date(2020, 1, 2),
                        balance=decimal.Decimal("12.50"), meta={"x": [1, 2]}, blob=b"\x00\xff", kind=Kind.a)
            user.posts = [Post(title="first"), Post(title="second")]
            session.add(user)
            session.commit()
            return user.id, [post.id for post in user.posts], type(user.created).__name__

    report.check("a graph of objects inserted", insert_graph, (1, [1, 2], "datetime"))

    def bulk():
        with Session(engine) as session:
            session.add_all([User(name=f"user{i}", kind=Kind.b) for i in range(10)])
            session.commit()
            return session.scalar(select(func.count()).select_from(User))

    report.check("many objects in one flush", bulk, 11)

    def read_back():
        with Session(engine) as session:
            user = session.scalars(select(User).where(User.name == "ann")).one()
            return user.born, user.day, user.balance, user.active, user.meta, user.blob, user.kind

    report.check("read back with their types", read_back,
                 (datetime.datetime(2020, 1, 2, 3, 4, 5), datetime.date(2020, 1, 2), decimal.Decimal("12.50"), True,
                  {"x": [1, 2]}, b"\x00\xff", Kind.a))

    def loads(option):
        with Session(engine) as session:
            query = select(User).options(option(User.posts)).order_by(User.id).limit(2)
            return [(user.name, len(user.posts)) for user in session.scalars(query).unique()]

    report.check("selectinload", lambda: loads(selectinload), [("ann", 2), ("user0", 0)])
    report.check("joinedload", lambda: loads(joinedload), [("ann", 2), ("user0", 0)])

    def update():
        with Session(engine) as session:
            user = session.scalars(select(User).where(User.name == "ann")).one()
            user.balance += 1
            user.meta = {"y": 1}
            session.commit()
            session.expire_all()
            again = session.get(User, user.id)
            return again.balance, again.meta

    report.check("an update", update, (decimal.Decimal("13.50"), {"y": 1}))

    def duplicate():
        with Session(engine) as session:
            session.add(User(name="ann"))
            try:
                session.commit()
            except IntegrityError:
                session.rollback()
                return "IntegrityError"
            return "committed"

    report.check("a unique violation is an IntegrityError", duplicate, "IntegrityError")

    def savepoint():
        with Session(engine) as session:
            session.add(User(name="outer"))
            nested = session.begin_nested()
            session.add(User(name="inner"))
            session.flush()
            nested.rollback()
            session.commit()
            return sorted(session.scalars(select(User.name).where(User.name.in_(["outer", "inner"]))))

    report.check("a savepoint rolled back", savepoint, ["outer"])

    def cascade():
        with Session(engine) as session:
            session.delete(session.scalars(select(User).where(User.name == "ann")).one())
            session.commit()
            return session.scalar(select(func.count()).select_from(Post))

    report.check("a delete cascades to the children", cascade, 0)

    def grouped():
        with Session(engine) as session:
            return session.execute(select(User.kind, func.count()).group_by(User.kind).order_by(User.kind)).all()

    report.check("a GROUP BY", grouped, lambda rows: [tuple(r) for r in rows] == [(Kind.b, 10), (None, 1)])

    def raw():
        with Session(engine) as session:
            return session.execute(text("SELECT :x + 1"), {"x": 41}).scalar()

    report.check("text() with a bound parameter", raw, 42)
    report.check("drop_all", lambda: Base.metadata.drop_all(engine), None)
    report.check("nothing left", lambda: inspect(engine).get_table_names() + [e["name"] for e in inspect(engine).get_enums()], [])
    engine.dispose()


def run_all(report: Report, host_port: int, user: str, database: str) -> None:
    psycopg_checks(report, f"host=127.0.0.1 port={host_port} user={user} dbname={database}")
    sqlalchemy_checks(report, f"postgresql+psycopg://{user}@127.0.0.1:{host_port}/{database}")


def against_engine(report: Report, server: str, cli: str) -> None:
    work = tempfile.mkdtemp(prefix="pg_drivers_")
    database = os.path.join(work, "db")
    created = subprocess.run([cli, "create", database], capture_output=True, text=True)
    if created.returncode != 0:
        raise SystemExit(f"pg_drivers: cannot create the database: {created.stderr.strip()}")
    port = free_port()
    process = subprocess.Popen([server, database, f"--port={port}", "--any"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wait_for_port(port)
        run_all(report, port, "probe", "miraidb")
    finally:
        process.kill()
        process.wait()
        shutil.rmtree(work, ignore_errors=True)


def against_reference(report: Report) -> None:
    bin_dir = postgres_bin()
    work = tempfile.mkdtemp(prefix="pg_drivers_ref_")
    data = os.path.join(work, "data")
    port = free_port()
    exe = ".exe" if os.name == "nt" else ""
    subprocess.run([os.path.join(bin_dir, "initdb" + exe), "-D", data, "-U", "probe", "-A", "trust", "-E", "UTF8", "--no-locale"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    pg_ctl = os.path.join(bin_dir, "pg_ctl" + exe)
    subprocess.run([pg_ctl, "-D", data, "-o", f"-p {port} -c listen_addresses=127.0.0.1", "-l", os.path.join(work, "log"), "-w", "start"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wait_for_port(port)
        run_all(report, port, "probe", "postgres")
    finally:
        subprocess.run([pg_ctl, "-D", data, "-m", "immediate", "-w", "stop"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        shutil.rmtree(work, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--server", default=os.path.join(ROOT, "bin", "miraidb-server.exe" if os.name == "nt" else "miraidb-server"))
    parser.add_argument("--cli", default=os.path.join(ROOT, "bin", "miraidb.exe" if os.name == "nt" else "miraidb"))
    parser.add_argument("--reference", action="store_true", help="run the checks against PostgreSQL")
    args = parser.parse_args()
    try:
        import psycopg  # noqa: F401
        import sqlalchemy  # noqa: F401
    except ImportError as missing:
        print(f"pg_drivers: {missing.name} is not installed: python -m pip install --user \"psycopg[binary]\" sqlalchemy")
        return 2
    report = Report()
    if args.reference:
        against_reference(report)
    else:
        against_engine(report, args.server, args.cli)
    print(f"{'reference' if args.reference else 'engine'}: {report.count - report.failures}/{report.count} checks pass")
    return 1 if report.failures else 0


if __name__ == "__main__":
    sys.exit(main())
