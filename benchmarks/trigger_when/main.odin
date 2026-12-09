// A trigger's WHEN condition (DE-08): what evaluating it costs per row, as
// the difference between an insert with no trigger and one whose trigger's
// WHEN is false, so its body never runs.
//
//     odin run benchmarks/trigger_when -o:speed
package trigger_when

import "core:fmt"
import "core:slice"
import "core:time"

import db "../../src/engine"

ROWS :: 2000
RUNS :: 15

run :: proc(store: ^db.Store, sql: string) {
	result, err := db.sql_execute(store, sql)
	if !db.error_ok(err) do fmt.eprintfln("trigger_when: %s: %s", sql, err.message)
	db.sql_result_destroy(&result)
}

median_us :: proc(setup: []string) -> f64 {
	samples: [RUNS]f64
	for i in 0 ..< RUNS {
		store, err := db.store_open("", {persistent = false})
		if !db.error_ok(err) do return -1
		run(store, "CREATE TABLE t (a INT, b INT, c TEXT)")
		run(store, "CREATE TABLE heard (a INT)")
		for sql in setup do run(store, sql)
		start := time.tick_now()
		run(store, fmt.tprintf("INSERT INTO t SELECT value, value * 2, 'x' FROM generate_series(1, %d)", ROWS))
		samples[i] = time.duration_microseconds(time.tick_since(start))
		db.store_close(store)
	}
	slice.sort(samples[:])
	return samples[RUNS / 2]
}

main :: proc() {
	none := median_us({})
	cases := [][2]string {
		{"when false", "CREATE TRIGGER w AFTER INSERT ON t WHEN NEW.a < 0 BEGIN INSERT INTO heard VALUES (NEW.a); END"},
		{"when 3 cols", "CREATE TRIGGER w AFTER INSERT ON t WHEN NEW.a < 0 AND NEW.b > NEW.a AND NEW.c = 'y' BEGIN INSERT INTO heard VALUES (NEW.a); END"},
	}
	fmt.printfln("no trigger %9.1f us", none)
	for c in cases {
		us := median_us({c[1]})
		fmt.printfln("%-11s %9.1f us  %6.3f us/row over no trigger", c[0], us, (us - none) / ROWS)
	}
}
