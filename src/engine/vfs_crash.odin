package engine

// Crash simulation.
//
// A Crash_Vfs keeps files in memory as the memory VFS does, and also what a disk
// would still hold after the machine stopped: each file's contents as of its
// last sync, and each directory's entries as of its last sync_dir. Armed with a
// step, it takes an image of that disk right before its nth mutating operation
// (write, truncate, sync, remove, rename, directory sync, or an open that
// creates or truncates), and the workload carries on unaware. The image is a
// plain memory VFS a store reopens, which is how a test asks: had the power
// gone at this step, does the database open, and does it hold every commit that
// was confirmed before it?

import "core:slice"
import "core:strings"
import "core:sync"

// Crash_Mode is what survives the crash.
Crash_Mode :: enum u8 {
	// Process: the program died and the operating system did not, so every
	// write and every directory change is there.
	Process,
	// Power: only what was synced survives: a file's synced contents, under the
	// names its directory held when it was last synced.
	Power,
	// Power_Meta: synced contents under the current names. File systems that
	// journal their metadata often keep a rename or a create whose data never
	// reached the disk: the file is there, empty or short.
	Power_Meta,
	// Torn: as Power_Meta, but each file also keeps the first half of what it
	// gained since its last sync, a write cut short by the power.
	Torn,
}

@(private)
Crash_Node :: struct {
	data:    [dynamic]u8,
	durable: [dynamic]u8,
}

Crash_Vfs :: struct {
	names:      map[string]^Crash_Node, // the live directory entries
	durable:    map[string]^Crash_Node, // the entries as of each directory's last sync
	nodes:      [dynamic]^Crash_Node,
	steps:      u64, // mutating operations so far
	image_at:   u64, // the step an image is taken before; zero: none
	image_mode: Crash_Mode,
	image:      ^Vfs,
	mutex:      sync.Recursive_Mutex,
}

@(private)
Vfs_Crash_File :: struct {
	vfs:      ^Crash_Vfs,
	node:     ^Crash_Node,
	position: int,
	writable: bool,
}

// crash_step counts one mutating operation, taking the image first when this
// is the armed step.
@(private)
crash_step :: proc(inner: ^Crash_Vfs) {
	inner.steps += 1
	if inner.image_at != 0 && inner.steps == inner.image_at && inner.image == nil {
		inner.image = crash_image(inner, inner.image_mode)
	}
}

// crash_image builds the disk a crash in `mode` leaves, as a memory VFS.
@(private)
crash_image :: proc(inner: ^Crash_Vfs, mode: Crash_Mode) -> ^Vfs {
	image := vfs_memory_new()
	files := &(cast(^Memory_Vfs)image.data).files
	entries := mode == .Power ? inner.durable : inner.names
	for name, node in entries {
		contents: []u8
		switch mode {
		case .Process:
			contents = node.data[:]
		case .Power, .Power_Meta:
			contents = node.durable[:]
		case .Torn:
			contents = node.durable[:]
			if len(node.data) > len(node.durable) {
				keep := len(node.durable) + (len(node.data) - len(node.durable)) / 2
				contents = node.data[:keep]
			}
		}
		files[strings.clone(name)] = slice.clone(contents)
	}
	return image
}

@(private)
vfs_crash_open :: proc(vfs: ^Vfs, path: string, mode: Vfs_Mode) -> (^Vfs_File, Error) {
	inner := cast(^Crash_Vfs)vfs.data
	sync.recursive_mutex_lock(&inner.mutex)
	defer sync.recursive_mutex_unlock(&inner.mutex)
	node, exists := inner.names[path]
	if !exists && .Create not_in mode do return nil, errf(.Io, "no such file: %s", path)
	if (.Create in mode && !exists) || .Trunc in mode do crash_step(inner)
	if !exists {
		node = new(Crash_Node)
		append(&inner.nodes, node)
		inner.names[strings.clone(path)] = node
	}
	if .Trunc in mode do clear(&node.data)
	file := new(Vfs_File)
	file.ops = vfs.ops
	file.vfs = vfs
	entry := new(Vfs_Crash_File)
	entry.vfs = inner
	entry.node = node
	entry.writable = .Write in mode
	file.data = entry
	return file, ERROR_NONE
}

