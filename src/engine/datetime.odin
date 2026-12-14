package engine

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

// SQLite's date and time functions work in Julian days: a day starts at noon,
// so the integer part is the date and the fraction is the time. The engine
// stores microseconds since the epoch elsewhere, so everything here converts.

JD_UNIX_EPOCH :: 2440587.5
SECONDS_PER_DAY :: 86400.0

// Db_Time is one instant, in Julian days, UTC.
Db_Time :: struct {
	jd: f64,
}

// db_time_now is the instant `now_us` (microseconds since the epoch) names:
// the statement's time, so 'now' is one instant in a statement, as in SQLite.
db_time_now :: proc(now_us: i64) -> Db_Time {
	return Db_Time{jd = JD_UNIX_EPOCH + f64(now_us) / (SECONDS_PER_DAY * 1e6)}
}

// db_time_parse reads the first argument of a date function (text, a Julian day
// or 'now') and applies the modifiers that follow. It reports whether a usable
// instant came out; a NULL or unparsable input yields false, as in SQLite.
db_time_parse :: proc(args: []Value, now_us: i64) -> (Db_Time, bool) {
	// No time at all is now, as in SQLite: date(), time(), strftime('%Y').
	if len(args) == 0 do return db_time_now(now_us), true
	input := args[0]
	#partial switch input.kind {
	case .Null, .Default:
		return {}, false
	}
	modifiers := args[1:]
	// 'unixepoch' reinterprets a numeric input as seconds since 1970.
	unix := false
	for modifier in modifiers {
		if modifier.kind != .String do continue
		if strings.equal_fold(modifier.s, "unixepoch") do unix = true
	}
	moment: Db_Time
	parsed := false
	#partial switch input.kind {
	case .String:
		// A date may end in spaces but not start with them, as SQLite reads it;
		// a number may have them on both sides.
		text := strings.trim_right_space(input.s)
		if strings.equal_fold(text, "now") {
			moment = db_time_now(now_us)
			parsed = true
		} else if db_time_parse_text(text, &moment) {
			parsed = true
		} else if number, is_number := strconv.parse_f64(strings.trim_space(text)); is_number {
			// A text that is a number is that number, as SQLite reads it: a
			// Julian day, or seconds with 'unixepoch'.
			moment = Db_Time{jd = unix ? JD_UNIX_EPOCH + number / SECONDS_PER_DAY : number}
			parsed = true
		}
	case .Int, .Float, .Uint:
		number, number_ok := value_to_f64(input)
		if number_ok {
			if unix {
				moment = Db_Time{jd = JD_UNIX_EPOCH + number / SECONDS_PER_DAY}
			} else {
				moment = Db_Time{jd = number}
			}
			parsed = true
		}
	}
	if !parsed do return {}, false
	for modifier in modifiers {
		if modifier.kind != .String do continue
		// A modifier is read as written: SQLite refuses ' +1 day'.
		if !db_time_apply_modifier(&moment, modifier.s) do return {}, false
	}
	// SQLite's dates run from 0000-01-01 to 9999-12-31: a moment outside them is
	// no date, and the function answers NULL. It answered year 292272312, or a
	// Julian day before the first (AUDIT-16 SQL-16).
	if !(moment.jd >= 0 && moment.jd < DB_TIME_MAX_JD) do return {}, false
	return moment, true
}

// DB_TIME_MAX_JD is the Julian day just past 9999-12-31 23:59:59.999, SQLite's
// last moment.
DB_TIME_MAX_JD :: 5373484.5

