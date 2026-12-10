package tests

import "core:strings"
import "core:testing"
import "core:time"

import db "../engine"

// GLOB answers as SQLite 3.54 does (the cases were asked of it), in time
// linear in the pattern's stars and without recursion (AUDIT-14 R-10).
@(test)
test_glob_matches_like_sqlite_without_backtracking_blowup :: proc(t: ^testing.T) {
	Case :: struct {
		text, pattern: string,
		want:          bool,
	}
	cases := []Case {
		{"abc", "a*c", true},
		{"abc", "a?c", true},
		{"abc", "*", true},
		{"", "", true},
		{"", "*", true},
		{"a", "", false},
		{"abc", "a*b*c", true},
		{"abcbc", "a*bc", true},
		{"aXbYc", "a*b*c", true},
		{"a]", "*[]]", true},
		{"a]", "[a]]", true},
		{"b", "[^a]", true},
		{"a", "[^a]", false},
		{"-", "[a-]", true},
		{"m", "[a-z]", true},
		{"M", "[a-z]", false},
		{"[", "[", false},
		{"a[", "a[", false},
		{"ab", "a[b", false},
		{"abc", "*?", true},
		{"", "?", false},
		{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "*a*a*a*a*a*a*a*a*b", false},
		{"x*y", "x[*]y", true},
		{"xay", "x[*]y", false},
		{"ab*", "ab\\*", false},
	}
	for c in cases {
		testing.expectf(t, db.glob_match(c.text, c.pattern) == c.want, "%q GLOB %q should be %v", c.text, c.pattern, c.want)
	}
	// Ten thousand stars and a text that never matches them: quick, and no
	// stack to overflow.
	stars := strings.repeat("*a", 10_000, context.temp_allocator)
	text := strings.repeat("a", 5_000, context.temp_allocator)
	start := time.tick_now()
	testing.expect(t, !db.glob_match(text, strings.concatenate({stars, "b"}, context.temp_allocator)))
	testing.expectf(t, time.tick_since(start) < 2 * time.Second, "took %v", time.tick_since(start))
}
