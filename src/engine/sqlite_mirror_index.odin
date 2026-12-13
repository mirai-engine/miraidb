package engine

// Patching the b-trees of the mirrored file in place. An index (D4): a commit's
// changes to a table become, for each of its indexes, the entries the old rows
// leave and the entries the new rows take. Each one is removed or inserted
// where it sorts, a page that overflows is split in two, and a leaf left empty
// gives its place back to its neighbours, so the file is written in the pages
// the commit touched instead of each index built again from every row. A
// table's own tree is the same editor keyed by rowid (`intkey`): its interior
// cells are separators rather than entries, which is all that differs.

import "core:mem"
import "core:mem/virtual"

// Ix_Cell is one cell of a page being edited: an index entry, or in a table's
// tree a row (leaf) or a separator (interior).
@(private)
Ix_Cell :: struct {
	child:    int,     // interior only: the page left of the cell
	body:     []u8,    // the cell past the child pointer, as stored
	overflow: int,     // first overflow page, 0 when the payload is all local
	values:   []Value, // an index entry decoded, once it was compared
	rowid:    i64,     // a table's tree: the row's rowid, or the separator's key
}

// Ix_Page is one page of an index b-tree as the edit sees it.
@(private)
Ix_Page :: struct {
	page:  int,
	leaf:  bool,
	cells: [dynamic]Ix_Cell,
	right: int, // interior only: the right-most child
	dirty: bool,
}

// Ix_Step is one page of the way from the root to an entry, and the child the
// way took from it (or the entry's slot on the last page).
@(private)
Ix_Step :: struct {
	page: ^Ix_Page,
	slot: int,
}

@(private)
Ix_Tree :: struct {
	m:      ^Sqlite_Mirror,
	root:   int,
	order:  ^Sqlite_Index_Order,
	pages:  map[int]^Ix_Page,
	alloc:  mem.Allocator,
	ok:     bool,
	intkey: bool, // a table's tree, keyed by rowid
}

// ix_load reads one page of the tree, once.
@(private)
ix_load :: proc(t: ^Ix_Tree, page_no: int) -> ^Ix_Page {
	if p, found := t.pages[page_no]; found do return p
	data := mirror_page(t.m, page_no)
	kinds := t.intkey ? [2]u8{5, 13} : [2]u8{2, 10}
	if data == nil || page_no == 1 || (data[0] != kinds[0] && data[0] != kinds[1]) {
		// A page of the tree that is not one (past the end, page 1, another
		// kind of page) is damage SQLite refuses to write over: the commit
		// fails instead of rewriting the file whole without it (SQF-9).
		t.m.damaged = true
		t.ok = false
		return nil
	}
	p := new(Ix_Page, t.alloc)
	p.page = page_no
	p.leaf = data[0] == kinds[1]
	header := p.leaf ? 8 : 12
	count := int(sqlite_be16(data, 3))
	if !p.leaf do p.right = int(sqlite_be32(data, 8))
	p.cells = make([dynamic]Ix_Cell, 0, count + 2, t.alloc)
	usable := t.m.usable
	for i in 0 ..< count {
		at := int(sqlite_be16(data, header + 2 * i))
		cell: Ix_Cell
		if !p.leaf {
			if at + 4 > usable {
				t.ok = false
				return nil
			}
			cell.child = int(sqlite_be32(data, at))
			at += 4
		}
		if t.intkey && !p.leaf {
			// A separator: the largest rowid of the subtree left of it.
			key, key_used := sqlite_varint(data, at)
			if key_used == 0 || at + key_used > usable {
				t.ok = false
				return nil
			}
			cell.rowid = i64(key)
			cell.body = make([]u8, key_used, t.alloc)
			copy(cell.body, data[at:at + key_used])
			append(&p.cells, cell)
			continue
		}
		size, used := sqlite_varint(data, at)
		if t.intkey {
			// A row: its payload's size, then its rowid, then the payload.
			rowid, rowid_used := sqlite_varint(data, at + used)
			local := sqlite_local_size(int(size), usable, true)
			spill := local < int(size)
			start := at + used + rowid_used
			end := start + local + (spill ? 4 : 0)
			if used == 0 || rowid_used == 0 || end > usable {
				t.ok = false
				return nil
			}
			cell.rowid = i64(rowid)
			cell.body = make([]u8, end - at, t.alloc)
			copy(cell.body, data[at:end])
			if spill do cell.overflow = int(sqlite_be32(data, start + local))
			append(&p.cells, cell)
			continue
		}
		local := sqlite_local_size(int(size), usable, false)
		spill := local < int(size)
		end := at + used + local + (spill ? 4 : 0)
		if used == 0 || end > usable {
			t.ok = false
			return nil
		}
		cell.body = make([]u8, end - at, t.alloc)
		copy(cell.body, data[at:end])
		if spill do cell.overflow = int(sqlite_be32(data, at + used + local))
		append(&p.cells, cell)
	}
	t.pages[page_no] = p
	return p
}

