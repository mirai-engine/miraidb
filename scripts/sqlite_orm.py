#!/usr/bin/env python3
"""SQLAlchemy on the SQLite facade, against SQLite.

The same SQLAlchemy 2 program runs twice on a database file of its own:
through Python's sqlite3 module linked against the facade, and linked against
SQLite's library of the release the facade answers as (staged as
python_sqlite3.py stages a library). Every check must give the same answer
both ways, and none may fail on SQLite: a check SQLite cannot answer is a
broken check, not a gap.

  schema      create_all, twice; the reflection Alembic's autogenerate reads
              (tables, columns and their types, keys, foreign keys with their
              actions, indexes, unique constraints), again after a reopen.
  objects     a graph inserted and read back with its types (dates, numbers,
              JSON, bytes, booleans, an enum); many objects in one flush;
              selectinload, joinedload and a many-to-many joinedload (a group
              of joins after a LEFT OUTER JOIN); an update; a unique
              violation; a savepoint; a cascade through the foreign key.
  statements  a GROUP BY, text() with a parameter, ON CONFLICT DO UPDATE and
              DO NOTHING, a window function, a CTE, and the copy-and-move an
              Alembic batch migration runs on SQLite (create, copy, drop,
              rename).

The gate needs SQLAlchemy for the Python that runs it; scripts/ci.py skips it,
and says so, where it is missing.

    python scripts/sqlite_orm.py [path/to/sqlite3_miraidb.dll]
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def checks(path: str) -> list[tuple[str, str]]:
    """Runs the program on the database at `path` and answers each check's
    name and the repr of what it gave (or of the error it raised)."""
    import datetime
    import decimal
    import enum

    from sqlalchemy import (Boolean, Column, Date, DateTime, Enum, ForeignKey, Integer, JSON, LargeBinary, Numeric,
                            String, Table, Text, create_engine, event, func, inspect, select, text)
    from sqlalchemy.dialects.sqlite import insert as sqlite_insert
    from sqlalchemy.exc import IntegrityError
    from sqlalchemy.orm import DeclarativeBase, Session, joinedload, mapped_column, relationship, selectinload

    out: list[tuple[str, str]] = []

    def check(name, run):
        try:
            value = run()
        except Exception as error:  # noqa: BLE001 -- the error is the answer
            value = f"{type(error).__name__}"
        out.append((name, repr(value)))

    class Kind(enum.Enum):
        a = "a"
        b = "b"

    class Base(DeclarativeBase):
        pass

    post_tags = Table(
        "post_tags", Base.metadata,
        Column("post_id", ForeignKey("posts.id", ondelete="CASCADE"), primary_key=True),
        Column("tag_id", ForeignKey("tags.id"), primary_key=True),
    )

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
        posts = relationship("Post", back_populates="user", cascade="all, delete-orphan", order_by="Post.id")

    class Post(Base):
        __tablename__ = "posts"
        id = mapped_column(Integer, primary_key=True)
        user_id = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True, nullable=False)
        title = mapped_column(Text, nullable=False)
        user = relationship("User", back_populates="posts")
        tags = relationship("Tag", secondary=post_tags, order_by="Tag.id")

    class Tag(Base):
        __tablename__ = "tags"
        id = mapped_column(Integer, primary_key=True)
        label = mapped_column(String(20), nullable=False)

    def make_engine():
        engine = create_engine(f"sqlite:///{path}")

        @event.listens_for(engine, "connect")
        def keys_on(connection, _record):
            connection.execute("PRAGMA foreign_keys = ON")

        return engine

    engine = make_engine()

    def reflection(engine):
        found = inspect(engine)
        return {
            "tables": sorted(found.get_table_names()),
            "columns": [(c["name"], str(c["type"]), c["nullable"], c.get("default")) for c in found.get_columns("users")],
            "pk": found.get_pk_constraint("post_tags")["constrained_columns"],
            "fks": sorted((f["constrained_columns"], f["referred_table"], f["referred_columns"], f["options"])
                          for f in found.get_foreign_keys("post_tags")),
            "posts_fk": [(f["constrained_columns"], f["referred_table"], f["options"]) for f in found.get_foreign_keys("posts")],
            "indexes": [(i["name"], i["unique"], i["column_names"]) for i in found.get_indexes("posts")],
            "uniques": [u["column_names"] for u in found.get_unique_constraints("users")],
        }

    check("create_all", lambda: Base.metadata.create_all(engine))
    check("create_all again finds the tables", lambda: Base.metadata.create_all(engine))
    check("reflection", lambda: reflection(engine))

    def insert_graph():
        with Session(engine) as session:
            red, blue = Tag(label="red"), Tag(label="blue")
            user = User(name="ann", born=datetime.datetime(2020, 1, 2, 3, 4, 5), day=datetime.date(2020, 1, 2),
                        balance=decimal.Decimal("12.50"), meta={"x": [1, 2]}, blob=b"\x00\xff", kind=Kind.a)
            user.posts = [Post(title="first", tags=[red, blue]), Post(title="second", tags=[blue])]
            session.add(user)
            session.commit()
            return user.id, [p.id for p in user.posts], type(user.created).__name__

    check("a graph of objects inserted", insert_graph)

    def bulk():
        with Session(engine) as session:
            session.add_all([User(name=f"user{i}", kind=Kind.b if i % 2 else None) for i in range(10)])
            session.commit()
            return [u.id for u in session.scalars(select(User).order_by(User.id))]

    check("many objects in one flush", bulk)

    def read_back():
        with Session(engine) as session:
            user = session.scalars(select(User).where(User.name == "ann")).one()
            return (user.born, user.day, user.balance, user.active, user.meta, user.blob, user.kind)

    check("read back with their types", read_back)

    def loads(option):
        with Session(engine) as session:
            users = session.scalars(select(User).options(option(User.posts)).order_by(User.id).limit(2)).unique().all()
            return [(u.name, [p.title for p in u.posts]) for u in users]

    check("selectinload", lambda: loads(selectinload))
    check("joinedload", lambda: loads(joinedload))

    def many_to_many():
        with Session(engine) as session:
            posts = session.scalars(select(Post).options(joinedload(Post.tags)).order_by(Post.id)).unique().all()
            return [(p.title, [t.label for t in p.tags]) for p in posts]

    check("a many-to-many joinedload", many_to_many)

    def update():
        with Session(engine) as session:
            user = session.scalars(select(User).where(User.name == "ann")).one()
            user.balance += decimal.Decimal("1.00")
            user.meta = {"y": 1}
            session.commit()
            return session.scalars(select(User.balance).where(User.name == "ann")).one(), user.meta

    check("an update", update)

    def duplicate():
        with Session(engine) as session:
            session.add(User(name="ann"))
            try:
                session.commit()
            except IntegrityError:
                session.rollback()
                return "IntegrityError"
            return "no error"

    check("a unique violation is an IntegrityError", duplicate)

    def savepoint():
        with Session(engine) as session:
            session.add(User(name="outer"))
            nested = session.begin_nested()
            session.add(User(name="inner"))
            nested.rollback()
            session.commit()
            return sorted(session.scalars(select(User.name).where(User.name.in_(["outer", "inner"]))))

    check("a savepoint rolled back", savepoint)

    def cascade():
        with Session(engine) as session:
            session.execute(text("DELETE FROM users WHERE name = 'ann'"))
            session.commit()
            return (session.scalar(select(func.count()).select_from(Post)),
                    session.scalar(select(func.count()).select_from(post_tags)))

    check("a delete cascades through the foreign key", cascade)

    def grouped():
        with engine.connect() as connection:
            rows = connection.execute(select(User.kind, func.count()).group_by(User.kind).order_by(User.kind)).all()
            return [tuple(r) for r in rows]

    check("a GROUP BY", grouped)

    def raw():
        with engine.connect() as connection:
            return connection.execute(text("SELECT :x + 1"), {"x": 41}).scalar()

    check("text() with a bound parameter", raw)

    def upsert():
        with engine.begin() as connection:
            statement = sqlite_insert(Tag).values(id=1, label="again")
            connection.execute(statement.on_conflict_do_update(index_elements=[Tag.id], set_={"label": statement.excluded.label}))
            connection.execute(sqlite_insert(Tag).values(id=2, label="ignored").on_conflict_do_nothing())
            return [tuple(r) for r in connection.execute(select(Tag.id, Tag.label).order_by(Tag.id))]

    check("ON CONFLICT DO UPDATE and DO NOTHING", upsert)

    def window():
        with engine.connect() as connection:
            ranked = select(User.name, func.row_number().over(order_by=User.name.desc()).label("r")).where(User.name.like("user%"))
            return [tuple(r) for r in connection.execute(ranked.order_by(User.name).limit(3))]

    check("a window function", window)

    def cte():
        with engine.connect() as connection:
            numbered = select(User.id.label("id")).where(User.kind == Kind.b).cte("odd")
            return connection.execute(select(func.count()).select_from(numbered)).scalar()

    check("a CTE", cte)

    def batch_migration():
        # What Alembic's batch mode runs on SQLite to change a column: a new
        # table, the rows copied, the old one dropped, the new one renamed.
        with engine.begin() as connection:
            connection.execute(text("CREATE TABLE _alembic_tmp_tags (id INTEGER NOT NULL, label VARCHAR(40) NOT NULL, note TEXT, PRIMARY KEY (id))"))
            connection.execute(text("INSERT INTO _alembic_tmp_tags (id, label) SELECT tags.id, tags.label FROM tags"))
            connection.execute(text("PRAGMA foreign_keys = OFF"))
            connection.execute(text("DROP TABLE tags"))
            connection.execute(text("ALTER TABLE _alembic_tmp_tags RENAME TO tags"))
            connection.execute(text("PRAGMA foreign_keys = ON"))
        found = inspect(make_engine())
        with engine.connect() as connection:
            rows = [tuple(r) for r in connection.execute(text("SELECT id, label, note FROM tags ORDER BY id"))]
        return [(c["name"], str(c["type"])) for c in found.get_columns("tags")], rows

    check("a batch migration's copy and rename", batch_migration)
    engine.dispose()
    check("reflection after a reopen", lambda: reflection(make_engine()))

    def drop_all():
        engine = make_engine()
        Base.metadata.drop_all(engine)
        left = inspect(engine).get_table_names()
        engine.dispose()
        return left

    check("drop_all", drop_all)
    return out


def run_staged(directory: str, database: str, module: str = "sqlite_orm") -> tuple[list[tuple[str, str]], str, str]:
    """Runs `module`'s checks in a Python that loads the sqlite3 staged in
    `directory`; answers them, the library's source id and what went wrong."""
    env = dict(os.environ)
    env["PYTHONPATH"] = directory + os.pathsep + os.path.join(ROOT, "scripts") + os.pathsep + env.get("PYTHONPATH", "")
    if os.name != "nt":
        env["LD_LIBRARY_PATH"] = directory + os.pathsep + env.get("LD_LIBRARY_PATH", "")
    code = (
        f"import json, sqlite3, {module};"
        "source = sqlite3.connect(':memory:').execute('SELECT sqlite_source_id()').fetchone()[0];"
        f"print(json.dumps({{'source': source, 'checks': {module}.checks({database!r})}}))"
    )
    try:
        done = subprocess.run([sys.executable, "-c", code], cwd=directory, env=env, capture_output=True, text=True,
                              encoding="utf-8", errors="replace", timeout=300)
    except subprocess.TimeoutExpired:
        return [], "", "timed out"
    if done.returncode != 0:
        return [], "", f"exited with {done.returncode}: {done.stderr[-400:]}"
    answer = json.loads(done.stdout.strip().splitlines()[-1])
    return [tuple(c) for c in answer["checks"]], answer["source"], ""


