// Correlated subqueries (DE-09): what one run of a correlated subquery costs
// per outer row, against the join that answers the same.
//
//     odin run benchmarks/correlated -o:speed
package correlated

import "core:fmt"
import "core:slice"
import "core:time"

import db "../../src/engine"

ROWS :: 2000
RUNS :: 30

median_us :: proc(store: ^db.Store, sql: string) -> f64 {
	samples: [RUNS]f64
	for i in 0 ..< RUNS {
		start := time.tick_now()
		result, err := db.sql_execute(store, sql)
		elapsed := time.duration_microseconds(time.tick_since(start))
		if !db.error_ok(err) {
			fmt.eprintfln("correlated: %s: %s", sql, err.message)
			return -1
		}
		db.sql_result_destroy(&result)
		samples[i] = elapsed
	}
	slice.sort(samples[:])
	return samples[RUNS / 2]
}

main :: proc() {
	store, err := db.store_open("", {persistent = false})
	if !db.error_ok(err) do return
	defer db.store_close(store)
	run :: proc(store: ^db.Store, sql: string) {
		result, err := db.sql_execute(store, sql)
		if !db.error_ok(err) do fmt.eprintfln("correlated: %s: %s", sql, err.message)
		db.sql_result_destroy(&result)
	}
	run(store, "CREATE TABLE outer_t (id INTEGER PRIMARY KEY, k INT)")
	run(store, "CREATE TABLE inner_t (id INTEGER PRIMARY KEY, v INT)")
	run(store, fmt.tprintf("INSERT INTO outer_t SELECT value, value FROM generate_series(1, %d)", ROWS))
	run(store, fmt.tprintf("INSERT INTO inner_t SELECT value, value * 2 FROM generate_series(1, %d)", ROWS))
	cases := [][2]string {
		{"scalar", "SELECT id, (SELECT v FROM inner_t WHERE inner_t.id = outer_t.k) FROM outer_t"},
		{"exists", "SELECT id FROM outer_t WHERE EXISTS (SELECT 1 FROM inner_t WHERE inner_t.id = outer_t.k)"},
		{"in", "SELECT id FROM outer_t WHERE k IN (SELECT id FROM inner_t WHERE inner_t.v = outer_t.k * 2)"},
		{"join", "SELECT outer_t.id, inner_t.v FROM outer_t JOIN inner_t ON inner_t.id = outer_t.k"},
		{"scan", "SELECT id, k FROM outer_t"},
	}
	scan := median_us(store, cases[4][1])
	for c in cases {
		us := median_us(store, c[1])
		fmt.printfln("%-8s %9.1f us total  %6.2f us/row over the scan", c[0], us, (us - scan) / ROWS)
	}
}