// db_time_parse_text reads 'YYYY-MM-DD', 'YYYY-MM-DD HH:MM[:SS[.fff]]',
// 'HH:MM[:SS]' (anchored at 2000-01-01, as SQLite does) and the 'T' separator,
// each field with exactly its digits, then a time zone ('Z' or '±HH:MM'), as
// SQLite reads them; anything after that but spaces makes the text no time.
db_time_parse_text :: proc(text: string, out: ^Db_Time) -> bool {
	if len(text) == 0 do return false
	year := 2000
	month := 1
	day := 1
	hour := 0
	minute := 0
	second := 0
	fraction := f64(0)
	index := 0

	read_number :: proc(text: string, index: ^int, digits: int) -> (int, bool) {
		value := 0
		read := 0
		for read < digits && index^ < len(text) {
			c := text[index^]
			if c < '0' || c > '9' do break
			value = value * 10 + int(c - '0')
			index^ += 1
			read += 1
		}
		return value, read == digits
	}

	// A leading '-' belongs to a negative year; otherwise the date comes first.
	negative_year := false
	if index < len(text) && text[index] == '-' {
		negative_year = true
		index += 1
	}
	if value, ok := read_number(text, &index, 4); ok || index > 0 {
		if ok && index < len(text) && text[index] == '-' {
			year = negative_year ? -value : value
			index += 1
			m, m_ok := read_number(text, &index, 2)
			if !m_ok do return false
			month = m
			if index >= len(text) || text[index] != '-' do return false
			index += 1
			d, d_ok := read_number(text, &index, 2)
			if !d_ok do return false
			day = d
			// The time follows after spaces or a 'T'; a date may end there.
			at := index
			for at < len(text) && text[at] == ' ' do at += 1
			if at < len(text) && text[at] == 'T' && at == index do at += 1
			if at < len(text) && text[at] >= '0' && text[at] <= '9' && at > index {
				index = at
			} else {
				for index < len(text) && text[index] == ' ' do index += 1
			}
		} else {
			// Not a date: the leading digits were the hour of a time-only input.
			index = 0
			year, month, day = 2000, 1, 1
		}
	}
	if index < len(text) {
		h, h_ok := read_number(text, &index, 2)
		if !h_ok do return false
		hour = h
		if index >= len(text) || text[index] != ':' do return false
		index += 1
		m, m_ok := read_number(text, &index, 2)
		if !m_ok do return false
		minute = m
		if index < len(text) && text[index] == ':' {
			index += 1
			s, s_ok := read_number(text, &index, 2)
			if !s_ok do return false
			second = s
			if index + 1 < len(text) && text[index] == '.' && text[index + 1] >= '0' && text[index + 1] <= '9' {
				index += 1
				scale := f64(0.1)
				for index < len(text) && text[index] >= '0' && text[index] <= '9' {
					fraction += f64(text[index] - '0') * scale
					scale /= 10
					index += 1
				}
				// SQLite keeps at most 999 ms of a second, so 23:59:59.9999 is not
				// the next day.
				if fraction > 0.999 do fraction = 0.999
			}
		}
		// A time zone: 'Z', or an offset the time is that far ahead of UTC.
		for index < len(text) && text[index] == ' ' do index += 1
		if index < len(text) && (text[index] == 'Z' || text[index] == 'z') {
			index += 1
		} else if index < len(text) && (text[index] == '+' || text[index] == '-') {
			east := text[index] == '+'
			index += 1
			zone_hour, zone_hour_ok := read_number(text, &index, 2)
			if !zone_hour_ok || index >= len(text) || text[index] != ':' do return false
			index += 1
			zone_minute, zone_minute_ok := read_number(text, &index, 2)
			if !zone_minute_ok || zone_hour > 14 || zone_minute > 59 do return false
			offset := zone_hour * 60 + zone_minute
			minute += east ? -offset : offset
		}
		for index < len(text) && text[index] == ' ' do index += 1
		if index != len(text) do return false
	}
	if month < 1 || month > 12 || day < 1 || day > 31 || hour > 24 || second > 59 {
		return false
	}
	days := db_days_from_civil(year, month, day)
	seconds := f64(hour * 3600 + minute * 60 + second) + fraction
	out.jd = f64(days) + JD_UNIX_EPOCH + seconds / SECONDS_PER_DAY
	return true
}