// ix_values decodes one entry: its local part plus its overflow chain.
@(private)
ix_values :: proc(t: ^Ix_Tree, cell: ^Ix_Cell) -> []Value {
	if cell.values != nil do return cell.values
	size, used := sqlite_varint(cell.body, 0)
	payload := cell.body[used:]
	if cell.overflow != 0 {
		local := sqlite_local_size(int(size), t.m.usable, false)
		whole := make([]u8, int(size), t.alloc)
		copy(whole, cell.body[used:used + local])
		have := local
		page_no := cell.overflow
		for have < int(size) && page_no != 0 {
			data := mirror_page(t.m, page_no)
			if data == nil do break
			take := min(t.m.usable - 4, int(size) - have)
			copy(whole[have:have + take], data[4:4 + take])
			have += take
			page_no = int(sqlite_be32(data, 0))
		}
		if have < int(size) {
			t.ok = false
			return nil
		}
		payload = whole
	} else {
		payload = payload[:min(len(payload), int(size))]
	}
	values, ok := sqlite_record(payload, t.alloc)
	if !ok {
		t.ok = false
		return nil
	}
	cell.values = values
	return values
}

// ix_search finds where key sorts on a page: the first entry not below it, and
// whether that entry is the key.
@(private)
ix_search :: proc(t: ^Ix_Tree, p: ^Ix_Page, key: []Value) -> (slot: int, found: bool) {
	lo, hi := 0, len(p.cells)
	for lo < hi {
		mid := (lo + hi) / 2
		values := ix_values(t, &p.cells[mid])
		if !t.ok do return 0, false
		if sqlite_entry_compare(values, key, t.order) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(p.cells) {
		values := ix_values(t, &p.cells[lo])
		if !t.ok do return 0, false
		found = sqlite_entry_compare(values, key, t.order) == 0
	}
	return lo, found
}

// ix_child is the page a step goes down to.
@(private)
ix_child :: proc(p: ^Ix_Page, slot: int) -> int {
	return slot < len(p.cells) ? p.cells[slot].child : p.right
}

@(private)
ix_set_child :: proc(p: ^Ix_Page, slot: int, page: int) {
	if slot < len(p.cells) {
		p.cells[slot].child = page
	} else {
		p.right = page
	}
	p.dirty = true
}

// ix_descend walks from the root toward key: to the entry itself when the tree
// holds it, else to the leaf slot it would take.
@(private)
ix_descend :: proc(t: ^Ix_Tree, key: []Value, path: ^[dynamic]Ix_Step) -> (found: bool) {
	clear(path)
	page_no := t.root
	for depth := 0; depth < 32; depth += 1 {
		p := ix_load(t, page_no)
		if p == nil do return false
		slot, hit := ix_search(t, p, key)
		if !t.ok do return false
		append(path, Ix_Step{page = p, slot = slot})
		if hit || p.leaf do return hit
		page_no = ix_child(p, slot)
	}
	t.ok = false
	return false
}

@(private)
ix_cell_size :: proc(p: ^Ix_Page, cell: Ix_Cell) -> int {
	return len(cell.body) + (p.leaf ? 0 : 4) + 2
}

@(private)
ix_fits :: proc(t: ^Ix_Tree, p: ^Ix_Page) -> bool {
	total := p.leaf ? 8 : 12
	for cell in p.cells do total += ix_cell_size(p, cell)
	return total <= t.m.usable
}

// ix_new_page takes a page for the tree; it is written with the rest.
@(private)
ix_new_page :: proc(t: ^Ix_Tree, leaf: bool) -> ^Ix_Page {
	page_no := mirror_alloc_page(t.m)
	if page_no == 0 {
		t.ok = false
		return nil
	}
	p := new(Ix_Page, t.alloc)
	p.page = page_no
	p.leaf = leaf
	p.cells = make([dynamic]Ix_Cell, 0, 8, t.alloc)
	p.dirty = true
	t.pages[page_no] = p
	return p
}

// ix_release puts a page back on the free list, staged first as it was so
// the journal holds it.
@(private)
ix_release :: proc(t: ^Ix_Tree, page_no: int) {
	data := mirror_page(t.m, page_no)
	if data == nil || !mirror_stage(t.m, page_no, data) || !mirror_free_page(t.m, page_no) {
		t.ok = false
	}
}

@(private)
ix_free_page :: proc(t: ^Ix_Tree, p: ^Ix_Page) {
	delete_key(&t.pages, p.page)
	ix_release(t, p.page)
}

// ix_free_overflow lets an entry's overflow chain go, the entry leaving the
// tree.
@(private)
ix_free_overflow :: proc(t: ^Ix_Tree, cell: Ix_Cell) {
	page_no := cell.overflow
	for guard := 0; page_no != 0 && guard < 1 << 20; guard += 1 {
		data := mirror_page(t.m, page_no)
		if data == nil {
			t.ok = false
			return
		}
		next := int(sqlite_be32(data, 0))
		ix_release(t, page_no)
		page_no = next
	}
}

// ix_split splits path's page `level` in two when it no longer fits: the
// entries left of the middle go to a new page, the middle entry moves up into
// the parent, and the page keeps the rest under the parent's pointer it had. A
// root that splits first moves its entries to a new child, so the root page
// (the number sqlite_master holds) stays. `append` keeps the left page as
// full as it goes, which is what a tree filled in order wants.
@(private)
ix_split :: proc(t: ^Ix_Tree, path: ^[dynamic]Ix_Step, level: int, appending: bool) {
	for k := level; k >= 0 && t.ok; {
		p := path[k].page
		if ix_fits(t, p) do return
		parent: ^Ix_Page
		slot := 0
		if k == 0 {
			// The root's entries go down one level.
			moved := ix_new_page(t, p.leaf)
			if moved == nil do return
			moved.cells, p.cells = p.cells, make([dynamic]Ix_Cell, 0, 8, t.alloc)
			moved.right = p.right
			p.leaf = false
			p.right = moved.page
			p.dirty = true
			parent = p
			p = moved
		} else {
			parent = path[k - 1].page
			slot = path[k - 1].slot
		}
		n := len(p.cells)
		header := p.leaf ? 8 : 12
		sizes := make([]int, n, t.alloc)
		total := 0
		for cell, i in p.cells {
			sizes[i] = ix_cell_size(p, cell)
			total += sizes[i]
		}
		if t.intkey && p.leaf {
			// A table's leaf splits between two rows: every row stays on a leaf,
			// and the parent learns the left page with its largest rowid. A row
			// can fill most of a page by itself (its local part is up to the
			// page less 35 bytes), so two pages may not hold the rows around
			// it: the left one then takes all it can, and what is left splits
			// again.
			cut, most := -1, -1
			left := header
			for i in 1 ..< n {
				left += sizes[i - 1]
				if left > t.m.usable do break
				most = i
				if header + total - (left - header) > t.m.usable do continue
				cut = i
				if !appending && left >= header + total / 2 do break
			}
			if cut < 0 do cut = most
			if cut < 1 {
				t.ok = false
				return
			}
			left_page := ix_new_page(t, true)
			if left_page == nil do return
			for i in 0 ..< cut do append(&left_page.cells, p.cells[i])
			rest := make([dynamic]Ix_Cell, 0, n - cut + 4, t.alloc)
			for i in cut ..< n do append(&rest, p.cells[i])
			p.cells = rest
			p.dirty = true
			mirror_list_insert(&parent.cells, slot, ix_separator(t, left_page.page, left_page.cells[cut - 1].rowid))
			parent.dirty = true
			if k == 0 {
				// The root's rows went down to `p`, its right-most child.
				if !ix_fits(t, p) {
					again := make([dynamic]Ix_Step, 0, 2, t.alloc)
					append(&again, Ix_Step{page = parent, slot = len(parent.cells)}, Ix_Step{page = p})
					ix_split(t, &again, 1, appending)
				}
				return
			}
			// The page is now right of the one it gave its first rows to.
			path[k - 1].slot = slot + 1
			if !ix_fits(t, p) do continue
			k -= 1
			continue
		}
		if n < 3 {
			t.ok = false
			return
		}
		// The middle: the left page takes entries while it fits (to about half,
		// or all it can when appending), the right one the rest.
		middle := -1
		left := header
		for i in 1 ..< n - 1 {
			left += sizes[i - 1]
			right := header + total - (left - header) - sizes[i]
			if left > t.m.usable do break
			if right > t.m.usable do continue
			middle = i
			if !appending && left >= header + total / 2 do break
		}
		if middle < 0 {
			t.ok = false
			return
		}
		left_page := ix_new_page(t, p.leaf)
		if left_page == nil do return
		for i in 0 ..< middle do append(&left_page.cells, p.cells[i])
		up := p.cells[middle]
		if !p.leaf do left_page.right = up.child
		up.child = left_page.page
		rest := make([dynamic]Ix_Cell, 0, n - middle + 4, t.alloc)
		for i in middle + 1 ..< n do append(&rest, p.cells[i])
		p.cells = rest
		p.dirty = true
		mirror_list_insert(&parent.cells, slot, up)
		parent.dirty = true
		if k == 0 do return // the root now holds one entry and two children
		k -= 1
	}
}

// ix_insert puts a cell where its entry sorts. The cell is new (its payload
// split onto overflow pages already) or one moved from elsewhere in the tree.
@(private)
ix_insert :: proc(t: ^Ix_Tree, key: []Value, cell: Ix_Cell, path: ^[dynamic]Ix_Step) {
	if ix_descend(t, key, path) || !t.ok {
		t.ok = false // the entry is in the tree already
		return
	}
	last := len(path) - 1
	leaf := path[last].page
	slot := path[last].slot
	placed := cell
	placed.child = 0
	placed.values = key
	mirror_list_insert(&leaf.cells, slot, placed)
	leaf.dirty = true
	appending := slot == len(leaf.cells) - 1
	for step in path[:last] do if step.slot != len(step.page.cells) do appending = false
	ix_split(t, path, last, appending)
}

// ix_reinsert puts an entry that left a page back into the tree.
@(private)
ix_reinsert :: proc(t: ^Ix_Tree, cell: ^Ix_Cell, path: ^[dynamic]Ix_Step) {
	values := ix_values(t, cell)
	if !t.ok do return
	ix_insert(t, values, cell^, path)
}

// ix_drop_empty takes an empty leaf (not the root) out of the tree: the entry
// beside its pointer leaves the parent with it and goes back in through the
// root, and a parent left with no entry merges with a sibling (ix_merge_lone).
@(private)
ix_drop_empty :: proc(t: ^Ix_Tree, path: ^[dynamic]Ix_Step) {
	last := len(path) - 1
	if last < 1 do return
	leaf := path[last].page
	parent := path[last - 1].page
	slot := path[last - 1].slot
	n := len(parent.cells)
	if n == 0 {
		t.ok = false
		return
	}
	moved: Ix_Cell
	if slot < n {
		moved = parent.cells[slot]
		mirror_list_remove(&parent.cells, slot)
	} else {
		moved = parent.cells[n - 1]
		parent.right = moved.child
		mirror_list_remove(&parent.cells, n - 1)
	}
	parent.dirty = true
	ix_free_page(t, leaf)
	// The parent's own way up, for when it is left with no entry.
	above := make([]Ix_Step, last - 1, t.alloc)
	copy(above, path[:last - 1])
	// A table's separator is no row: it goes with the pointer. An index's
	// interior cell is an entry, and goes back into the tree.
	if !t.intkey do ix_reinsert(t, &moved, path)
	if !t.ok || len(parent.cells) > 0 do return
	ix_merge_lone(t, above, parent)
}

// ix_merge_lone folds an interior page left with no entry, only its right-most
// child, into the tree. Skipping it would put the leaves under it one level
// above the others (SQLite's integrity_check: "Child page depth differs"), so
// it merges with a sibling instead: the entry between the two comes down from
// the grandparent into the sibling, beside the lone child. The sibling may
// split; the grandparent, one entry short, may be left with none in turn. The
// root, left with none, takes its one child's entries.
@(private)
ix_merge_lone :: proc(t: ^Ix_Tree, above_in: []Ix_Step, lone: ^Ix_Page) {
	above := above_in
	p := lone
	for t.ok && !p.leaf && len(p.cells) == 0 {
		if len(above) == 0 {
			child := ix_load(t, p.right)
			if child == nil do return
			p.leaf = child.leaf
			p.cells = child.cells
			p.right = child.right
			p.dirty = true
			ix_free_page(t, child)
			return
		}
		g := above[len(above) - 1]
		grand := g.page
		slot := g.slot
		if len(grand.cells) == 0 {
			t.ok = false
			return
		}
		only := p.right
		path := make([dynamic]Ix_Step, 0, len(above) + 1, t.alloc)
		for step in above[:len(above) - 1] do append(&path, step)
		sibling: ^Ix_Page
		if slot > 0 {
			// The left sibling takes the entry and, right of it, the lone child.
			down := grand.cells[slot - 1]
			sibling = ix_load(t, down.child)
			if sibling == nil || sibling.leaf {
				t.ok = false
				return
			}
			down.child = sibling.right
			append(&sibling.cells, down)
			sibling.right = only
			mirror_list_remove(&grand.cells, slot - 1)
			ix_set_child(grand, slot - 1, sibling.page)
			append(&path, Ix_Step{page = grand, slot = slot - 1})
		} else {
			// The right sibling takes the entry first, left of its own.
			down := grand.cells[0]
			sibling = ix_load(t, ix_child(grand, 1))
			if sibling == nil || sibling.leaf {
				t.ok = false
				return
			}
			down.child = only
			mirror_list_insert(&sibling.cells, 0, down)
			mirror_list_remove(&grand.cells, 0)
			append(&path, Ix_Step{page = grand, slot = 0})
		}
		sibling.dirty = true
		grand.dirty = true
		ix_free_page(t, p)
		append(&path, Ix_Step{page = sibling, slot = 0})
		ix_split(t, &path, len(path) - 1, false)
		p = grand
		above = above[:len(above) - 1]
	}
}

// ix_delete takes an entry out of the tree. An entry on an interior page is
// replaced by the one before it, the last of its left subtree.
@(private)
ix_delete :: proc(t: ^Ix_Tree, key: []Value, path: ^[dynamic]Ix_Step) {
	if !ix_descend(t, key, path) {
		t.ok = false // the entry is not in the tree
		return
	}
	last := len(path) - 1
	p := path[last].page
	slot := path[last].slot
	gone := p.cells[slot]
	if p.leaf {
		mirror_list_remove(&p.cells, slot)
		p.dirty = true
		ix_free_overflow(t, gone)
		if len(p.cells) == 0 && last > 0 do ix_drop_empty(t, path)
		return
	}
	// The entry before it, from the right-most leaf of its left subtree.
	page_no := gone.child
	for depth := 0; ; depth += 1 {
		q := ix_load(t, page_no)
		if q == nil || depth > 32 {
			t.ok = false
			return
		}
		if q.leaf {
			if len(q.cells) == 0 {
				t.ok = false
				return
			}
			before := pop(&q.cells)
			q.dirty = true
			before.child = gone.child
			p.cells[slot] = before
			p.dirty = true
			ix_free_overflow(t, gone)
			key_before := ix_values(t, &p.cells[slot])
			if !t.ok do return
			// The interior page may no longer fit with its new entry.
			resize(path, last + 1)
			ix_split(t, path, last, false)
			if !t.ok || len(q.cells) > 0 do return
			// The leaf it came from is empty: find its way again, the split
			// may have moved the entry above it.
			if !ix_descend(t, key_before, path) do t.ok = false
			if !t.ok do return
			for {
				step := path[len(path) - 1]
				if step.page.leaf do break
				next := ix_load(t, ix_child(step.page, step.slot))
				if next == nil do return
				append(path, Ix_Step{page = next, slot = len(next.cells)})
			}
			if path[len(path) - 1].page != q {
				t.ok = false
				return
			}
			ix_drop_empty(t, path)
			return
		}
		page_no = q.right
	}
}

// ix_separator is a table tree's interior cell: a child and the largest rowid
// under it.
@(private)
ix_separator :: proc(t: ^Ix_Tree, child: int, key: i64) -> Ix_Cell {
	buffer := make([dynamic]u8, 0, 9, t.alloc)
	sqlite_put_varint(&buffer, u64(key))
	return Ix_Cell{child = child, rowid = key, body = buffer[:]}
}

// ix_row_descend walks a table's tree to the leaf slot of a rowid: down the
// first child whose separator is not below it, else the right-most one.
@(private)
ix_row_descend :: proc(t: ^Ix_Tree, rowid: i64, path: ^[dynamic]Ix_Step) -> (found: bool) {
	clear(path)
	page_no := t.root
	for depth := 0; depth < 32; depth += 1 {
		p := ix_load(t, page_no)
		if p == nil do return false
		lo, hi := 0, len(p.cells)
		for lo < hi {
			mid := (lo + hi) / 2
			if p.cells[mid].rowid < rowid {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		append(path, Ix_Step{page = p, slot = lo})
		if p.leaf do return lo < len(p.cells) && p.cells[lo].rowid == rowid
		page_no = ix_child(p, lo)
	}
	t.ok = false
	return false
}

// ix_row_put writes a row into a table's tree: in place of the row under the
// same rowid, or where the rowid sorts. `payload` is the record.
@(private)
ix_row_put :: proc(t: ^Ix_Tree, rowid: i64, payload: []u8, path: ^[dynamic]Ix_Step) {
	overflow := make([dynamic]int, 0, 1, t.alloc)
	local, split_ok := mirror_split_payload(t.m, payload, true, &overflow)
	if !split_ok {
		t.ok = false
		return
	}
	buffer := make([dynamic]u8, 0, len(local) + 18, t.alloc)
	sqlite_put_varint(&buffer, u64(len(payload)))
	sqlite_put_varint(&buffer, u64(rowid))
	append(&buffer, ..local)
	delete(local, t.m.alloc)
	cell := Ix_Cell{body = buffer[:], rowid = rowid}
	if len(overflow) > 0 do cell.overflow = overflow[0]
	found := ix_row_descend(t, rowid, path)
	if !t.ok do return
	last := len(path) - 1
	leaf := path[last].page
	slot := path[last].slot
	if found {
		ix_free_overflow(t, leaf.cells[slot])
		leaf.cells[slot] = cell
	} else {
		mirror_list_insert(&leaf.cells, slot, cell)
	}
	leaf.dirty = true
	appending := !found && slot == len(leaf.cells) - 1
	for step in path[:last] do if step.slot != len(step.page.cells) do appending = false
	ix_split(t, path, last, appending)
}

// ix_row_delete takes a row out of a table's tree; a leaf left empty leaves the
// tree with its pointer.
@(private)
ix_row_delete :: proc(t: ^Ix_Tree, rowid: i64, path: ^[dynamic]Ix_Step) {
	if !ix_row_descend(t, rowid, path) {
		t.ok = false // the row is not in the tree
		return
	}
	last := len(path) - 1
	p := path[last].page
	slot := path[last].slot
	gone := p.cells[slot]
	mirror_list_remove(&p.cells, slot)
	p.dirty = true
	ix_free_overflow(t, gone)
	if len(p.cells) == 0 && last > 0 do ix_drop_empty(t, path)
}

// ix_write stages every page the edit changed.
@(private)
ix_write :: proc(t: ^Ix_Tree) {
	block := make([]u8, t.m.page_size, t.alloc)
	for page_no, p in t.pages {
		if !p.dirty do continue
		for i in 0 ..< len(block) do block[i] = 0
		header := p.leaf ? 8 : 12
		if t.intkey {
			block[0] = p.leaf ? 13 : 5
		} else {
			block[0] = p.leaf ? 10 : 2
		}
		count := len(p.cells)
		content := t.m.usable
		for cell, i in p.cells {
			size := len(cell.body) + (p.leaf ? 0 : 4)
			content -= size
			if content < header + 2 * count {
				t.ok = false
				return
			}
			at := content
			if !p.leaf {
				mirror_put_be32(block, at, u32(cell.child))
				at += 4
			}
			copy(block[at:at + len(cell.body)], cell.body)
			block[header + 2 * i] = u8(content >> 8)
			block[header + 2 * i + 1] = u8(content)
		}
		block[3] = u8(count >> 8)
		block[4] = u8(count)
		stored := content == 65536 ? 0 : content
		block[5] = u8(stored >> 8)
		block[6] = u8(stored)
		if !p.leaf do mirror_put_be32(block, 8, u32(p.right))
		if !mirror_stage(t.m, page_no, block) {
			t.ok = false
			return
		}
	}
}

// Mirror_Index_Edit is one entry a commit takes out of an index or puts in.
@(private)
Mirror_Index_Edit :: struct {
	remove: bool,
	key:    []Value,
}

// mirror_index_key is a row's entry in an index: its key parts and its rowid,
// or nothing when a partial index leaves the row out.
@(private)
mirror_index_key :: proc(table: ^Table, index: ^Index_Schema, position: int, plain: bool, values: []Value, rowid: i64, alloc: mem.Allocator) -> (key: []Value, included: bool) {
	if !plain && !index_row_included(table, position, values) do return nil, false
	key = make([]Value, len(index.columns) + 1, alloc)
	if plain {
		for column, part in index.columns {
			if column >= 0 && column < len(values) do key[part] = values[column]
		}
	} else {
		parts := index_part_values(table, position, values, alloc)
		copy(key, parts)
	}
	key[len(index.columns)] = value_int(rowid)
	return key, true
}

// mirror_patch_indexes brings each index of a table the commit wrote up to it
// in place: per change, the entry of the row it replaced leaves and the entry
// of the row it wrote comes in, unless the two are the same entry.
@(private)
mirror_patch_indexes :: proc(store: ^Store, m: ^Sqlite_Mirror, entry: ^Mirror_Table, changes: ^Commit_Changes) -> bool {
	if len(entry.indexes) == 0 do return true
	if changes == nil do return false
	table, known := store.tables[entry.name]
	if !known do return false
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return false
	defer virtual.arena_destroy(&arena)
	alloc := virtual.arena_allocator(&arena)
	column := mirror_rowid_column(table.schema)
	for name, k in entry.indexes {
		master: ^Mirror_Master_Row
		for &row in m.master {
			if row.kind == "index" && row.name == name do master = &row
		}
		index, found := sqlite_index_by_name(&table.schema, entry.index_names[k])
		if master == nil || !found || len(index.columns) == 0 do return false
		position, has_position := table_index_position(table, index.name)
		plain := index_is_plain(index) || !has_position
		order := sqlite_index_order(table, index, master.sql, store, alloc)
		edits := make([dynamic]Mirror_Index_Edit, 0, 8, alloc)
		for op, i in changes.ops {
			if op.name != entry.name do continue
			old: []Value
			if op.kind == .Update || op.kind == .Delete {
				if i >= len(changes.old) || changes.old[i] == nil do return false
				old = changes.old[i]
			}
			old_key, new_key: []Value
			has_old, has_new: bool
			if old != nil {
				rowid, keyed := mirror_row_rowid(table.schema, column, op.row_id, old)
				if !keyed do return false
				old_key, has_old = mirror_index_key(table, &index, position, plain, old, rowid, alloc)
			}
			if op.kind == .Insert || op.kind == .Update {
				rowid, keyed := mirror_row_rowid(table.schema, column, op.row_id, op.values)
				if !keyed do return false
				new_key, has_new = mirror_index_key(table, &index, position, plain, op.values, rowid, alloc)
			}
			if has_old && has_new && sqlite_entry_compare(old_key, new_key, &order) == 0 {
				// Identical bytes too: a key part may compare equal under its
				// collation and still be written differently.
				same := true
				for value, part in old_key {
					if !value_identical(value, new_key[part]) do same = false
				}
				if same do continue
			}
			if has_old do append(&edits, Mirror_Index_Edit{remove = true, key = old_key})
			if has_new do append(&edits, Mirror_Index_Edit{key = new_key})
		}
		if len(edits) == 0 do continue
		t := Ix_Tree{m = m, root = master.root, order = &order, alloc = alloc, ok = true}
		t.pages = make(map[int]^Ix_Page, 16, alloc)
		path := make([dynamic]Ix_Step, 0, 8, alloc)
		// Every entry that leaves first, then every one that comes in: an entry
		// may come back under the rowid another change moved away from.
		for edit in edits {
			if !edit.remove do continue
			ix_delete(&t, edit.key, &path)
			if !t.ok do return false
		}
		for edit in edits {
			if edit.remove do continue
			payload := sqlite_encode_record(edit.key, -1, alloc)
			if payload == nil do return false
			overflow := make([dynamic]int, 0, 1, alloc)
			local, split_ok := mirror_split_payload(m, payload, false, &overflow)
			if !split_ok do return false
			buffer := make([dynamic]u8, 0, len(local) + 9, alloc)
			sqlite_put_varint(&buffer, u64(len(payload)))
			append(&buffer, ..local)
			delete(local, m.alloc)
			cell := Ix_Cell{body = buffer[:]}
			if len(overflow) > 0 do cell.overflow = overflow[0]
			ix_insert(&t, edit.key, cell, &path)
			if !t.ok do return false
		}
		ix_write(&t)
		if !t.ok do return false
		store.mirror_index_patches += len(edits)
	}
	return true
}
