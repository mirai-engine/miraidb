// better-sqlite3 built against sqlite3.dll, Drizzle ORM and Prisma Client on
// it, on whichever sqlite3.dll sits next to the addon. The gate
// (scripts/sqlite_drivers.py) runs it on the facade and on SQLite and compares
// what each check prints, one `name<TAB>answer` line per check.

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import Database from "better-sqlite3";
import { drizzle } from "drizzle-orm/better-sqlite3";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import { sqliteTable, integer, text, real, blob, index, uniqueIndex } from "drizzle-orm/sqlite-core";
import { eq, gt, and, sql, desc, count, sum, inArray } from "drizzle-orm";

const here = path.dirname(fileURLToPath(import.meta.url));
const file = process.argv[2];

function plain(value) {
  return JSON.stringify(value, (_key, v) => {
    if (typeof v === "bigint") return `${v}n`;
    if (v && v.type === "Buffer" && Array.isArray(v.data)) return `buffer:${Buffer.from(v.data).toString("hex")}`;
    if (v instanceof Uint8Array) return `buffer:${Buffer.from(v).toString("hex")}`;
    return v;
  });
}

async function show(name, run) {
  let answer;
  try {
    answer = plain(await run());
  } catch (error) {
    answer = `error ${error.code ?? error.name} ${String(error.message).split("\n").pop()}`;
  }
  process.stdout.write(`${name}\t${String(answer).replace(/\r?\n/g, " ")}\n`);
}

const db = new Database(file);
await show("source_id", () => db.prepare("SELECT sqlite_source_id() AS s").get().s);
await show("version", () => db.prepare("SELECT sqlite_version() AS v").get().v);
await show("create", () => db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, score REAL, data BLOB, note TEXT, big INTEGER)"));
await show("insert with each type", () => {
  const insert = db.prepare("INSERT INTO t (name, score, data, note, big) VALUES (@name, @score, @data, @note, @big)");
  return [0, 1, 2, 3].map((i) => {
    const info = insert.run({ name: `row${i}`, score: i * 1.5, data: Buffer.from([i, 0, 255]), note: i % 2 ? null : `n${i}`, big: 9007199254740993n + BigInt(i) });
    return [info.changes, Number(info.lastInsertRowid)];
  });
});
await show("read back with types", () => db.prepare("SELECT id, name, score, data, note, big, typeof(big) AS k FROM t ORDER BY id").safeIntegers().all());
await show("column descriptions", () => db.prepare("SELECT id, name AS label, score * 2, note FROM t").columns().map((c) => [c.name, c.column, c.table, c.type]));
await show("pluck and raw", () => [db.prepare("SELECT name FROM t ORDER BY id").pluck().all(), db.prepare("SELECT id, note FROM t WHERE id < 3").raw().all()]);
await show("a unique violation", () => db.prepare("INSERT INTO t (name) VALUES ('row1')").run());
await show("a NOT NULL violation", () => db.prepare("INSERT INTO t (name) VALUES (NULL)").run());
await show("a syntax error", () => db.prepare("SELEC 1"));
await show("a transaction that throws rolls back", () => {
  const wipe = db.transaction(() => {
    db.prepare("DELETE FROM t").run();
    throw new Error("undo");
  });
  try { wipe(); } catch { /* the rollback is the point */ }
  return db.prepare("SELECT count(*) AS n FROM t").get().n;
});
await show("a nested transaction is a savepoint", () => {
  const outer = db.transaction(() => {
    db.prepare("UPDATE t SET note = 'kept' WHERE id = 1").run();
    try {
      db.transaction(() => {
        db.prepare("UPDATE t SET note = 'gone' WHERE id = 2").run();
        throw new Error("inner");
      })();
    } catch { /* the inner one only */ }
  });
  outer();
  return db.prepare("SELECT note FROM t ORDER BY id").pluck().all();
});
await show("a function and an aggregate", () => {
  db.function("twice", { deterministic: true }, (x) => x * 2);
  db.aggregate("joined", { start: "", step: (acc, s) => acc + s });
  return db.prepare("SELECT sum(twice(id)) AS s, joined(name) AS j FROM (SELECT * FROM t ORDER BY id)").get();
});
await show("iterate", () => [...db.prepare("SELECT id FROM t WHERE id > ? ORDER BY id").iterate(1)].map((r) => r.id));
await show("pragmas", () => [db.pragma("foreign_keys", { simple: true }), db.pragma("table_info(t)").map((c) => [c.name, c.type, c.notnull, c.pk])]);
await show("a backup", async () => {
  const copy = `${file}.backup`;
  fs.rmSync(copy, { force: true });
  await db.backup(copy);
  const other = new Database(copy, { readonly: true });
  const row = other.prepare("SELECT count(*) AS n, sum(id) AS s FROM t").get();
  other.close();
  return row;
});
db.close();

