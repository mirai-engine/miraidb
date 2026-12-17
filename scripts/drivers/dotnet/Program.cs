// Microsoft.Data.Sqlite and Entity Framework Core on whichever sqlite3.dll
// sits next to the program. The gate (scripts/sqlite_drivers.py) runs it on
// the facade and on SQLite and compares what each check prints, one
// `name<TAB>answer` line per check.

using System.Text.Json;
using Microsoft.Data.Sqlite;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Diagnostics;
using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Migrations;

static class Program
{
    static void Show(string name, Func<object> run)
    {
        string answer;
        try
        {
            answer = JsonSerializer.Serialize(run());
        }
        catch (SqliteException e)
        {
            answer = $"error {e.SqliteErrorCode} {e.SqliteExtendedErrorCode} {e.Message}";
        }
        catch (Exception e)
        {
            var inner = e.InnerException as SqliteException;
            answer = inner != null
                ? $"error {e.GetType().Name} {inner.SqliteErrorCode} {inner.SqliteExtendedErrorCode} {inner.Message}"
                : $"error {e.GetType().Name} {e.Message}";
        }
        Console.WriteLine($"{name}\t{answer.Replace("\n", " ").Replace("\r", "")}");
    }

    static List<object[]> Rows(SqliteConnection conn, string sql)
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = sql;
        using var reader = cmd.ExecuteReader();
        var rows = new List<object[]>();
        while (reader.Read())
        {
            var row = new object[reader.FieldCount];
            reader.GetValues(row);
            rows.Add(row.Select(v => v is DBNull ? null : v is byte[] b ? Convert.ToHexString(b) : v).ToArray());
        }
        return rows;
    }

    static void Main(string[] args)
    {
        SQLitePCL.raw.SetProvider(new SQLitePCL.SQLite3Provider_sqlite3());
        var path = args[0];
        var cs = new SqliteConnectionStringBuilder { DataSource = path, Pooling = false }.ToString();
        using (var conn = new SqliteConnection(cs))
        {
            conn.Open();
            Show("source_id", () => Rows(conn, "SELECT sqlite_source_id()")[0][0]);
            Show("version", () => conn.ServerVersion);
            Show("create", () =>
            {
                using var cmd = conn.CreateCommand();
                cmd.CommandText = "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, score REAL, data BLOB, note TEXT, at TEXT)";
                return cmd.ExecuteNonQuery();
            });
            Show("insert with parameters", () =>
            {
                var ids = new List<long>();
                using var tx = conn.BeginTransaction();
                using var cmd = conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT INTO t (name, score, data, note, at) VALUES ($name, $score, $data, $note, $at); SELECT last_insert_rowid()";
                var name = cmd.Parameters.Add("$name", SqliteType.Text);
                var score = cmd.Parameters.Add("$score", SqliteType.Real);
                var data = cmd.Parameters.Add("$data", SqliteType.Blob);
                var note = cmd.Parameters.Add("$note", SqliteType.Text);
                var at = cmd.Parameters.Add("$at", SqliteType.Text);
                for (var i = 0; i < 4; i++)
                {
                    name.Value = $"row{i}";
                    score.Value = i * 1.5;
                    data.Value = new byte[] { (byte)i, 0, 255 };
                    note.Value = i % 2 == 0 ? $"n{i}" : DBNull.Value;
                    at.Value = new DateTime(2024, 1, 2, 3, 4, 5).AddDays(i);
                    ids.Add((long)cmd.ExecuteScalar());
                }
                tx.Commit();
                return ids;
            });
            Show("read back with types", () => Rows(conn, "SELECT id, name, score, data, note, at, typeof(score) FROM t ORDER BY id"));
            Show("column names and types", () =>
            {
                using var cmd = conn.CreateCommand();
                cmd.CommandText = "SELECT id, name AS label, score * 2, note FROM t";
                using var reader = cmd.ExecuteReader();
                return Enumerable.Range(0, reader.FieldCount).Select(i => $"{reader.GetName(i)}:{reader.GetDataTypeName(i)}").ToList();
            });
            Show("a unique violation", () => { using var cmd = conn.CreateCommand(); cmd.CommandText = "INSERT INTO t (name) VALUES ('row1')"; return cmd.ExecuteNonQuery(); });
            Show("a NOT NULL violation", () => { using var cmd = conn.CreateCommand(); cmd.CommandText = "INSERT INTO t (name) VALUES (NULL)"; return cmd.ExecuteNonQuery(); });
            Show("a syntax error", () => { using var cmd = conn.CreateCommand(); cmd.CommandText = "SELEC 1"; return cmd.ExecuteNonQuery(); });
            Show("a function and an aggregate", () =>
            {
                conn.CreateFunction("twice", (long x) => x * 2, isDeterministic: true);
                conn.CreateAggregate("joined", "", (string acc, string s) => acc + s, acc => acc);
                return Rows(conn, "SELECT sum(twice(id)), joined(name) FROM (SELECT * FROM t ORDER BY id)");
            });
            Show("a collation", () =>
            {
                conn.CreateCollation("backwards", (a, b) => string.CompareOrdinal(b, a));
                return Rows(conn, "SELECT name FROM t ORDER BY name COLLATE backwards");
            });
            Show("a savepoint", () =>
            {
                using var tx = conn.BeginTransaction();
                using var cmd = conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE t SET note = 'kept' WHERE id = 1";
                cmd.ExecuteNonQuery();
                tx.Save("s");
                cmd.CommandText = "UPDATE t SET note = 'gone' WHERE id = 2";
                cmd.ExecuteNonQuery();
                tx.Rollback("s");
                tx.Commit();
                return Rows(conn, "SELECT note FROM t ORDER BY id");
            });
            Show("a blob stream", () =>
            {
                using var stream = new SqliteBlob(conn, "t", "data", 1);
                stream.Write(new byte[] { 9, 8 }, 0, 2);
                stream.Position = 0;
                var buffer = new byte[stream.Length];
                stream.ReadExactly(buffer);
                return Convert.ToHexString(buffer);
            });
            Show("a backup", () =>
            {
                var copyPath = path + ".backup";
                if (File.Exists(copyPath)) File.Delete(copyPath);
                using var copy = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = copyPath, Pooling = false }.ToString());
                copy.Open();
                conn.BackupDatabase(copy);
                return Rows(copy, "SELECT count(*), sum(id) FROM t");
            });
            Show("json", () => Rows(conn, "SELECT json_group_array(json_object('id', id, 'n', note)) FROM t"));
        }

        var options = new DbContextOptionsBuilder<Shop>()
            .UseSqlite(new SqliteConnectionStringBuilder { DataSource = path + ".ef", Pooling = false }.ToString())
            .ConfigureWarnings(w => w.Ignore(RelationalEventId.PendingModelChangesWarning))
            .Options;
        if (File.Exists(path + ".ef")) File.Delete(path + ".ef");
        using (var db = new Shop(options))
        {
            Show("ef migrate", () => { db.Database.Migrate(); return db.Database.GetAppliedMigrations().ToList(); });
            db.Database.OpenConnection();
            Show("ef the migrated schema", () =>
            {
                var conn = (SqliteConnection)db.Database.GetDbConnection();
                return Rows(conn, "SELECT m.name, p.name, p.type, p.\"notnull\", p.pk FROM sqlite_master m JOIN pragma_table_info(m.name) p WHERE m.type = 'table' AND m.name NOT LIKE '\\_\\_%' ESCAPE '\\' ORDER BY m.name, p.cid")
                    .Concat(Rows(conn, "SELECT name, tbl_name FROM sqlite_master WHERE type = 'index' ORDER BY name")).ToList();
            });
            Show("ef inserts a graph", () =>
            {
                var blog = new Blog { Title = "first", Rating = 4, Posts = { new Post { Body = "a", Words = 3 }, new Post { Body = "b", Words = 7 } } };
                db.Blogs.Add(blog);
                db.Blogs.Add(new Blog { Title = "second", Rating = 2, Posts = { new Post { Body = "c", Words = 1 } } });
                db.SaveChanges();
                return new { blog.Id, Posts = blog.Posts.Select(p => p.Id).ToList() };
            });
            Show("ef include", () => db.Blogs.Include(b => b.Posts).OrderBy(b => b.Id).AsNoTracking()
                .Select(b => new { b.Title, Bodies = b.Posts.OrderBy(p => p.Id).Select(p => p.Body).ToList() }).ToList());
            Show("ef group by", () => db.Posts.GroupBy(p => p.BlogId).Select(g => new { g.Key, Count = g.Count(), Words = g.Sum(p => p.Words) }).OrderBy(x => x.Key).ToList());
            Show("ef string functions", () => db.Blogs.Where(b => b.Title.ToUpper().StartsWith("FI") || b.Title.Contains("eco")).Select(b => b.Title.Substring(1, 3) + b.Title.Length).ToList());
            Show("ef paging", () => db.Posts.OrderByDescending(p => p.Words).Skip(1).Take(2).Select(p => p.Body).ToList());
            Show("ef subquery", () => db.Blogs.Where(b => b.Posts.Any(p => p.Words > 5)).Select(b => b.Title).ToList());
            Show("ef ExecuteUpdate", () => db.Posts.Where(p => p.Words < 5).ExecuteUpdate(s => s.SetProperty(p => p.Words, p => p.Words + 10)));
            Show("ef a transaction rolled back", () =>
            {
                using (var tx = db.Database.BeginTransaction())
                {
                    db.Posts.ExecuteDelete();
                    tx.Rollback();
                }
                return db.Posts.Count();
            });
            Show("ef a unique violation", () =>
            {
                db.ChangeTracker.Clear();
                db.Blogs.Add(new Blog { Title = "first", Rating = 1 });
                return db.SaveChanges();
            });
            Show("ef ExecuteDelete cascades", () =>
            {
                db.ChangeTracker.Clear();
                var gone = db.Blogs.Where(b => b.Title == "second").ExecuteDelete();
                return new { gone, posts = db.Posts.Count() };
            });
            Show("ef migrate down", () =>
            {
                db.GetService<IMigrator>().Migrate("20260101000000_blogs");
                var conn = (SqliteConnection)db.Database.GetDbConnection();
                return Rows(conn, "SELECT p.name, p.type FROM pragma_table_info('blogs') p ORDER BY p.cid");
            });
        }
    }
}

