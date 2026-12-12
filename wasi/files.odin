package wasi

import w "../wasmo"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"

// Filesystem access requires an explicit host preopen. Reject parent traversal
// and symlinks. The preopen must not be concurrently modified by an adversary.
@(private)
resolve :: proc(h: ^Host, fd: int, buf: []byte, p, n: int) -> (string, i32) {
	if fd != 3 || h.directory == "" { return "", 8 }
	if !valid(buf, p, n) { return "", 21 }
	path := string(buf[p:p + n])
	if path == "" || path[0] == '/' || strings.contains(path, "\x00") { return "", 76 }
	root := h.directory
	parts := strings.split(path, "/")
	defer delete(parts)
	for part, j in parts {
		if part == ".." { return "", 76 }
		if part == "" || part == "." { continue }
		next := fmt.aprintf("%s/%s", root, part)
		if root != h.directory { delete(root) }
		root = next
		info, e := os.lstat(root, context.allocator)
		if e == nil {
			os.file_info_delete(info, context.allocator)
			if info.type == .Symlink {
				delete(root)
				return "", 76
			}
		} else if j != len(parts) - 1 {
			delete(root)
			return "", 44
		}
	}
	if root == h.directory { return "", 76 }
	return root, 0
}

@(private)
file_kind :: proc(t: os.File_Type) -> byte {
	#partial switch t {
	case .Regular: return 4
	case .Directory: return 3
	case .Symlink: return 7
	case: return 0
	}
}

@(private)
path_call :: proc(h: ^Host, name: string, buf: []byte, a: [9]int, args: []w.Value) -> i32 {
	j := 1
	if name == "path_open" || name == "path_filestat_get" || name == "path_link" { j = 2 }
	path, errno := resolve(h, a[0], buf, a[j], a[j + 1])
	if errno != 0 { return errno }
	defer delete(path)
	switch name {
	case "path_open":
		if !valid(buf, a[8], 4) { return 21 }
		flags: os.File_Flags
		if args[5].bits & 2 != 0 { flags += {.Read} }
		if args[5].bits & 64 != 0 { flags += {.Write} }
		if a[4] & 1 != 0 { flags += {.Create} }
		if a[4] & 4 != 0 { flags += {.Excl} }
		if a[4] & 8 != 0 { flags += {.Trunc} }
		if a[7] & 1 != 0 { flags += {.Append} }
		if a[4] & 2 != 0 {
			info, e := os.stat(path, context.allocator)
			if e != nil { return 44 }
			defer os.file_info_delete(info, context.allocator)
			if info.type != .Directory { return 54 }
		}
		f, err := os.open(path, flags)
		if err != nil { return 44 }
		fd := 4
		for (fd in h.files) { fd += 1 }
		h.files[fd] = f
		put(buf, a[8], u64(fd))
	case "path_filestat_get":
		if !valid(buf, a[4], 64) { return 21 }
		info, e := os.stat(path, context.allocator)
		if e != nil { return 44 }
		defer os.file_info_delete(info, context.allocator)
		q := a[4]
		mem.zero_slice(buf[q:q + 64])
		put(buf, q, info.device, 8)
		put(buf, q + 8, u64(info.inode), 8)
		buf[q + 16] = file_kind(info.type)
		put(buf, q + 24, 1, 8)
		put(buf, q + 32, u64(info.size), 8)
		put(buf, q + 40, u64(time.to_unix_nanoseconds(info.access_time)), 8)
		put(buf, q + 48, u64(time.to_unix_nanoseconds(info.modification_time)), 8)
		put(buf, q + 56, u64(time.to_unix_nanoseconds(info.creation_time)), 8)
	case "path_create_directory": if os.make_directory(path) != nil { return 29 }
	case "path_remove_directory", "path_unlink_file":
		info, e := os.lstat(path, context.allocator)
		if e != nil { return 44 }
		defer os.file_info_delete(info, context.allocator)
		if (info.type == .Directory) != (name == "path_remove_directory") { return 28 }
		if os.remove(path) != nil { return 29 }
	case "path_rename", "path_link":
		k := j + 2
		dst, code := resolve(h, a[k], buf, a[k + 1], a[k + 2])
		if code != 0 { return code }
		defer delete(dst)
		if name == "path_rename" {
			if os.rename(path, dst) != nil { return 29 }
		} else if os.link(path, dst) != nil { return 29 }
	case: return 52
	}
	return 0
}

@(private)
readdir :: proc(h: ^Host, f: ^os.File, buf: []byte, a: [9]int, cookie: u64) -> i32 {
	if !valid(buf, a[1], a[2]) || !valid(buf, a[4], 4) { return 21 }
	entries: []os.File_Info
	err: os.Error
	if a[0] == 3 &&
	   h.directory !=
		   "" { entries, err = os.read_directory_by_path(h.directory, -1, context.allocator) } else if f != nil { entries, err = os.read_directory(f, -1, context.allocator) } else { return 8 }
	if err != nil { return 29 }
	defer os.file_info_slice_delete(entries, context.allocator)
	data := buf[a[1]:a[1] + a[2]]
	used := 0
	for info, j in entries {
		if u64(j) < cookie { continue }
		header: [24]byte
		put(header[:], 0, u64(j + 1), 8)
		put(header[:], 8, u64(info.inode), 8)
		put(header[:], 16, u64(len(info.name)))
		header[20] = file_kind(info.type)
		used += copy(data[used:], header[:])
		used += copy(data[used:], transmute([]byte)info.name)
		if used == len(data) { break }
	}
	put(buf, a[4], u64(used))
	return 0
}
