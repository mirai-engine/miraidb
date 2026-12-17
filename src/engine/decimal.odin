package engine

import "base:intrinsics"
import "core:strconv"
import "core:strings"

// Exact decimals: PostgreSQL's `numeric`. A Decimal value is a signed 128-bit
// coefficient (the payload's two words, as Int128 keeps them) and a scale, the
// count of digits after the point, in the byte of Value's padding after the
// subtype: 12.50 is the coefficient 1250 with scale 2, and the scale is part of
// the value, as PostgreSQL's display scale is (12.50 prints with two decimals).
//
// The coefficient holds 38 significant digits and a little more (up to 2^127);
// a result past it is the error PostgreSQL gives past its own limit, "value
// overflows numeric format". Arithmetic follows PostgreSQL's numeric.c: a sum
// keeps the larger scale, a product the sum of the scales, a quotient the scale
// select_div_scale chooses (at least 16 significant digits), and rounding is
// half away from zero.

DECIMAL_MAX_DIGITS :: 38
// DECIMAL_MIN_SIG_DIGITS is PostgreSQL's NUMERIC_MIN_SIG_DIGITS: a quotient
// carries at least this many significant digits.
DECIMAL_MIN_SIG_DIGITS :: 16

value_decimal :: proc(coefficient: i128, scale: u8) -> Value {
	return Value{kind = .Decimal, scale = scale, big = big_words(u128(coefficient))}
}

decimal_coefficient :: proc(v: Value) -> i128 {
	return i128(value_big(v))
}

decimal_overflow_error :: proc() -> Error {
	return errf(.Invalid_Argument, "value overflows numeric format")
}

// decimal_pow10 is 10^n for n up to 38, the powers a coefficient reaches.
decimal_pow10 :: proc(n: int) -> (u128, bool) {
	if n < 0 || n > DECIMAL_MAX_DIGITS do return 0, false
	p := u128(1)
	for _ in 0 ..< n do p *= 10
	return p, true
}

@(private)
decimal_abs :: proc(c: i128) -> u128 {
	return c < 0 ? u128(0) - u128(c) : u128(c)
}

@(private)
decimal_signed :: proc(magnitude: u128, negative: bool) -> (i128, bool) {
	if magnitude > u128(max(i128)) do return 0, false
	return negative ? -i128(magnitude) : i128(magnitude), true
}

// decimal_digit_count is how many decimal digits a magnitude has (0 has one).
decimal_digit_count :: proc(m: u128) -> int {
	n := 1
	for x := m; x >= 10; x /= 10 do n += 1
	return n
}

// decimal_rescale gives the coefficient at another scale: more digits is exact
// (or an overflow), fewer rounds half away from zero.
decimal_rescale :: proc(coefficient: i128, from, to: int) -> (i128, bool) {
	if to == from do return coefficient, true
	negative := coefficient < 0
	m := decimal_abs(coefficient)
	if to > from {
		for _ in 0 ..< to - from {
			if m == 0 do break
			next, overflow := intrinsics.overflow_mul(m, 10)
			if overflow || next > u128(max(i128)) do return 0, false
			m = next
		}
		return decimal_signed(m, negative)
	}
	drop := from - to
	if drop > DECIMAL_MAX_DIGITS + 1 do return 0, true
	p, _ := decimal_pow10(min(drop, DECIMAL_MAX_DIGITS))
	if drop > DECIMAL_MAX_DIGITS {
		// 10^39 is past every coefficient: what is left rounds to zero.
		return 0, true
	}
	q, r := m / p, m % p
	if r * 2 >= p do q += 1
	return decimal_signed(q, negative)
}

