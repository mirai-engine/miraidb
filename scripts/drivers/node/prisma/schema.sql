-- The tables `prisma migrate diff --from-empty --to-schema schema.prisma
-- --script` writes for schema.prisma, applied with better-sqlite3 itself.
CREATE TABLE "Author" (
    "id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
    "name" TEXT NOT NULL,
    "born" DATETIME,
    "active" BOOLEAN NOT NULL DEFAULT true,
    "rating" REAL NOT NULL DEFAULT 0
);
CREATE TABLE "Book" (
    "id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
    "title" TEXT NOT NULL,
    "pages" INTEGER NOT NULL,
    "price" DECIMAL NOT NULL,
    "data" JSONB,
    "cover" BLOB,
    "authorId" INTEGER NOT NULL,
    "createdAt" DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT "Book_authorId_fkey" FOREIGN KEY ("authorId") REFERENCES "Author" ("id") ON DELETE CASCADE ON UPDATE CASCADE
);
CREATE UNIQUE INDEX "Author_name_key" ON "Author"("name");
CREATE INDEX "Book_pages_idx" ON "Book"("pages");
CREATE UNIQUE INDEX "Book_authorId_title_key" ON "Book"("authorId", "title");