// db_time_apply_modifier understands '±N day|hour|minute|second|month|year',
// 'start of day|month|year' and the no-op 'utc' / 'localtime' / 'unixepoch'.
db_time_apply_modifier :: proc(moment: ^Db_Time, modifier: string) -> bool {
	lower := strings.to_lower(modifier, context.temp_allocator)
	if strings.equal_fold(lower, "unixepoch") || strings.equal_fold(lower, "utc") ||
	   strings.equal_fold(lower, "localtime") {
		return true
	}
	if strings.has_prefix(lower, "start of ") {
		kind := lower[len("start of "):]
		year, month, day, hour, minute, second := db_time_civil(moment^)
		switch {
		case kind == "day":
			hour, minute, second = 0, 0, 0
		case kind == "month":
			day, hour, minute, second = 1, 0, 0, 0
		case kind == "year":
			month, day, hour, minute, second = 1, 1, 0, 0, 0
		case:
			return false
		}
		moment.jd = db_time_from_civil(year, month, day, hour, minute, second, 0)
		return true
	}
	// 'weekday N' moves forward to the next day that is weekday N (0 is
	// Sunday), or stays on a day that already is.
	if strings.has_prefix(lower, "weekday ") {
		wanted, wanted_ok := parse_time_number(strings.trim_space(lower[len("weekday "):]))
		if !wanted_ok || wanted != math.floor(wanted) || wanted > 6 do return false
		days, day_ms := db_time_split(moment^)
		// 1970-01-01 was a Thursday.
		weekday := (days + 4) %% 7
		step := (i64(wanted) - weekday + 7) %% 7
		moment.jd = db_time_from_days(days + step, day_ms)
		return true
	}
	trimmed := lower
	sign := f64(1)
	if len(trimmed) > 0 && (trimmed[0] == '+' || trimmed[0] == '-') {
		if trimmed[0] == '-' do sign = -1
		trimmed = trimmed[1:]
	}
	space := strings.index_byte(trimmed, ' ')
	if space < 0 do return false
	number_text := trimmed[:space]
	unit := strings.trim_left_space(trimmed[space:])
	// The unit is one word, singular or plural, and nothing after it.
	if len(unit) > 0 && unit[len(unit) - 1] == 's' do unit = unit[:len(unit) - 1]
	amount := f64(0)
	value, ok := parse_time_number(number_text)
	if !ok do return false
	amount = value * sign
	switch {
	case unit == "day":
		moment.jd += amount
	case unit == "hour":
		moment.jd += amount / 24
	case unit == "minute":
		moment.jd += amount / (24 * 60)
	case unit == "second":
		moment.jd += amount / SECONDS_PER_DAY
	case unit == "month":
		year, month, day, _, _, _ := db_time_civil(moment^)
		_, day_ms := db_time_split(moment^)
		total := (year * 12 + (month - 1)) + int(amount)
		year = int(math.floor(f64(total) / 12))
		month = total - year * 12 + 1
		// A day the month does not have runs over into the next, as in SQLite:
		// 31 January plus one month is 2 March in a leap year.
		moment.jd = db_time_from_days(db_days_from_civil(year, month, 1) + i64(day - 1), day_ms)
		// The fraction of a month is added as days, as SQLite adds it.
		moment.jd += (amount - f64(int(amount))) * 30
	case unit == "year":
		year, month, day, _, _, _ := db_time_civil(moment^)
		_, day_ms := db_time_split(moment^)
		year += int(amount)
		moment.jd = db_time_from_days(db_days_from_civil(year, month, 1) + i64(day - 1), day_ms)
	case:
		return false
	}
	return true
}

// parse_time_number reads a decimal number without an allocator.
parse_time_number :: proc(text: string) -> (f64, bool) {
	if len(text) == 0 do return 0, false
	integer := f64(0)
	scale := f64(1)
	fractional := false
	fraction := f64(0)
	digits := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c == '.' && !fractional {
			fractional = true
			scale = 0.1
			continue
		}
		if c < '0' || c > '9' do return 0, false
		if fractional {
			fraction += f64(c - '0') * scale
			scale /= 10
		} else {
			integer = integer * 10 + f64(c - '0')
		}
		digits += 1
	}
	if digits == 0 do return 0, false
	return integer + fraction, true
}