// decimal_parse reads a decimal's text: a sign, digits with one point, and an
// exponent (`-12.50`, `.5`, `1e3`, `1.5E-3`). The scale is the digits after the
// point less the exponent, never below zero, as PostgreSQL reads it.
decimal_parse :: proc(text: string) -> (coefficient: i128, scale: int, ok: bool) {
	s := strings.trim_space(text)
	if len(s) == 0 do return
	negative := false
	if s[0] == '+' || s[0] == '-' {
		negative = s[0] == '-'
		s = s[1:]
	}
	m: u128
	digits, fraction := 0, 0
	seen_point := false
	i := 0
	for ; i < len(s); i += 1 {
		c := s[i]
		if c == '.' {
			if seen_point do return
			seen_point = true
			continue
		}
		if c < '0' || c > '9' do break
		digits += 1
		if seen_point do fraction += 1
		next, overflow := intrinsics.overflow_mul(m, 10)
		if overflow do return
		next, overflow = intrinsics.overflow_add(next, u128(c - '0'))
		if overflow || next > u128(max(i128)) do return
		m = next
	}
	if digits == 0 do return
	exponent := 0
	if i < len(s) {
		if s[i] != 'e' && s[i] != 'E' do return
		e, e_ok := strconv.parse_int(s[i + 1:], 10)
		if !e_ok || e > 1000 || e < -1000 do return
		exponent = e
	}
	scale = fraction - exponent
	signed, fits := decimal_signed(m, negative)
	if !fits do return
	if scale < 0 {
		signed, fits = decimal_rescale(signed, scale, 0)
		if !fits do return
		scale = 0
	}
	if scale > 255 do return
	return signed, scale, true
}

decimal_parse_value :: proc(text: string) -> (Value, bool) {
	c, s, ok := decimal_parse(text)
	if !ok do return {}, false
	return value_decimal(c, u8(s)), true
}

// decimal_write writes a decimal with exactly its scale's digits after the
// point, as PostgreSQL prints a numeric.
decimal_write :: proc(b: ^strings.Builder, v: Value) {
	c := decimal_coefficient(v)
	scale := int(v.scale)
	buf: [40]u8
	digits := u128_digits(decimal_abs(c), &buf)
	if c < 0 do strings.write_byte(b, '-')
	if scale == 0 {
		strings.write_string(b, digits)
		return
	}
	if len(digits) > scale {
		strings.write_string(b, digits[:len(digits) - scale])
		strings.write_byte(b, '.')
		strings.write_string(b, digits[len(digits) - scale:])
		return
	}
	strings.write_string(b, "0.")
	for _ in 0 ..< scale - len(digits) do strings.write_byte(b, '0')
	strings.write_string(b, digits)
}

decimal_text :: proc(v: Value, alloc := context.temp_allocator) -> string {
	b := strings.builder_make(alloc)
	decimal_write(&b, v)
	return strings.to_string(b)
}

decimal_to_f64 :: proc(v: Value) -> f64 {
	f, _ := strconv.parse_f64(decimal_text(v))
	return f
}

// decimal_of turns a number into a decimal: an integer exactly, a real by its
// shortest text of 15 significant digits (PostgreSQL's float8 to numeric), and
// text by reading it.
decimal_of :: proc(v: Value) -> (Value, bool) {
	#partial switch v.kind {
	case .Decimal:
		return v, true
	case .Int, .Duration, .Timestamp:
		return value_decimal(i128(v.i), 0), true
	case .Uint, .Connection:
		return value_decimal(i128(v.u), 0), true
	case .Bool:
		return value_decimal(v.b ? 1 : 0, 0), true
	case .Int128:
		return value_decimal(i128(value_big(v)), 0), true
	case .Uint128:
		if value_big(v) > u128(max(i128)) do return {}, false
		return value_decimal(i128(value_big(v)), 0), true
	case .Float:
		if !is_finite_f64(v.f) do return {}, false
		buf: [64]u8
		text := strconv.write_float(buf[:], v.f, 'g', 15, 64)
		c, s, ok := decimal_parse(text)
		if !ok do return {}, false
		// %g's exponent form leaves trailing zeros out already; the scale is
		// what the digits say.
		return value_decimal(c, u8(s)), true
	case .String:
		return decimal_parse_value(v.s)
	}
	return {}, false
}