public class Blog
{
    public int Id { get; set; }
    public string Title { get; set; }
    public int Rating { get; set; }
    public List<Post> Posts { get; } = new();
}

public class Post
{
    public int Id { get; set; }
    public int BlogId { get; set; }
    public string Body { get; set; }
    public int Words { get; set; }
    public Blog Blog { get; set; }
}

public class Shop : DbContext
{
    public Shop(DbContextOptions<Shop> options) : base(options) { }
    public DbSet<Blog> Blogs => Set<Blog>();
    public DbSet<Post> Posts => Set<Post>();

    protected override void OnModelCreating(ModelBuilder model)
    {
        model.Entity<Blog>().ToTable("blogs").HasIndex(b => b.Title).IsUnique();
        model.Entity<Blog>().Property(b => b.Title).HasColumnName("title").IsRequired();
        model.Entity<Blog>().Property(b => b.Rating).HasColumnName("rating");
        model.Entity<Post>().ToTable("posts").Property(p => p.Body).HasColumnName("body").IsRequired();
        model.Entity<Post>().Property(p => p.Words).HasColumnName("words");
        model.Entity<Post>().HasOne(p => p.Blog).WithMany(b => b.Posts).HasForeignKey(p => p.BlogId).OnDelete(DeleteBehavior.Cascade);
    }
}