@(private)
vfs_crash_close :: proc(file: ^Vfs_File) {
	free(file.data)
	free(file)
}

@(private)
vfs_crash_read :: proc(file: ^Vfs_File, buffer: []u8) -> (int, Error) {
	entry := cast(^Vfs_Crash_File)file.data
	sync.recursive_mutex_lock(&entry.vfs.mutex)
	defer sync.recursive_mutex_unlock(&entry.vfs.mutex)
	data := entry.node.data[:]
	if entry.position >= len(data) do return 0, ERROR_NONE
	take := copy(buffer, data[entry.position:])
	entry.position += take
	return take, ERROR_NONE
}

@(private)
vfs_crash_write :: proc(file: ^Vfs_File, data: []u8) -> (int, Error) {
	entry := cast(^Vfs_Crash_File)file.data
	if !entry.writable do return 0, errf(.Permission_Denied, "file is not open for writing")
	sync.recursive_mutex_lock(&entry.vfs.mutex)
	defer sync.recursive_mutex_unlock(&entry.vfs.mutex)
	crash_step(entry.vfs)
	node := entry.node
	end := entry.position + len(data)
	if end > len(node.data) do resize(&node.data, end)
	copy(node.data[entry.position:end], data)
	entry.position = end
	return len(data), ERROR_NONE
}

@(private)
vfs_crash_seek :: proc(file: ^Vfs_File, offset: i64) -> (i64, Error) {
	entry := cast(^Vfs_Crash_File)file.data
	if offset < 0 do return 0, errf(.Invalid_Argument, "negative offset")
	entry.position = int(offset)
	return offset, ERROR_NONE
}

@(private)
vfs_crash_truncate :: proc(file: ^Vfs_File, size: i64) -> Error {
	entry := cast(^Vfs_Crash_File)file.data
	if size < 0 do return errf(.Invalid_Argument, "negative size")
	sync.recursive_mutex_lock(&entry.vfs.mutex)
	defer sync.recursive_mutex_unlock(&entry.vfs.mutex)
	crash_step(entry.vfs)
	resize(&entry.node.data, int(size))
	return ERROR_NONE
}

@(private)
vfs_crash_sync :: proc(file: ^Vfs_File) -> Error {
	entry := cast(^Vfs_Crash_File)file.data
	sync.recursive_mutex_lock(&entry.vfs.mutex)
	defer sync.recursive_mutex_unlock(&entry.vfs.mutex)
	crash_step(entry.vfs)
	node := entry.node
	resize(&node.durable, len(node.data))
	copy(node.durable[:], node.data[:])
	return ERROR_NONE
}

@(private)
vfs_crash_size :: proc(file: ^Vfs_File) -> i64 {
	entry := cast(^Vfs_Crash_File)file.data
	sync.recursive_mutex_lock(&entry.vfs.mutex)
	defer sync.recursive_mutex_unlock(&entry.vfs.mutex)
	return i64(len(entry.node.data))
}

@(private)
vfs_crash_remove :: proc(vfs: ^Vfs, path: string) -> Error {
	inner := cast(^Crash_Vfs)vfs.data
	sync.recursive_mutex_lock(&inner.mutex)
	defer sync.recursive_mutex_unlock(&inner.mutex)
	crash_step(inner)
	if key, _, found := crash_take(&inner.names, path); found do delete(key)
	return ERROR_NONE
}

@(private)
vfs_crash_rename :: proc(vfs: ^Vfs, from, to: string) -> Error {
	inner := cast(^Crash_Vfs)vfs.data
	sync.recursive_mutex_lock(&inner.mutex)
	defer sync.recursive_mutex_unlock(&inner.mutex)
	if from not_in inner.names do return errf(.Io, "no such file: %s", from)
	crash_step(inner)
	key, node, _ := crash_take(&inner.names, from)
	delete(key)
	if old_key, _, found := crash_take(&inner.names, to); found do delete(old_key)
	inner.names[strings.clone(to)] = node
	return ERROR_NONE
}