// decimal_align puts two decimals on the larger scale.
@(private)
decimal_align :: proc(a, b: Value) -> (x, y: i128, scale: int, ok: bool) {
	scale = max(int(a.scale), int(b.scale))
	x, ok = decimal_rescale(decimal_coefficient(a), int(a.scale), scale)
	if !ok do return
	y, ok = decimal_rescale(decimal_coefficient(b), int(b.scale), scale)
	return
}

// decimal_compare orders two decimals exactly: by the whole part, then by the
// fraction on the larger scale, which always fits.
decimal_compare :: proc(a, b: Value) -> int {
	ca, cb := decimal_coefficient(a), decimal_coefficient(b)
	if (ca < 0) != (cb < 0) do return ca < 0 ? -1 : 1
	if x, y, _, ok := decimal_align(a, b); ok {
		if x < y do return -1
		if x > y do return 1
		return 0
	}
	// One side does not fit the other's scale: it has the larger whole part.
	ma, mb := decimal_abs(ca), decimal_abs(cb)
	pa, _ := decimal_pow10(min(int(a.scale), DECIMAL_MAX_DIGITS))
	pb, _ := decimal_pow10(min(int(b.scale), DECIMAL_MAX_DIGITS))
	wa, wb := ma / pa, mb / pb
	order := 0
	if wa < wb do order = -1
	if wa > wb do order = 1
	return ca < 0 ? -order : order
}

// decimal_normal strips the trailing zeros of the fraction: 1.50 and 1.5 are
// one number, and hash and group as one.
decimal_normal :: proc(v: Value) -> (i128, u8) {
	c := decimal_coefficient(v)
	s := v.scale
	for s > 0 && c % 10 == 0 {
		c /= 10
		s -= 1
	}
	return c, s
}

// decimal_weight is PostgreSQL's weight and first digit of a number in base
// 10000 (the digit groups numeric.c works in): 12345.6 has weight 1 and first
// digit 1, 0.007 weight -1 and first digit 70. Zero has weight 0, digit 0.
@(private)
decimal_weight :: proc(v: Value) -> (weight: int, first: u128) {
	m := decimal_abs(decimal_coefficient(v))
	if m == 0 do return 0, 0
	// The position of the leading digit: 10^e <= |v| < 10^(e + 1).
	e := decimal_digit_count(m) - 1 - int(v.scale)
	weight = e >= 0 ? e / 4 : -((-e + 3) / 4)
	shift := int(v.scale) + 4 * weight
	if shift >= 0 {
		p, ok := decimal_pow10(shift)
		if !ok do return weight, 0
		first = m / p
	} else {
		p, _ := decimal_pow10(-shift)
		first = m * p
	}
	return
}

// decimal_div_scale is PostgreSQL's select_div_scale: enough digits for 16
// significant ones, and never fewer than either operand shows.
decimal_div_scale :: proc(a, b: Value) -> int {
	w1, f1 := decimal_weight(a)
	w2, f2 := decimal_weight(b)
	qweight := w1 - w2
	if f1 <= f2 do qweight -= 1
	rscale := DECIMAL_MIN_SIG_DIGITS - qweight * 4
	rscale = max(rscale, int(a.scale), int(b.scale), 0)
	return min(rscale, 255)
}

