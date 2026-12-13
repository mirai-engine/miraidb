package engine

// A SQLite file with auto_vacuum keeps a pointer-map: pages that say, for
// every other page, what it is (a root, a b-tree page, the first or a later
// page of an overflow chain, a free page) and which page points at it, so
// that vacuuming can move a page and fix its parent. Its roots come first:
// pages 3 up to the largest root (header offset 52) are roots or pointer-map
// pages, which is what lets SQLite move the last page of the file.
//
// The writer lays a file out without one (sqlite_file_image), and
// sqlite_autovacuum_layout renumbers that image: page 1 stays, the
// pointer-map pages take their places, the roots follow, then every other
// page in its order; each pointer is rewritten, and the map filled in. The
// engine used to drop auto_vacuum from a file it wrote whole (SQF-5).

import "core:mem"

@(private)
PTRMAP_ROOTPAGE :: 1
@(private)
PTRMAP_BTREE :: 5
@(private)
PTRMAP_OVERFLOW1 :: 3
@(private)
PTRMAP_OVERFLOW2 :: 4

// Av_Slot is a 4-byte page number in the old image: at `offset` of page
// `page`.
@(private)
Av_Slot :: struct {
	page:   int,
	offset: int,
}

// Av_Entry is what the pointer-map says of one old page.
@(private)
Av_Entry :: struct {
	kind:   u8,
	parent: int, // an old page number, 0 for a root
}

@(private)
Av_Walk :: struct {
	image:     []u8,
	page_size: int,
	usable:    int,
	count:     int,
	slots:     [dynamic]Av_Slot,
	entries:   map[int]Av_Entry,
	// roots are the old root pages in sqlite_master's order; root_slots where
	// sqlite_master's records hold them, with the width of the integer.
	roots:      [dynamic]int,
	root_slots: [dynamic]Av_Root_Slot,
	ok:         bool,
}

@(private)
Av_Root_Slot :: struct {
	page:   int,
	offset: int,
	width:  int,
}

@(private)
av_page :: proc(w: ^Av_Walk, page: int) -> []u8 {
	if page < 1 || page > w.count do return nil
	return w.image[(page - 1) * w.page_size:page * w.page_size]
}

@(private)
av_be32 :: proc(data: []u8, at: int) -> int {
	return int(data[at]) << 24 | int(data[at + 1]) << 16 | int(data[at + 2]) << 8 | int(data[at + 3])
}

@(private)
av_put32 :: proc(data: []u8, at: int, value: int) {
	data[at] = u8(value >> 24)
	data[at + 1] = u8(value >> 16)
	data[at + 2] = u8(value >> 8)
	data[at + 3] = u8(value)
}

// av_local is how much of a payload of `size` bytes stays in its cell, by
// SQLite's rule for a table leaf (`table`) or an index page.
@(private)
av_local :: proc(w: ^Av_Walk, size: int, table: bool) -> int {
	u := w.usable
	x := table ? u - 35 : (u - 12) * 64 / 255 - 23
	if size <= x do return size
	m := (u - 12) * 32 / 255 - 23
	k := m + (size - m) % (u - 4)
	return k <= x ? k : m
}

// av_chain records an overflow chain that starts at `first`, hung from page
// `owner`.
@(private)
av_chain :: proc(w: ^Av_Walk, owner: int, first: int) {
	parent := owner
	kind := u8(PTRMAP_OVERFLOW1)
	page := first
	for page != 0 {
		if page in w.entries || av_page(w, page) == nil {
			w.ok = false
			return
		}
		w.entries[page] = Av_Entry{kind = kind, parent = parent}
		append(&w.slots, Av_Slot{page = page, offset = 0})
		parent = page
		kind = PTRMAP_OVERFLOW2
		page = av_be32(av_page(w, page), 0)
	}
}

