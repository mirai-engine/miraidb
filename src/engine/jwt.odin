package engine

import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"

// HS256 JWTs signed with the server token key. A JWT is
// `header.payload.signature`, base64url without padding. Validation checks the
// signature, the `sub` claim (identity in hex) and `exp` when present. There is
// no revocation list: a JWT is valid until it expires.

JWT_HEADER :: `{"alg":"HS256","typ":"JWT"}`

@(private)
B64URL_ALPHABET :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

@(private)
b64url_encode :: proc(data: []u8) -> string {
	alphabet := B64URL_ALPHABET
	out := make([dynamic]u8, 0, (len(data) + 2) / 3 * 4)
	i := 0
	for i + 2 < len(data) {
		n := int(data[i]) << 16 | int(data[i + 1]) << 8 | int(data[i + 2])
		append(&out, alphabet[(n >> 18) & 63])
		append(&out, alphabet[(n >> 12) & 63])
		append(&out, alphabet[(n >> 6) & 63])
		append(&out, alphabet[n & 63])
		i += 3
	}
	remaining := len(data) - i
	if remaining == 1 {
		n := int(data[i]) << 16
		append(&out, alphabet[(n >> 18) & 63])
		append(&out, alphabet[(n >> 12) & 63])
	} else if remaining == 2 {
		n := int(data[i]) << 16 | int(data[i + 1]) << 8
		append(&out, alphabet[(n >> 18) & 63])
		append(&out, alphabet[(n >> 12) & 63])
		append(&out, alphabet[(n >> 6) & 63])
	}
	return string(out[:])
}

@(private)
b64url_value :: proc(c: u8) -> (u8, bool) {
	switch {
	case c >= 'A' && c <= 'Z':
		return c - 'A', true
	case c >= 'a' && c <= 'z':
		return c - 'a' + 26, true
	case c >= '0' && c <= '9':
		return c - '0' + 52, true
	case c == '-':
		return 62, true
	case c == '_':
		return 63, true
	}
	return 0, false
}

@(private)
b64url_decode :: proc(text: string) -> ([]u8, bool) {
	if len(text) % 4 == 1 do return nil, false
	out := make([dynamic]u8, 0, len(text) * 3 / 4 + 1)
	accumulator: u32
	bits: int
	for c in text {
		value, ok := b64url_value(u8(c))
		if !ok do return nil, false
		accumulator = accumulator << 6 | u32(value)
		bits += 6
		if bits >= 8 {
			bits -= 8
			append(&out, u8(accumulator >> u32(bits)))
		}
	}
	return out[:], true
}

// jwt_object decodes one part of a JWT as a JSON object. The claims used to be
// found by searching the text: a "sub" inside a nested object won, an exp past
// what an i64 holds wrapped, and the header was never read (AUDIT-16 NET-16).
@(private)
jwt_object :: proc(part: string) -> (json.Object, bool) {
	decoded, ok := b64url_decode(part)
	if !ok do return nil, false
	value, err := json.parse_string(string(decoded), .JSON, false, context.temp_allocator)
	if err != nil do return nil, false
	object, is_object := value.(json.Object)
	return object, is_object
}

// jwt_string_claim answers a top-level string claim.
@(private)
jwt_string_claim :: proc(claims: json.Object, name: string) -> (string, bool) {
	value, found := claims[name]
	if !found do return "", false
	text, is_text := value.(json.String)
	return string(text), is_text
}

// jwt_time_claim answers a NumericDate claim in whole seconds. A claim that is
// there but is not a number, or is past any date a clock could reach, makes
// the token invalid rather than absent.
@(private)
jwt_time_claim :: proc(claims: json.Object, name: string) -> (seconds: i64, present: bool, valid: bool) {
	value, found := claims[name]
	if !found do return 0, false, true
	#partial switch number in value {
	case json.Float:
		if !(abs(number) < JWT_MAX_SECONDS) do return 0, true, false
		return i64(math.floor(number)), true, true
	case json.Integer:
		if number <= -JWT_MAX_SECONDS || number >= JWT_MAX_SECONDS do return 0, true, false
		return i64(number), true, true
	}
	return 0, true, false
}

// JWT_MAX_SECONDS bounds a NumericDate: a hundred thousand years, far past any
// real expiry and far from where seconds stop fitting in an i64 of microseconds.
JWT_MAX_SECONDS :: 3_200_000_000_000

identity_from_hex :: proc(text: string) -> (Identity, bool) {
	if len(text) != 64 do return Identity{}, false
	bytes, ok := token_unhex(text)
	if !ok || len(bytes) != 32 do return Identity{}, false
	identity: Identity
	copy(identity[:], bytes)
	return identity, true
}

// jwt_identity validates a HS256 JWT and returns its subject.
@(private)
jwt_identity :: proc(host: ^Host, token: string) -> (Identity, bool) {
	return jwt_identity_store(host.store, token, host_now(host))
}

// jwt_identity_store verifies a signed token against a database, for a caller
// that has no host to read the key or the clock from.
jwt_identity_store :: proc(store: ^Store, token: string, now_us: i64) -> (Identity, bool) {
	identity, _, valid := jwt_identity_until(store, token, now_us)
	return identity, valid
}