// --- Drizzle ------------------------------------------------------------------
const authors = sqliteTable("authors", {
  id: integer("id").primaryKey({ autoIncrement: true }),
  name: text("name").notNull(),
  active: integer("active", { mode: "boolean" }).notNull().default(true),
  meta: text("meta", { mode: "json" }),
  added: integer("added", { mode: "timestamp" }),
}, (t) => [uniqueIndex("authors_name").on(t.name)]);
const books = sqliteTable("books", {
  id: integer("id").primaryKey({ autoIncrement: true }),
  authorId: integer("author_id").notNull().references(() => authors.id, { onDelete: "cascade" }),
  title: text("title").notNull(),
  pages: integer("pages").notNull(),
  price: real("price"),
  cover: blob("cover", { mode: "buffer" }),
}, (t) => [index("books_pages").on(t.pages)]);

const drizzleFile = `${file}.drizzle`;
fs.rmSync(drizzleFile, { force: true });
const raw = new Database(drizzleFile);
raw.pragma("foreign_keys = ON");
const orm = drizzle(raw);
await show("drizzle migrate", () => {
  migrate(orm, { migrationsFolder: path.join(here, "drizzle") });
  return raw.prepare("SELECT type, name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name").all();
});
await show("drizzle insert returning", () => {
  const made = orm.insert(authors).values([
    { name: "ann", meta: { tags: ["a"] }, added: new Date(Date.UTC(2024, 0, 2)) },
    { name: "bob", active: false },
  ]).returning({ id: authors.id, name: authors.name }).all();
  orm.insert(books).values([
    { authorId: made[0].id, title: "one", pages: 100, price: 9.5, cover: Buffer.from([1, 2]) },
    { authorId: made[0].id, title: "two", pages: 250, price: 20 },
    { authorId: made[1].id, title: "three", pages: 50 },
  ]).run();
  return made;
});
await show("drizzle select with a join", () => orm.select({ author: authors.name, title: books.title, pages: books.pages })
  .from(books).innerJoin(authors, eq(books.authorId, authors.id)).where(gt(books.pages, 60)).orderBy(desc(books.pages)).all());
await show("drizzle types back", () => orm.select().from(authors).orderBy(authors.id).all().map((a) => [a.name, a.active, a.meta, a.added?.toISOString() ?? null]));
await show("drizzle group by", () => orm.select({ authorId: books.authorId, n: count(), pages: sum(books.pages) }).from(books).groupBy(books.authorId).orderBy(books.authorId).all());
await show("drizzle update and delete", () => {
  const changed = orm.update(books).set({ pages: sql`${books.pages} + 1` }).where(and(eq(books.authorId, 1), inArray(books.title, ["one", "two"]))).run().changes;
  const gone = orm.delete(authors).where(eq(authors.name, "bob")).run().changes;
  return [changed, gone, orm.select({ n: count() }).from(books).get()];
});
await show("drizzle a unique violation", () => orm.insert(authors).values({ name: "ann" }).run());
await show("drizzle a transaction rolled back", () => {
  try {
    orm.transaction((tx) => {
      tx.delete(books).run();
      tx.rollback();
    });
  } catch { /* rollback throws */ }
  return orm.select({ n: count() }).from(books).get();
});
await show("drizzle upsert", () => {
  orm.insert(authors).values({ id: 1, name: "ann" }).onConflictDoUpdate({ target: authors.id, set: { name: sql`excluded.name || '!'` } }).run();
  return orm.select({ name: authors.name }).from(authors).all();
});
raw.close();