[DbContext(typeof(Shop))]
[Migration("20260101000000_blogs")]
public class Blogs : Migration
{
    protected override void Up(MigrationBuilder m)
    {
        m.CreateTable("blogs", t => new
        {
            Id = t.Column<int>(type: "INTEGER", nullable: false).Annotation("Sqlite:Autoincrement", true),
            title = t.Column<string>(type: "TEXT", nullable: false),
            stars = t.Column<int>(type: "INTEGER", nullable: false, defaultValue: 0),
            legacy = t.Column<string>(type: "TEXT", nullable: true),
        }, constraints: t => t.PrimaryKey("PK_blogs", x => x.Id));
        m.CreateIndex("IX_blogs_title", "blogs", "title", unique: true);
        m.Sql("INSERT INTO blogs (title, stars, legacy) VALUES ('seed', 5, 'x')");
    }

    protected override void Down(MigrationBuilder m) => m.DropTable("blogs");
}

[DbContext(typeof(Shop))]
[Migration("20260101000001_posts")]
public class Posts : Migration
{
    protected override void Up(MigrationBuilder m)
    {
        // A rename EF Core runs as SQLite's ALTER, and a drop it leaves to SQL
        // here (it would rebuild the table from a model this migration lacks).
        m.RenameColumn("stars", "blogs", "rating");
        m.Sql("ALTER TABLE blogs DROP COLUMN legacy");
        m.AddColumn<string>("subtitle", "blogs", type: "TEXT", nullable: true);
        m.CreateTable("posts", t => new
        {
            Id = t.Column<int>(type: "INTEGER", nullable: false).Annotation("Sqlite:Autoincrement", true),
            BlogId = t.Column<int>(type: "INTEGER", nullable: false),
            body = t.Column<string>(type: "TEXT", nullable: false),
            words = t.Column<int>(type: "INTEGER", nullable: false),
        }, constraints: t =>
        {
            t.PrimaryKey("PK_posts", x => x.Id);
            t.ForeignKey("FK_posts_blogs_BlogId", x => x.BlogId, "blogs", "Id", onDelete: ReferentialAction.Cascade);
        });
        m.CreateIndex("IX_posts_BlogId", "posts", "BlogId");
        m.Sql("DELETE FROM blogs WHERE title = 'seed'");
    }

    protected override void Down(MigrationBuilder m)
    {
        m.DropTable("posts");
        m.Sql("ALTER TABLE blogs DROP COLUMN subtitle");
        m.AddColumn<string>("legacy", "blogs", type: "TEXT", nullable: true);
        m.RenameColumn("rating", "blogs", "stars");
    }
}
