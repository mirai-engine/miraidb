package engine

// The type registry: what the engine knows about each kind of value, in one
// table. A kind is added by adding it to Value_Kind and giving it its row here;
// the enumerated array below must name every kind, so a kind without a row
// does not compile. The procedures that answered these questions with a switch
// of their own (the kind's name, whether it is a number, its size on the wire,
// the PostgreSQL type a value of it is sent as) read the table instead.
//
// What a kind does (its arithmetic, its text, its encodings) lives with the
// kind (decimal.odin for Decimal); the switches over Value_Kind that remain
// are complete (no #partial), so the compiler lists each one a new kind must
// answer.

Type_Info :: struct {
	// name is the kind's name in messages (value_kind_name).
	name:      string,
	// numeric says the kind takes part in arithmetic and compares by value with
	// the other numbers (value_is_numeric).
	numeric:   bool,
	// wire_size is the bytes a value of the kind adds on the wire; 0 for a
	// variable-sized one, which value_wire_size measures.
	wire_size: u64,
	// pg_oid is the PostgreSQL type a value of the kind is described with when
	// no column says otherwise (pg_type_oid); 0 for an array, whose type
	// follows its elements.
	pg_oid:    u32,
}

@(rodata)
TYPE_REGISTRY := [Value_Kind]Type_Info {
	.Null       = {name = "null", wire_size = 1, pg_oid = 25},
	.Default    = {name = "default", wire_size = 1, pg_oid = 25},
	.Bool       = {name = "bool", wire_size = 1, pg_oid = 16},
	.Int        = {name = "int", numeric = true, wire_size = 8, pg_oid = 20},
	.Uint       = {name = "uint", numeric = true, wire_size = 8, pg_oid = 20},
	.Float      = {name = "float", numeric = true, wire_size = 8, pg_oid = 701},
	.String     = {name = "string", pg_oid = 25},
	.Bytes      = {name = "bytes", pg_oid = 17},
	.Timestamp  = {name = "timestamp", numeric = true, wire_size = 8, pg_oid = 1114},
	.Uuid       = {name = "uuid", wire_size = 16, pg_oid = 2950},
	.Array      = {name = "array", pg_oid = 0},
	.Product    = {name = "product", pg_oid = 25},
	.Int128     = {name = "int128", numeric = true, wire_size = 16, pg_oid = 25},
	.Uint128    = {name = "uint128", numeric = true, wire_size = 16, pg_oid = 25},
	.Duration   = {name = "duration", numeric = true, wire_size = 8, pg_oid = 1186},
	.Identity   = {name = "identity", wire_size = 32, pg_oid = 25},
	.Connection = {name = "connection", numeric = true, wire_size = 8, pg_oid = 25},
	.Decimal    = {name = "decimal", numeric = true, wire_size = 17, pg_oid = 1700},
}

type_info :: #force_inline proc "contextless" (kind: Value_Kind) -> Type_Info {
	return TYPE_REGISTRY[kind]
}