// --- Prisma -------------------------------------------------------------------
const prismaFile = `${file}.prisma`;
fs.rmSync(prismaFile, { force: true });
{
  const setup = new Database(prismaFile);
  setup.exec(fs.readFileSync(path.join(here, "prisma", "schema.sql"), "utf8"));
  setup.close();
}
const { PrismaClient } = await import(new URL("./generated/client.ts", import.meta.url));
const { PrismaBetterSqlite3 } = await import("@prisma/adapter-better-sqlite3");
const prisma = new PrismaClient({ adapter: new PrismaBetterSqlite3({ url: `file:${prismaFile}` }) });
await show("prisma create with a relation", async () => {
  const ann = await prisma.author.create({
    data: { name: "ann", born: new Date(Date.UTC(1970, 0, 2)), rating: 4.5, books: { create: [
      { title: "one", pages: 100, price: "9.50", data: { tags: ["x"] }, cover: Buffer.from([7, 8]), createdAt: new Date(Date.UTC(2024, 0, 1)) },
      { title: "two", pages: 250, price: "20", createdAt: new Date(Date.UTC(2024, 0, 2)) },
    ] } },
    include: { books: { orderBy: { id: "asc" } } },
  });
  await prisma.author.create({ data: { name: "bob", active: false, books: { create: [{ title: "three", pages: 50, price: "1.25", createdAt: new Date(Date.UTC(2024, 0, 3)) }] } } });
  return [ann.id, ann.born.toISOString(), ann.books.map((b) => [b.title, b.pages, b.price.toString(), b.data, b.cover ? Buffer.from(b.cover).toString("hex") : null])];
});
await show("prisma findMany with filters", () => prisma.book.findMany({
  where: { pages: { gt: 60 }, author: { active: true } }, orderBy: { pages: "desc" }, select: { title: true, author: { select: { name: true } } },
}));
await show("prisma aggregate and groupBy", async () => [
  await prisma.book.aggregate({ _count: true, _sum: { pages: true }, _avg: { pages: true }, _max: { price: true } }),
  await prisma.book.groupBy({ by: ["authorId"], _count: { _all: true }, orderBy: { authorId: "asc" } }),
].map((x) => JSON.parse(JSON.stringify(x))));
await show("prisma update and upsert", async () => {
  await prisma.book.updateMany({ where: { authorId: 1 }, data: { pages: { increment: 1 } } });
  const up = await prisma.author.upsert({ where: { name: "cy" }, create: { name: "cy" }, update: { rating: 1 } });
  return [up.name, (await prisma.book.findMany({ orderBy: { id: "asc" }, select: { pages: true } })).map((b) => b.pages)];
});
await show("prisma a unique violation", async () => {
  try {
    await prisma.author.create({ data: { name: "ann" } });
    return "no error";
  } catch (error) {
    return error.code ?? error.name;
  }
});
await show("prisma an interactive transaction rolled back", async () => {
  try {
    await prisma.$transaction(async (tx) => {
      await tx.book.deleteMany({});
      throw new Error("undo");
    });
  } catch { /* the rollback is the point */ }
  return prisma.book.count();
});
await show("prisma delete cascades", async () => {
  await prisma.author.delete({ where: { name: "bob" } });
  return prisma.book.count();
});
await show("prisma raw query", async () => JSON.parse(plain(await prisma.$queryRaw`SELECT name, count(b.id) AS n FROM Author a LEFT JOIN Book b ON b.authorId = a.id GROUP BY a.id ORDER BY a.id`)));
await prisma.$disconnect();