// jwt_identity_until is jwt_identity_store plus when the token stops being
// valid, in microseconds, leeway included.
@(private)
jwt_identity_until :: proc(store: ^Store, token: string, now_us: i64) -> (Identity, i64, bool) {
	// The key first, in the store's own memory; everything the check decodes
	// after it is temporary (each decoded part used to stay in the heap).
	key := store_token_key_existing(store)
	if key == nil do return Identity{}, 0, false
	context.allocator = context.temp_allocator
	first := strings.index(token, ".")
	if first < 0 do return Identity{}, 0, false
	after_first := token[first + 1:]
	second_offset := strings.index(after_first, ".")
	if second_offset < 0 do return Identity{}, 0, false
	second := first + 1 + second_offset
	signature := token[second + 1:]
	if strings.index(signature, ".") >= 0 do return Identity{}, 0, false

	signing_input := token[:second]
	expected := make([]u8, 32, context.temp_allocator)
	hmac.sum(.SHA256, expected, transmute([]u8)signing_input, key)
	expected_text := b64url_encode(expected)
	if crypto.compare_constant_time(transmute([]u8)expected_text, transmute([]u8)signature) != 1 {
		return Identity{}, 0, false
	}

	// The header says how the token was signed: only HS256 is checked here, and
	// a header that asks for more than this code understands is not trusted.
	header, header_ok := jwt_object(token[:first])
	if !header_ok do return Identity{}, 0, false
	if algorithm, _ := jwt_string_claim(header, "alg"); algorithm != "HS256" do return Identity{}, 0, false
	if _, critical := header["crit"]; critical do return Identity{}, 0, false
	claims, claims_ok := jwt_object(token[first + 1:second])
	if !claims_ok do return Identity{}, 0, false
	subject, has_subject := jwt_string_claim(claims, "sub")
	if !has_subject do return Identity{}, 0, false
	// A token says when it stops being valid, and from when it is: one without
	// an exp never expired, and nbf, aud and iss went unread (AUDIT-14 Z-6).
	// A minute of leeway covers clocks that disagree a little.
	now := now_us / 1_000_000
	expiry, has_expiry, expiry_ok := jwt_time_claim(claims, "exp")
	if !has_expiry || !expiry_ok || expiry < now - JWT_LEEWAY_SECONDS do return Identity{}, 0, false
	not_before, _, not_before_ok := jwt_time_claim(claims, "nbf")
	if !not_before_ok || not_before > now + JWT_LEEWAY_SECONDS do return Identity{}, 0, false
	if len(store.jwt_issuer) > 0 {
		if issuer, _ := jwt_string_claim(claims, "iss"); issuer != store.jwt_issuer do return Identity{}, 0, false
	}
	if len(store.jwt_audience) > 0 && !jwt_audience_names(claims, store.jwt_audience) do return Identity{}, 0, false
	identity, identity_ok := identity_from_hex(subject)
	return identity, (expiry + JWT_LEEWAY_SECONDS) * 1_000_000, identity_ok
}

// JWT_LEEWAY_SECONDS is how far exp and nbf may be off the server's clock.
JWT_LEEWAY_SECONDS :: 60

// jwt_audience_names says whether the token's aud, a string or an array of
// strings, names `audience`.
@(private)
jwt_audience_names :: proc(claims: json.Object, audience: string) -> bool {
	value, found := claims["aud"]
	if !found do return false
	#partial switch named in value {
	case json.String:
		return string(named) == audience
	case json.Array:
		for item in named {
			if text, is_text := item.(json.String); is_text && string(text) == audience do return true
		}
	}
	return false
}

// host_issue_jwt signs a JWT for `identity` that expires `ttl_us` from now. A
// token needs an exp to be accepted, so `ttl_us` of zero gets an hour.
host_issue_jwt :: proc(host: ^Host, identity: Identity, ttl_us: i64) -> string {
	ttl := ttl_us != 0 ? ttl_us : 3_600_000_000
	subject := identity
	hex := token_hex(subject[:])
	defer delete(hex)
	// fmt reads a brace as the start of a placeholder: the object is joined.
	expiry := fmt.aprintf("%d", (host_now(host) + ttl) / 1_000_000)
	defer delete(expiry)
	claims := strings.concatenate({`{"sub":"`, hex, `","exp":`, expiry, `}`})
	defer delete(claims)
	return host_sign_jwt(host, claims)
}

// host_sign_jwt signs `claims`, a JSON object, as an HS256 JWT with the
// database's key: for tests and tools that need claims host_issue_jwt does not
// write.
host_sign_jwt :: proc(host: ^Host, claims: string) -> string {
	// The claims are copied before the key is read: reading it runs a query,
	// which may reset the temporary memory a caller's claims live in.
	owned := strings.clone(claims)
	defer delete(owned)
	// The key first, in the store's memory; the pieces of the token are
	// temporary and only the token itself is the caller's.
	key := host_token_key(host)
	caller := context.allocator
	context.allocator = context.temp_allocator
	header := JWT_HEADER
	header_text := b64url_encode(transmute([]u8)header)
	payload := owned
	payload_text := b64url_encode(transmute([]u8)payload)
	signing_input := strings.concatenate({header_text, ".", payload_text})
	signature := make([]u8, 32, context.temp_allocator)
	hmac.sum(.SHA256, signature, transmute([]u8)signing_input, key)
	return strings.concatenate({signing_input, ".", b64url_encode(signature)}, caller)
}