// vfs_crash_sync_dir makes the directory's live entries its durable ones.
@(private)
vfs_crash_sync_dir :: proc(vfs: ^Vfs, path: string) -> Error {
	inner := cast(^Crash_Vfs)vfs.data
	sync.recursive_mutex_lock(&inner.mutex)
	defer sync.recursive_mutex_unlock(&inner.mutex)
	crash_step(inner)
	gone := make([dynamic]string, context.temp_allocator)
	for name in inner.durable {
		if vfs_parent(name) == path && name not_in inner.names do append(&gone, name)
	}
	for name in gone {
		key, _, _ := crash_take(&inner.durable, name)
		delete(key)
	}
	for name, node in inner.names {
		if vfs_parent(name) != path do continue
		if _, had := inner.durable[name]; had {
			inner.durable[name] = node
		} else {
			inner.durable[strings.clone(name)] = node
		}
	}
	return ERROR_NONE
}

@(private)
crash_take :: proc(names: ^map[string]^Crash_Node, path: string) -> (string, ^Crash_Node, bool) {
	if path not_in names do return "", nil, false
	key, node := delete_key(names, path)
	return key, node, true
}

@(private)
vfs_crash_ops := Vfs_Ops {
	open     = vfs_crash_open,
	close    = vfs_crash_close,
	read     = vfs_crash_read,
	write    = vfs_crash_write,
	seek     = vfs_crash_seek,
	truncate = vfs_crash_truncate,
	sync     = vfs_crash_sync,
	size     = vfs_crash_size,
	remove   = vfs_crash_remove,
	rename   = vfs_crash_rename,
	sync_dir = vfs_crash_sync_dir,
}

// vfs_crash_new builds an empty crash-simulating file system.
vfs_crash_new :: proc() -> ^Vfs {
	inner := new(Crash_Vfs)
	inner.names = make(map[string]^Crash_Node)
	inner.durable = make(map[string]^Crash_Node)
	vfs := new(Vfs)
	vfs.ops = &vfs_crash_ops
	vfs.data = inner
	return vfs
}

// vfs_crash_arm takes an image in `mode` right before the `step`th mutating
// operation from now on; zero disarms. Arming drops an image not yet taken.
vfs_crash_arm :: proc(vfs: ^Vfs, step: u64, mode: Crash_Mode) {
	inner := cast(^Crash_Vfs)vfs.data
	sync.recursive_mutex_lock(&inner.mutex)
	defer sync.recursive_mutex_unlock(&inner.mutex)
	inner.image_at = step == 0 ? 0 : inner.steps + step
	inner.image_mode = mode
}

// vfs_crash_steps is how many mutating operations the file system has seen.
vfs_crash_steps :: proc(vfs: ^Vfs) -> u64 {
	inner := cast(^Crash_Vfs)vfs.data
	sync.recursive_mutex_lock(&inner.mutex)
	defer sync.recursive_mutex_unlock(&inner.mutex)
	return inner.steps
}

// vfs_crash_take_image hands over the image the armed step took, nil when the
// workload ended before reaching it. The caller destroys it with
// vfs_memory_destroy.
vfs_crash_take_image :: proc(vfs: ^Vfs) -> ^Vfs {
	inner := cast(^Crash_Vfs)vfs.data
	sync.recursive_mutex_lock(&inner.mutex)
	defer sync.recursive_mutex_unlock(&inner.mutex)
	image := inner.image
	inner.image = nil
	return image
}

// vfs_crash_now is the image a crash in `mode` would leave at this moment.
vfs_crash_now :: proc(vfs: ^Vfs, mode: Crash_Mode) -> ^Vfs {
	inner := cast(^Crash_Vfs)vfs.data
	sync.recursive_mutex_lock(&inner.mutex)
	defer sync.recursive_mutex_unlock(&inner.mutex)
	return crash_image(inner, mode)
}

vfs_crash_destroy :: proc(vfs: ^Vfs) {
	if vfs == nil || vfs.data == nil do return
	inner := cast(^Crash_Vfs)vfs.data
	for name in inner.names do delete(name)
	for name in inner.durable do delete(name)
	delete(inner.names)
	delete(inner.durable)
	for node in inner.nodes {
		delete(node.data)
		delete(node.durable)
		free(node)
	}
	delete(inner.nodes)
	if inner.image != nil do vfs_memory_destroy(inner.image)
	free(inner)
	free(vfs)
}