// av_tree walks one b-tree from `page`, recording every page's entry and
// every pointer's place. `master` says it is sqlite_master's, whose leaf
// records give the roots.
@(private)
av_tree :: proc(w: ^Av_Walk, page: int, parent: int, master: bool) {
	if !w.ok do return
	data := av_page(w, page)
	if data == nil || (parent != 0 && page in w.entries) {
		w.ok = false
		return
	}
	if parent != 0 do w.entries[page] = Av_Entry{kind = PTRMAP_BTREE, parent = parent}
	base := page == 1 ? 100 : 0
	kind := data[base]
	count := int(data[base + 3]) << 8 | int(data[base + 4])
	interior := kind == 2 || kind == 5
	header := base + (interior ? 12 : 8)
	for i in 0 ..< count {
		at := int(data[header + i * 2]) << 8 | int(data[header + i * 2 + 1])
		if at + 4 > len(data) {
			w.ok = false
			return
		}
		cursor := at
		if interior {
			append(&w.slots, Av_Slot{page = page, offset = at})
			cursor += 4
		}
		switch kind {
		case 5:
			// A table's interior cell is a child and a key: no payload.
		case 13, 10, 2:
			size, used := sqlite_varint(data, cursor)
			if used == 0 {
				w.ok = false
				return
			}
			cursor += used
			if kind == 13 {
				_, key_used := sqlite_varint(data, cursor)
				cursor += key_used
			}
			local := av_local(w, int(size), kind == 13)
			if local < int(size) {
				if cursor + local + 4 > len(data) {
					w.ok = false
					return
				}
				append(&w.slots, Av_Slot{page = page, offset = cursor + local})
				av_chain(w, page, av_be32(data, cursor + local))
			}
			if master && kind == 13 do av_master_root(w, page, data, cursor, local)
		case:
			w.ok = false
			return
		}
		if interior do av_tree(w, av_be32(data, at), page, master)
	}
	if interior {
		append(&w.slots, Av_Slot{page = page, offset = base + 8})
		av_tree(w, av_be32(data, base + 8), page, master)
	}
}

// av_master_root reads a sqlite_master record from its cell: its fourth
// column is the root page, which the renumbering rewrites in place.
@(private)
av_master_root :: proc(w: ^Av_Walk, page: int, data: []u8, payload: int, local: int) {
	header_len, used := sqlite_varint(data, payload)
	if used == 0 do return
	at := payload + used
	body := payload + int(header_len)
	widths := [10]int{0, 1, 2, 3, 4, 6, 8, 8, 0, 0}
	for column in 0 ..< 4 {
		serial, serial_used := sqlite_varint(data, at)
		if serial_used == 0 do return
		at += serial_used
		width := 0
		if serial < 10 do width = widths[serial]
		if serial >= 12 do width = int((serial - 12) / 2)
		if column == 3 {
			if serial < 1 || serial > 6 || body + width > payload + local {
				// A root kept past the cell or not an integer: no tree.
				if serial != 0 do w.ok = false
				return
			}
			root := 0
			for b in 0 ..< width do root = root << 8 | int(data[body + b])
			if root <= 1 do return
			append(&w.roots, root)
			append(&w.root_slots, Av_Root_Slot{page = page, offset = body, width = width})
			return
		}
		body += width
	}
}

