package tests

// A recursive CTE read by a query that only filters and projects its rows,
// with a LIMIT, stops once the LIMIT is answered, as SQLite's hands the rows
// over as it makes them (DE-65, SQL-12).

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

import db "../engine"

@(private = "file")
cte_rows :: proc(t: ^testing.T, store: ^db.Store, sql: string, loc := #caller_location) -> string {
	result, err := db.sql_execute(store, sql)
	defer db.sql_result_destroy(&result)
	if !testing.expectf(t, db.error_ok(err), "%s: %s", sql, err.message, loc = loc) {
		db.error_free(&err)
		return ""
	}
	out := strings.builder_make(context.temp_allocator)
	for row, i in result.rows {
		if i > 0 do strings.write_byte(&out, ' ')
		for value, j in row {
			if j > 0 do strings.write_byte(&out, ',')
			fmt.sbprintf(&out, "%v", value.kind == .Int ? value.i : 0)
		}
	}
	return strings.to_string(out)
}

// A recursion that never ends answers its LIMIT: it ran to RECURSION_LIMIT,
// a million rows, and answered "interrupted".
@(test)
test_an_endless_recursive_cte_under_a_limit_answers_it :: proc(t: ^testing.T) {
	store, err := db.store_open("", {persistent = false})
	if !testing.expectf(t, db.error_ok(err), "open: %s", err.message) do return
	defer db.store_close(store)
	started := time.tick_now()
	endless :: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) "
	testing.expect_value(t, cte_rows(t, store, endless + "SELECT x FROM c LIMIT 5"), "1 2 3 4 5")
	testing.expect_value(t, cte_rows(t, store, endless + "SELECT x FROM c LIMIT 2 OFFSET 3"), "4 5")
	testing.expect_value(t, cte_rows(t, store, endless + "SELECT x * 10 FROM c WHERE x % 1000 = 0 LIMIT 3"), "10000 20000 30000")
	testing.expect_value(t, cte_rows(t, store, endless + "SELECT x FROM c LIMIT 0"), "")
	took := time.tick_since(started)
	testing.expectf(t, took < 5 * time.Second, "the limited queries took %v", took)
	// A recursion that ends gives all its rows, fewer than the LIMIT.
	testing.expect_value(t, cte_rows(t, store, "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 40) SELECT x FROM c WHERE x > 37 LIMIT 100"), "38 39 40")
	// What needs every row still reads them all: an ORDER BY.
	testing.expect_value(t, cte_rows(t, store, "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 50) SELECT x FROM c ORDER BY x DESC LIMIT 2"), "50 49")
}