// decimal_arith is +, -, *, / and % on two decimals.
decimal_arith :: proc(op: Binary_Op, a, b: Value) -> (Value, Error) {
	#partial switch op {
	case .Add, .Sub:
		x, y, scale, ok := decimal_align(a, b)
		if !ok do return {}, decimal_overflow_error()
		r: i128
		overflow: bool
		if op == .Add {
			r, overflow = intrinsics.overflow_add(x, y)
		} else {
			r, overflow = intrinsics.overflow_sub(x, y)
		}
		if overflow do return {}, decimal_overflow_error()
		return value_decimal(r, u8(scale)), ERROR_NONE
	case .Mul:
		scale := int(a.scale) + int(b.scale)
		r, overflow := intrinsics.overflow_mul(decimal_coefficient(a), decimal_coefficient(b))
		if overflow do return {}, decimal_overflow_error()
		if scale > 255 {
			fit, fits := decimal_rescale(r, scale, 255)
			if !fits do return {}, decimal_overflow_error()
			r, scale = fit, 255
		}
		return value_decimal(r, u8(scale)), ERROR_NONE
	case .Div:
		if decimal_coefficient(b) == 0 do return {}, errf(.Invalid_Argument, "division by zero")
		rscale := decimal_div_scale(a, b)
		// a/b at rscale is round(ca * 10^(rscale + sb - sa) / cb), done as a long
		// division one digit at a time, so no product overflows on the way.
		ca, cb := decimal_coefficient(a), decimal_coefficient(b)
		negative := (ca < 0) != (cb < 0)
		n, d := decimal_abs(ca), decimal_abs(cb)
		k := rscale + int(b.scale) - int(a.scale)
		q, r := n / d, n % d
		for _ in 0 ..< k {
			if r > max(u128) / 10 do return {}, decimal_overflow_error()
			r *= 10
			next, overflow := intrinsics.overflow_mul(q, 10)
			if overflow do return {}, decimal_overflow_error()
			q = next + r / d
			r %= d
		}
		if r >= d - r do q += 1
		signed, fits := decimal_signed(q, negative)
		if !fits do return {}, decimal_overflow_error()
		return value_decimal(signed, u8(rscale)), ERROR_NONE
	case .Mod:
		if decimal_coefficient(b) == 0 do return {}, errf(.Invalid_Argument, "division by zero")
		x, y, scale, ok := decimal_align(a, b)
		if !ok do return {}, decimal_overflow_error()
		return value_decimal(x % y, u8(scale)), ERROR_NONE
	}
	return {}, errf(.Internal, "unknown decimal operator")
}

// decimal_round rounds to `scale` digits after the point (a negative scale
// rounds to tens, hundreds...), half away from zero, as round(numeric, int).
decimal_round :: proc(v: Value, scale: int) -> (Value, bool) {
	target := clamp(scale, -DECIMAL_MAX_DIGITS, 255)
	if target >= int(v.scale) {
		c, ok := decimal_rescale(decimal_coefficient(v), int(v.scale), target)
		return value_decimal(c, u8(target)), ok
	}
	if target >= 0 {
		c, ok := decimal_rescale(decimal_coefficient(v), int(v.scale), target)
		return value_decimal(c, u8(target)), ok
	}
	// One rounding, of every digit below 10^-target: two would carry 149.5 to
	// 150 and then to 200.
	c, ok := decimal_rescale(decimal_coefficient(v), int(v.scale) - target, 0)
	if !ok do return {}, false
	c, ok = decimal_rescale(c, 0, -target)
	return value_decimal(c, 0), ok
}

// decimal_fit coerces a decimal to NUMERIC(precision, scale): rounded to the
// scale, refused when the whole part needs more than precision - scale digits.
// A precision of 0 is NUMERIC with no limit.
decimal_fit :: proc(v: Value, precision, scale: int) -> (Value, Error) {
	if precision == 0 do return v, ERROR_NONE
	c, ok := decimal_rescale(decimal_coefficient(v), int(v.scale), scale)
	if !ok || (c != 0 && decimal_digit_count(decimal_abs(c)) > precision) {
		return {}, errf(
			.Invalid_Argument,
			"numeric field overflow: a field with precision %d, scale %d must round to an absolute value less than 10^%d",
			precision,
			scale,
			precision - scale,
		)
	}
	return value_decimal(c, u8(scale)), ERROR_NONE
}