// sqlite_autovacuum_layout is `image` with a pointer-map: `incremental` sets
// auto_vacuum=INCREMENTAL rather than FULL. The image has no free pages, as
// the writer makes it.
sqlite_autovacuum_layout :: proc(image: []u8, page_size: int, incremental: bool, alloc := context.allocator) -> ([]u8, Error) {
	usable := page_size - int(image[20])
	w := Av_Walk {
		image     = image,
		page_size = page_size,
		usable    = usable,
		count     = len(image) / page_size,
		entries   = make(map[int]Av_Entry, 64, context.temp_allocator),
		ok        = true,
	}
	w.slots = make([dynamic]Av_Slot, 0, 64, context.temp_allocator)
	w.roots = make([dynamic]int, 0, 8, context.temp_allocator)
	w.root_slots = make([dynamic]Av_Root_Slot, 0, 8, context.temp_allocator)
	// sqlite_master first: it names the roots.
	av_tree(&w, 1, 0, true)
	for root in w.roots {
		if root in w.entries {
			w.ok = false
			break
		}
		w.entries[root] = Av_Entry{kind = PTRMAP_ROOTPAGE}
		av_tree(&w, root, 0, false)
	}
	if !w.ok do return nil, errf(.Internal, "the file the writer made does not read back for its pointer-map")
	// The writer's free pages (the page sqlite_master's root left when it
	// moved to page 1) go: a FULL file keeps none past its commit.
	free := make(map[int]bool, 4, context.temp_allocator)
	for trunk := av_be32(image, 32); trunk != 0; {
		data := av_page(&w, trunk)
		if data == nil || trunk in free do return nil, errf(.Internal, "the written file's free list does not read back")
		free[trunk] = true
		for i in 0 ..< av_be32(data, 4) do free[av_be32(data, 8 + i * 4)] = true
		trunk = av_be32(data, 0)
	}
	// The new numbers: page 1, then the roots, then the rest, each skipping
	// the pointer-map's pages (page 2 and every usable/5 + 1 after it).
	per_map := usable / 5
	is_map :: proc(page, per_map: int) -> bool {
		return page >= 2 && (page - 2) % (per_map + 1) == 0
	}
	renumber := make(map[int]int, w.count, context.temp_allocator)
	renumber[1] = 1
	next := 2
	take :: proc(next: ^int, per_map: int) -> int {
		for is_map(next^, per_map) do next^ += 1
		page := next^
		next^ += 1
		return page
	}
	largest_root := 0
	for root in w.roots {
		renumber[root] = take(&next, per_map)
		largest_root = renumber[root]
	}
	for old in 2 ..= w.count {
		if old in renumber || old in free do continue
		if !(old in w.entries) do return nil, errf(.Internal, "page %d of the written file belongs to no tree", old)
		renumber[old] = take(&next, per_map)
	}
	total := next - 1
	out := make([]u8, total * page_size, alloc)
	for old, new in renumber {
		copy(out[(new - 1) * page_size:new * page_size], image[(old - 1) * page_size:old * page_size])
	}
	// Every page number the old pages held, in the new pages.
	for slot in w.slots {
		new_page := renumber[slot.page]
		at := (new_page - 1) * page_size + slot.offset
		old_value := av_be32(out, at)
		if old_value == 0 do continue
		av_put32(out, at, renumber[old_value])
	}
	for slot in w.root_slots {
		new_page := renumber[slot.page]
		at := (new_page - 1) * page_size + slot.offset
		old_root := 0
		for b in 0 ..< slot.width do old_root = old_root << 8 | int(out[at + b])
		new_root := renumber[old_root]
		if slot.width < 8 && new_root >= 1 << uint(slot.width * 8 - 1) {
			mem.zero_slice(out)
			delete(out, alloc)
			return nil, errf(.Sql_Unsupported, "too many tables for an auto_vacuum file this writer lays out")
		}
		for b in 0 ..< slot.width do out[at + b] = u8(new_root >> uint((slot.width - 1 - b) * 8))
	}
	// The pointer-map itself.
	for old, new in renumber {
		if new == 1 do continue
		entry := w.entries[old]
		map_page := new - (new - 2) % (per_map + 1)
		at := (map_page - 1) * page_size + 5 * (new - map_page - 1)
		out[at] = entry.kind
		av_put32(out, at + 1, entry.parent == 0 ? 0 : renumber[entry.parent])
	}
	// The header: the page count, the largest root, and the mode.
	av_put32(out, 28, total)
	av_put32(out, 32, 0)
	av_put32(out, 36, 0)
	// A file with no table says 1, as SQLite's does: a zero there is a file
	// without auto_vacuum.
	av_put32(out, 52, max(largest_root, 1))
	av_put32(out, 64, incremental ? 1 : 0)
	return out, ERROR_NONE
}