def compare(module: str, gate: str, facade: str, expected_errors: tuple[str, ...] = ("IntegrityError",)) -> int:
    """Runs `module`'s checks through SQLite and through the facade and
    prints each; a check that differs, or that SQLite itself fails (other than
    with one of `expected_errors`), fails the gate named `gate`."""
    from python_sqlite3 import reference_library, stage

    if not os.path.exists(facade):
        print(f"{gate}: no facade at {facade}")
        return 1
    reference = reference_library()
    results = {}
    with tempfile.TemporaryDirectory() as work:
        for label, library in (("sqlite", reference), ("facade", os.path.abspath(facade))):
            directory = os.path.join(work, label)
            os.makedirs(directory)
            stage(library, directory)
            checks_run, source, problem = run_staged(directory, os.path.join(directory, "orm.db"), module)
            if problem:
                print(f"{gate}: the {label} run failed: {problem}")
                return 1
            results[label] = (checks_run, source)
    sqlite_checks, sqlite_source = results["sqlite"]
    facade_checks, facade_source = results["facade"]
    if sqlite_source == facade_source:
        print(f"{gate}: both runs loaded the same library ({sqlite_source})")
        return 1
    failures = 0
    answers = dict(facade_checks)
    for name, expected in sqlite_checks:
        got = answers.get(name, "<not run>")
        if "Error" in expected and expected.strip("'") not in expected_errors:
            print(f"FAIL {name}: SQLite itself answered {expected}")
            failures += 1
        elif got != expected:
            print(f"FAIL {name}: facade {got}, SQLite {expected}")
            failures += 1
        else:
            print(f"ok   {name}")
    print(f"{gate}: {len(sqlite_checks) - failures}/{len(sqlite_checks)} checks answer as SQLite does")
    return 1 if failures else 0


def main() -> int:
    facade = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "bin", "sqlite3_miraidb.dll")
    return compare("sqlite_orm", "sqlite orm", facade)


if __name__ == "__main__":
    sys.exit(main())