// db_days_in_month reports the length of a month.
db_days_in_month :: proc(year, month: int) -> int {
	switch month {
	case 1, 3, 5, 7, 8, 10, 12:
		return 31
	case 4, 6, 9, 11:
		return 30
	}
	leap := (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
	return leap ? 29 : 28
}

db_time_civil :: proc(t: Db_Time) -> (year, month, day, hour, minute, second: int) {
	days, day_ms := db_time_split(t)
	year, month, day = db_civil_from_days(days)
	hour = int(day_ms / 3_600_000)
	minute = int(day_ms / 60_000 % 60)
	second = int(day_ms / 1000 % 60)
	return
}

// db_time_split reads a time in whole milliseconds, as SQLite keeps it (the
// Julian day rounded to the millisecond): the days since 1970-01-01 and the
// milliseconds into that day. A second is never rounded up into the next.
db_time_split :: proc(t: Db_Time) -> (days: i64, day_ms: i64) {
	ms := i64(t.jd * 86_400_000 + 0.5)
	unix_ms := ms - 210_866_760_000_000 // the epoch is Julian day 2440587.5
	days = unix_ms / 86_400_000
	if unix_ms % 86_400_000 < 0 do days -= 1
	day_ms = unix_ms - days * 86_400_000
	return
}

// db_time_from_days is the instant `day_ms` milliseconds into the day `days`
// after 1970-01-01.
db_time_from_days :: proc(days: i64, day_ms: i64) -> f64 {
	return f64(days) + JD_UNIX_EPOCH + f64(day_ms) / 86_400_000
}

db_time_from_civil :: proc(year, month, day, hour, minute, second: int, millisecond: int) -> f64 {
	days := db_days_from_civil(year, month, day)
	seconds := f64(hour * 3600 + minute * 60 + second) + f64(millisecond) / 1000
	return f64(days) + JD_UNIX_EPOCH + seconds / SECONDS_PER_DAY
}

// db_days_from_civil and db_civil_from_days use Howard Hinnant's algorithms,
// which count days from 1970-01-01 and work for negative years too.
db_days_from_civil :: proc(year, month, day: int) -> i64 {
	y := i64(year)
	if month <= 2 do y -= 1
	era := (y >= 0 ? y : y - 399) / 400
	yoe := y - era * 400
	mp := i64((month + 9) % 12)
	doy := (153 * mp + 2) / 5 + i64(day) - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

db_civil_from_days :: proc(days: i64) -> (year, month, day: int) {
	z := days + 719468
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	yy := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	dd := doy - (153 * mp + 2) / 5 + 1
	mm := mp < 10 ? mp + 3 : mp - 9
	yy += (mm <= 2 ? 1 : 0)
	return int(yy), int(mm), int(dd)
}

// db_time_format renders the text forms SQLite returns.
db_time_format :: proc(t: Db_Time, with_date, with_time: bool) -> string {
	year, month, day, hour, minute, second := db_time_civil(t)
	builder := strings.builder_make()
	if with_date do fmt.sbprintf(&builder, "%04d-%02d-%02d", year, month, day)
	if with_date && with_time do strings.write_byte(&builder, ' ')
	if with_time do fmt.sbprintf(&builder, "%02d:%02d:%02d", hour, minute, second)
	out := strings.clone(strings.to_string(builder))
	strings.builder_destroy(&builder)
	return out
}

db_time_unix :: proc(t: Db_Time) -> i64 {
	return i64(math.round((t.jd - JD_UNIX_EPOCH) * SECONDS_PER_DAY))
}

// db_time_strftime is SQLite's strftime over every code it knows; `ok` is
// false for a code it does not, which makes the whole answer NULL, as in
// SQLite. The time is read in whole milliseconds, as SQLite keeps it, so the
// seconds are truncated and %f carries the milliseconds.
db_time_strftime :: proc(format: string, t: Db_Time) -> (out: string, ok: bool) {
	ms := i64(t.jd * 86_400_000 + 0.5)
	days, day_ms := db_time_split(t)
	year, month, day := db_civil_from_days(days)
	hour := int(day_ms / 3_600_000)
	minute := int(day_ms / 60_000 % 60)
	second := int(day_ms / 1000 % 60)
	day_of_year := int(days - db_days_from_civil(year, 1, 1)) // 0-based
	// 0 is Sunday; 1970-01-01 was a Thursday.
	weekday := int((days % 7 + 7 + 4) % 7)
	// The ISO 8601 week and its year: the week with the year's first Thursday
	// is week 1.
	iso_week_year := year
	monday_based := (weekday + 6) % 7
	thursday := days - i64(monday_based) + 3
	iso_week_year, _, _ = db_civil_from_days(thursday)
	iso_week := int((thursday - db_days_from_civil(iso_week_year, 1, 1)) / 7) + 1
	builder := strings.builder_make()
	defer if !ok do strings.builder_destroy(&builder)
	i := 0
	for i < len(format) {
		c := format[i]
		if c != '%' {
			strings.write_byte(&builder, c)
			i += 1
			continue
		}
		if i + 1 >= len(format) do return "", false
		code := format[i + 1]
		i += 2
		switch code {
		case 'd':
			fmt.sbprintf(&builder, "%02d", day)
		case 'e':
			db_time_space_pad(&builder, day)
		case 'f':
			fmt.sbprintf(&builder, "%02d.%03d", second, int(day_ms % 1000))
		case 'F':
			fmt.sbprintf(&builder, "%04d-%02d-%02d", year, month, day)
		case 'G':
			fmt.sbprintf(&builder, "%04d", iso_week_year)
		case 'g':
			fmt.sbprintf(&builder, "%02d", iso_week_year % 100)
		case 'H':
			fmt.sbprintf(&builder, "%02d", hour)
		case 'k':
			db_time_space_pad(&builder, hour)
		case 'I', 'l':
			h12 := hour % 12
			if h12 == 0 do h12 = 12
			if code == 'I' do fmt.sbprintf(&builder, "%02d", h12)
			else do db_time_space_pad(&builder, h12)
		case 'j':
			fmt.sbprintf(&builder, "%03d", day_of_year + 1)
		case 'J':
			// SQLite writes the day number with %.16g.
			digits, sign, _ := sqlite_format_double('g', f64(ms) / 86_400_000, 0, false, false, false, false, 16, context.temp_allocator)
			if sign != 0 do strings.write_byte(&builder, sign)
			strings.write_string(&builder, string(digits))
		case 'm':
			fmt.sbprintf(&builder, "%02d", month)
		case 'M':
			fmt.sbprintf(&builder, "%02d", minute)
		case 'p':
			strings.write_string(&builder, hour >= 12 ? "PM" : "AM")
		case 'P':
			strings.write_string(&builder, hour >= 12 ? "pm" : "am")
		case 'R':
			fmt.sbprintf(&builder, "%02d:%02d", hour, minute)
		case 's':
			fmt.sbprintf(&builder, "%d", ms / 1000 - 210_866_760_000)
		case 'S':
			fmt.sbprintf(&builder, "%02d", second)
		case 'T':
			fmt.sbprintf(&builder, "%02d:%02d:%02d", hour, minute, second)
		case 'u':
			fmt.sbprintf(&builder, "%d", weekday == 0 ? 7 : weekday)
		case 'w':
			fmt.sbprintf(&builder, "%d", weekday)
		case 'U':
			fmt.sbprintf(&builder, "%02d", (day_of_year + 7 - weekday) / 7)
		case 'W':
			fmt.sbprintf(&builder, "%02d", (day_of_year + 7 - monday_based) / 7)
		case 'V':
			fmt.sbprintf(&builder, "%02d", iso_week)
		case 'Y':
			fmt.sbprintf(&builder, "%04d", year)
		case '%':
			strings.write_byte(&builder, '%')
		case:
			return "", false
		}
	}
	ok = true
	out = strings.clone(strings.to_string(builder))
	strings.builder_destroy(&builder)
	return
}

// db_time_space_pad writes a number under 100 in two places, a space before
// one digit (%e, %k, %l).
@(private)
db_time_space_pad :: proc(builder: ^strings.Builder, n: int) {
	if n < 10 do strings.write_byte(builder, ' ')
	fmt.sbprintf(builder, "%d", n)
}

// datetime_call evaluates the date and time functions. It returns a NULL value
// with ok = false when the input cannot be understood.
db_time_call :: proc(name: string, args: []Value, now_us: i64) -> (Value, bool) {
	moment, ok := db_time_parse(args, now_us)
	if !ok do return value_null(), false
	switch {
	case strings.equal_fold(name, "date"):
		return value_string(db_time_format(moment, true, false)), true
	case strings.equal_fold(name, "time"):
		return value_string(db_time_format(moment, false, true)), true
	case strings.equal_fold(name, "datetime"):
		return value_string(db_time_format(moment, true, true)), true
	case strings.equal_fold(name, "julianday"):
		return value_float(moment.jd), true
	case strings.equal_fold(name, "unixepoch"):
		return value_int(db_time_unix(moment)), true
	}
	return value_null(), false
}

// db_time_has_functions reports whether a name belongs to the date family, so
// the evaluator can route it before the generic call path.
db_time_has_functions :: proc(name: string) -> bool {
	for candidate in ([]string{"date", "time", "datetime", "julianday", "unixepoch", "strftime"}) {
		if strings.equal_fold(name, candidate) do return true
	}
	return false
}
