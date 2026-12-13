package tests

import "core:crypto/hmac"
import "core:fmt"
import "core:strings"
import "core:testing"

import db "../engine"

@(private = "file")
b64url :: proc(data: []u8) -> string {
	alphabet := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
	out := strings.builder_make(context.temp_allocator)
	bits, value := 0, u32(0)
	for b in data {
		value = value << 8 | u32(b)
		bits += 8
		for bits >= 6 {
			bits -= 6
			strings.write_byte(&out, alphabet[(value >> u32(bits)) & 63])
		}
	}
	if bits > 0 do strings.write_byte(&out, alphabet[(value << u32(6 - bits)) & 63])
	return strings.to_string(out)
}

// signed builds a JWT with the header and claims a test asks for, signed with
// the database's key.
@(private = "file")
signed :: proc(host: ^db.Host, header, claims: string) -> string {
	key := db.store_token_key(host.store)
	input := strings.concatenate({b64url(transmute([]u8)header), ".", b64url(transmute([]u8)claims)}, context.temp_allocator)
	signature := make([]u8, 32, context.temp_allocator)
	hmac.sum(.SHA256, signature, transmute([]u8)input, key)
	return strings.concatenate({input, ".", b64url(signature)}, context.temp_allocator)
}

// The claims of a JWT are read from its JSON, not searched for in its text: a
// "sub" in a nested object won, an exp too large for an i64 wrapped into a
// token that never expired, an exp written as a string passed, and the header's
// alg went unread (AUDIT-16 NET-16).
@(test)
test_jwt_claims_are_read_as_json :: proc(t: ^testing.T) {
	store, host := fresh_host(t, "jwtclaims")
	if store == nil do return
	defer destroy_host(store, host, "jwtclaims")
	host.now_us = 1_000_000_000_000
	now := host.now_us / 1_000_000
	sub := "c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3"
	other := "d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4"
	HS :: `{"alg":"HS256","typ":"JWT"}`
	who :: proc(host: ^db.Host, token: string) -> (string, bool) {
		identity, ok := db.host_authenticate(host, token)
		if !ok do return "", false
		return fmt.tprintf("%02x%02x", identity[0], identity[1]), true
	}
	identity, ok := who(host, signed(host, HS, fmt.tprintf(`{{"sub":"%s","exp":%d}`, sub, now + 60)))
	testing.expect(t, ok && identity == "c3c3", "a plain token")
	identity, ok = who(host, signed(host, HS, fmt.tprintf(`{{"x":{{"sub":"%s"}},"sub":"%s","exp":%d}`, other, sub, now + 60)))
	testing.expectf(t, ok && identity == "c3c3", "a nested sub decides nothing: %s %v", identity, ok)
	_, ok = who(host, signed(host, HS, fmt.tprintf(`{{"sub":"%s","exp":99999999999999999999}`, sub)))
	testing.expect(t, !ok, "an exp past any date")
	_, ok = who(host, signed(host, HS, fmt.tprintf(`{{"sub":"%s","exp":"%d"}`, sub, now + 60)))
	testing.expect(t, !ok, "an exp written as a string")
	_, ok = who(host, signed(host, HS, fmt.tprintf(`{{"sub":"%s","exp":%d,"nbf":"soon"}`, sub, now + 60)))
	testing.expect(t, !ok, "an nbf that is not a number")
	_, ok = who(host, signed(host, `{"alg":"RS256"}`, fmt.tprintf(`{{"sub":"%s","exp":%d}`, sub, now + 60)))
	testing.expect(t, !ok, "a header that names another algorithm")
	_, ok = who(host, signed(host, `{"alg":"HS256","crit":["exp"]}`, fmt.tprintf(`{{"sub":"%s","exp":%d}`, sub, now + 60)))
	testing.expect(t, !ok, "a header with crit")
	_, ok = who(host, signed(host, HS, fmt.tprintf(`["sub","%s"]`, sub)))
	testing.expect(t, !ok, "claims that are not an object")
	identity, ok = who(host, signed(host, HS, fmt.tprintf(`{{"sub":"%s","exp":%d.5}`, sub, now + 60)))
	testing.expect(t, ok && identity == "c3c3", "a fractional exp")
}

// Checking a credential never makes the key it is checked with: an anonymous
// bearer wrote one into an open database. A database with a key is one a
// server keeps closed (AUDIT-16 NET-15).
@(test)
test_checking_a_credential_makes_no_key :: proc(t: ^testing.T) {
	store, host := fresh_host(t, "jwtnokey")
	if store == nil do return
	defer destroy_host(store, host, "jwtnokey")
	testing.expect(t, !db.store_has_token_key(store))
	_, ok := db.host_authenticate(host, "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ4In0.zz")
	testing.expect(t, !ok)
	_, ok = db.host_authenticate(host, "mt_0123")
	testing.expect(t, !ok)
	testing.expect(t, !db.store_has_token_key(store), "a refused bearer made a key")
	identity: db.Identity
	token := db.host_issue_jwt(host, identity, 60_000_000)
	defer delete(token)
	testing.expect(t, db.store_has_token_key(store))
}

// A credential's check says when it stops holding, so a connection that proved
// itself can be cut off then (AUDIT-16 NET-17).
@(test)
test_a_credential_says_when_it_expires :: proc(t: ^testing.T) {
	store, host := fresh_host(t, "jwtuntil")
	if store == nil do return
	defer destroy_host(store, host, "jwtuntil")
	host.now_us = 1_000_000_000_000
	identity: db.Identity
	opaque, err := db.host_issue_token(host, identity, 60_000_000)
	defer delete(opaque)
	testing.expect(t, db.error_ok(err))
	_, until, ok := db.host_authenticate_until(host, opaque)
	testing.expect(t, ok)
	testing.expect_value(t, until, host.now_us + 60_000_000)
	forever, forever_err := db.host_issue_token(host, identity, 0)
	defer delete(forever)
	testing.expect(t, db.error_ok(forever_err))
	_, never, forever_ok := db.host_authenticate_until(host, forever)
	testing.expect(t, forever_ok)
	testing.expect_value(t, never, i64(0))
	jwt := db.host_issue_jwt(host, identity, 60_000_000)
	defer delete(jwt)
	_, jwt_until, jwt_ok := db.host_authenticate_until(host, jwt)
	testing.expect(t, jwt_ok)
	testing.expect_value(t, jwt_until, host.now_us + 120_000_000)
}
