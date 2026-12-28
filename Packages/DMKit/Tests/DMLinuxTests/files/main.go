//go:build linux

// What a container's file system does, compared with Linux's. The same operations, picked by a seed, are done on a real Linux
// and in a container, and every line said about them has to be the same.
//
//	files tree <dir>                 makes the files both begin with (tree.go; on any system)
//	files run <dir> <seed> <count>   does <count> operations and says what each did
//	files state <dir>                everything there is
//	files put <path> <text>...       writes files, with the folders above them
//	files cat <path>...              reads them
//	files abilities <path>           /sys/fs/indium of the file system it is on
//	files greet <port> <name>        listens on a vsock port (vsock_linux.go)
//	files names <dir> <name>...      what making a file of each name says
//	files cut <path>                 maps a file, cuts it, and waits with it mapped until it is killed
//	files beyond <path>              reads what was cut off a file it has mapped (Linux ends the program there)
//	files fault                      reads where nothing is, and takes care of that
//	files pipes <dir>                what named pipes do (pipes.go)
//	files hashes                     hashes of many lengths, each from another place in memory
package main

import (
	"crypto/sha1"
	"crypto/sha256"
	"crypto/sha512"
	"fmt"
	"hash"
	"hash/crc32"
	"io"
	"math/rand"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

func main() {
	switch os.Args[1] {
	case "tree":
		tree(os.Args[2])
	case "run":
		seed, _ := strconv.ParseInt(os.Args[3], 10, 64)
		count, _ := strconv.Atoi(os.Args[4])
		(&run{dir: os.Args[2], pick: rand.New(rand.NewSource(seed)), open: map[int]*file{}}).all(count)
	case "state":
		state(os.Args[2])
	case "put":
		for i := 2; i+1 < len(os.Args); i += 2 {
			os.MkdirAll(filepath.Dir(os.Args[i]), 0755)
			if err := os.WriteFile(os.Args[i], []byte(os.Args[i+1]), 0644); err != nil {
				fmt.Println(err)
			}
		}
	case "cat":
		for _, path := range os.Args[2:] {
			text, err := os.ReadFile(path)
			if err != nil {
				text = []byte(code(err))
			}
			fmt.Printf("%s;", text)
		}
	case "cut":
		cut(os.Args[2])
	case "beyond":
		beyond(os.Args[2])
	case "fault":
		defer func() { fmt.Println("caught:", recover() != nil) }()
		fmt.Println(*(*int)(unsafe.Pointer(uintptr(len(os.Args)))))
	case "pipes":
		pipes(os.Args[2])
	case "pipe-end":
		pipeEnd(os.Args[2], os.Args[3])
	case "hashes":
		data := make([]byte, 4096)
		for i := range data {
			data[i] = byte((i*7 + i) >> 8)
		}
		for _, h := range []struct {
			name string
			make func() hash.Hash
		}{{"sha1", sha1.New}, {"sha256", sha256.New}, {"sha512", sha512.New}, {"crc32", func() hash.Hash { return crc32.NewIEEE() }},
			{"crc32c", func() hash.Hash { return crc32.New(crc32.MakeTable(crc32.Castagnoli)) }}} {
			all := h.make()
			for n := 0; n < 600; n++ {
				one := h.make()
				one.Write(data[n%17 : n%17+n*5])
				all.Write(one.Sum(nil))
			}
			fmt.Printf("%s %x\n", h.name, all.Sum(nil))
		}
	case "abilities":
		var st syscall.Stat_t
		if err := syscall.Stat(os.Args[2], &st); err != nil {
			fmt.Println(code(err))
			return
		}
		dir := fmt.Sprintf("/sys/fs/indium/%d:%d", st.Dev>>8&0xfff, st.Dev&0xff|st.Dev>>12&0xfff00)
		all, _ := os.ReadDir(dir)
		text := []string{}
		for _, e := range all {
			value, _ := os.ReadFile(filepath.Join(dir, e.Name()))
			text = append(text, e.Name()+"="+strings.TrimSuffix(string(value), "\n"))
		}
		fmt.Println(strings.Join(text, " "))
	case "greet":
		port, _ := strconv.Atoi(os.Args[2])
		fmt.Print(greet(uint32(port), os.Args[3]))
	case "names":
		for _, name := range os.Args[3:] {
			f, err := os.Create(filepath.Join(os.Args[2], name))
			f.Close()
			fmt.Printf("%s;", code(err))
		}
	}
}

func code(err error) string {
	if err == nil {
		return "ok"
	}
	if e, ok := err.(syscall.Errno); ok {
		return fmt.Sprint(int(e))
	}
	for _, inner := range []func() error{func() error { return err.(*os.PathError).Err }, func() error { return err.(*os.LinkError).Err }, func() error { return err.(*os.SyscallError).Err }} {
		var got error
		func() {
			defer func() { recover() }()
			got = inner()
		}()
		if got != nil {
			return code(got)
		}
	}
	return err.Error()
}

// Of two paths, when neither is good, each kernel may look at another one first.
func either(err error) string {
	if err == syscall.ENOENT || err == syscall.ENOTDIR || err == syscall.ENAMETOOLONG || err == syscall.ELOOP {
		return "no such path"
	}
	return code(err)
}

type file struct {
	fd    int
	name  string
	flags int
}

type run struct {
	dir  string
	pick *rand.Rand
	open map[int]*file
	next int
	held []*held
}

// A file that stays mapped while other things happen to it.
type held struct {
	fd int
	m  []byte
}

var names = []string{"a", "b", "c", "d", "e", "f0", "f1", "f100", "f2048", "f2049", "f4096", "f5000", "f65535", "f65536", "f65537", "f300000", "s1", "s2", "s3", "s4",
	"hard", "x", "y", "z", "new", "sp ace", "a:b", "A", "\u00e9", "e\u0301", "\xff\xfe", "aux.", "many", "empty", "007-with-a-rather-long-name", strings.Repeat("n", 255), strings.Repeat("n", 256)}

func (r *run) path() string {
	parts := []string{}
	for depth := r.pick.Intn(4); depth > 0; depth-- {
		parts = append(parts, []string{"a", "b", "c", "d", "e", "s2", "many", "empty", "x", ".."}[r.pick.Intn(10)])
	}
	parts = append(parts, names[r.pick.Intn(len(names))])
	// Never out of the folder.
	level := 0
	for i, p := range parts {
		if p == ".." {
			if level == 0 {
				parts[i] = "."
			} else {
				level--
			}
		} else if p == "s2" {
			level = 0 // a link: ".." after it is of where it leads, which is inside too
		} else {
			level++
		}
	}
	return strings.Join(parts, "/")
}

func (r *run) all(count int) {
	if err := syscall.Chdir(r.dir); err != nil {
		panic(err)
	}
	syscall.Umask(022)
	for i := 0; i < count; i++ {
		what, result := r.one()
		fmt.Printf("%d %s: %s\n", i, what, result)
	}
}

func (r *run) one() (string, string) {
	p, q := r.path(), r.path()
	size := []int{0, 1, 10, 3000, 4096, 60000, 65536, 70000, 200000}[r.pick.Intn(9)]
	seed := byte(r.pick.Intn(256))
	switch n := r.pick.Intn(100); {
	case n < 8:
		return fmt.Sprintf("mkdir %q", p), code(syscall.Mkdir(p, uint32([]int{0755, 0700, 02775}[r.pick.Intn(3)])))
	case n < 12:
		return fmt.Sprintf("rmdir %q", p), code(syscall.Rmdir(p))
	case n < 20:
		return fmt.Sprintf("unlink %q", p), code(syscall.Unlink(p))
	case n < 30:
		return fmt.Sprintf("rename %q %q", p, q), either(syscall.Rename(p, q))
	case n < 34:
		return fmt.Sprintf("link %q %q", p, q), either(syscall.Link(p, q))
	case n < 37:
		return fmt.Sprintf("symlink %q", p), code(syscall.Symlink([]string{"f100", "a", "x/y", "s1"}[r.pick.Intn(4)], p))
	case n < 40:
		buf := make([]byte, 100)
		n, err := syscall.Readlink(p, buf)
		return fmt.Sprintf("readlink %q", p), code(err) + " " + string(buf[:max(n, 0)])
	case n < 44:
		return fmt.Sprintf("chmod %q", p), code(syscall.Chmod(p, uint32([]int{0644, 0600, 04755, 0555}[r.pick.Intn(4)])))
	case n < 47:
		return fmt.Sprintf("lchown %q", p), code(syscall.Lchown(p, []int{0, 1000}[r.pick.Intn(2)], []int{0, 50}[r.pick.Intn(2)]))
	case n < 50:
		at := int64(r.pick.Intn(1 << 30))
		return fmt.Sprintf("utime %q", p), code(syscall.UtimesNano(p, []syscall.Timespec{{Sec: at}, {Sec: at, Nsec: 5000}}))
	case n < 53:
		return fmt.Sprintf("truncate %q %d", p, size), code(syscall.Truncate(p, int64(size)))
	case n < 58:
		return fmt.Sprintf("list %q", p), list(p)
	case n < 64:
		return fmt.Sprintf("stat %q", p), look(p)
	case n < 73:
		flags := []int{syscall.O_RDONLY, syscall.O_RDWR, syscall.O_RDWR | syscall.O_CREAT, syscall.O_WRONLY | syscall.O_CREAT | syscall.O_TRUNC,
			syscall.O_RDWR | syscall.O_CREAT | syscall.O_EXCL, syscall.O_RDWR | syscall.O_CREAT | syscall.O_APPEND, syscall.O_RDONLY | syscall.O_NOFOLLOW}[r.pick.Intn(7)]
		fd, err := syscall.Open(p, flags, uint32([]int{0644, 0600, 0444}[r.pick.Intn(3)]))
		if err == nil {
			if len(r.open) >= 8 {
				syscall.Close(fd)
			} else {
				r.next++
				r.open[r.next] = &file{fd, p, flags}
			}
		}
		return fmt.Sprintf("open %q %x", p, flags), code(err)
	case n < 82 && len(r.held) > 0:
		return r.withHeld(r.pick.Intn(len(r.held)), size, seed)
	default:
		if len(r.open) == 0 {
			return "nothing", "open"
		}
		keys := []int{}
		for k := range r.open {
			keys = append(keys, k)
		}
		sort.Ints(keys)
		k := keys[r.pick.Intn(len(keys))]
		if r.pick.Intn(8) == 0 {
			return fmt.Sprintf("hold #%d", k), r.hold(r.open[k])
		}
		return r.with(k, r.open[k], size, seed)
	}
}

func (r *run) hold(f *file) string {
	var st syscall.Stat_t
	if err := syscall.Fstat(f.fd, &st); err != nil || st.Size == 0 || st.Mode&syscall.S_IFMT != syscall.S_IFREG || f.flags&syscall.O_ACCMODE != syscall.O_RDWR || len(r.held) == 6 {
		return "not this one"
	}
	m, err := syscall.Mmap(f.fd, 0, int(st.Size), syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
	if err != nil {
		return code(err)
	}
	// A container takes a mapping that may be written to for a write: the time of the file is that of now.
	m[0]++
	fd, _ := syscall.Dup(f.fd)
	r.held = append(r.held, &held{fd, m})
	return fmt.Sprint(len(m))
}

// Something with a file that is mapped: what is seen there is always what is in the file.
func (r *run) withHeld(i int, size int, seed byte) (string, string) {
	h := r.held[i]
	var st syscall.Stat_t
	syscall.Fstat(h.fd, &st)
	there := min(int(st.Size), len(h.m))
	look := func() string {
		syscall.Fstat(h.fd, &st)
		there := min(int(st.Size), len(h.m))
		page := min((there+4095)/4096*4096, len(h.m))
		file := make([]byte, st.Size)
		n, _ := syscall.Pread(h.fd, file, 0)
		return fmt.Sprint(st.Size, " ", n, " ", sum(file), " ", sum(h.m[:there]), " ", sum(h.m[there:page]))
	}
	at := r.pick.Intn(100000)
	switch r.pick.Intn(6) {
	case 0:
		return fmt.Sprintf("look at map %d", i), look()
	case 1:
		if there == 0 {
			return fmt.Sprintf("write in map %d", i), "nothing there"
		}
		h.m[at%there] = seed
		return fmt.Sprintf("write in map %d", i), look()
	case 2:
		n, err := syscall.Pwrite(h.fd, content(size, seed), int64(at))
		return fmt.Sprintf("write %d at %d with map %d", size, at, i), fmt.Sprint(n, " ", code(err), " ", look())
	case 3, 4:
		err := syscall.Ftruncate(h.fd, int64(at))
		return fmt.Sprintf("cut to %d with map %d", at, i), code(err) + " " + look()
	default:
		text := look()
		syscall.Munmap(h.m)
		after := about(h.fd)
		syscall.Close(h.fd)
		r.held = append(r.held[:i], r.held[i+1:]...)
		return fmt.Sprintf("drop map %d", i), text + " " + after
	}
}

// Something with an open file.
func (r *run) with(k int, f *file, size int, seed byte) (string, string) {
	at := int64([]int{0, 5, 4000, 65530, 100000}[r.pick.Intn(5)])
	switch n := r.pick.Intn(20); {
	case n < 5:
		n, err := syscall.Write(f.fd, content(size, seed))
		return fmt.Sprintf("write #%d %d", k, size), fmt.Sprint(n, " ", code(err))
	case n < 7:
		n, err := syscall.Pwrite(f.fd, content(size, seed), at)
		return fmt.Sprintf("pwrite #%d %d at %d", k, size, at), fmt.Sprint(n, " ", code(err))
	case n < 9:
		buf := make([]byte, size)
		n, err := syscall.Pread(f.fd, buf, at)
		return fmt.Sprintf("pread #%d %d at %d", k, size, at), fmt.Sprint(n, " ", code(err), " ", sum(buf[:max(n, 0)]))
	case n < 11:
		buf := make([]byte, size)
		n, err := syscall.Read(f.fd, buf)
		return fmt.Sprintf("read #%d %d", k, size), fmt.Sprint(n, " ", code(err), " ", sum(buf[:max(n, 0)]))
	case n < 12:
		where, err := syscall.Seek(f.fd, at, r.pick.Intn(3))
		if err != nil {
			where = 0
		}
		var st syscall.Stat_t
		if syscall.Fstat(f.fd, &st) == nil && st.Mode&syscall.S_IFMT == syscall.S_IFDIR { // each file system has its own numbers there
			syscall.Seek(f.fd, 0, 0)
			return fmt.Sprintf("seek #%d", k), "a folder"
		}
		return fmt.Sprintf("seek #%d", k), fmt.Sprint(where, " ", code(err))
	case n < 13:
		return fmt.Sprintf("ftruncate #%d %d", k, size), code(syscall.Ftruncate(f.fd, int64(size)))
	case n < 14:
		return fmt.Sprintf("fchmod #%d", k), code(syscall.Fchmod(f.fd, uint32([]int{0644, 0600}[r.pick.Intn(2)])))
	case n < 15:
		return fmt.Sprintf("fsync #%d", k), code(syscall.Fsync(f.fd))
	case n < 16:
		return fmt.Sprintf("mmap #%d", k), mapped(f.fd, r.pick.Intn(2) == 0, seed)
	case n < 18:
		return fmt.Sprintf("fstat #%d", k), about(f.fd)
	default:
		err := syscall.Close(f.fd)
		delete(r.open, k)
		return fmt.Sprintf("close #%d", k), code(err)
	}
}

func sum(b []byte) string { return fmt.Sprintf("%x", sha256.Sum256(b))[:16] }

func describe(st *syscall.Stat_t) string {
	if st.Mode&syscall.S_IFMT == syscall.S_IFDIR { // its size and its links are the file system's own business
		return fmt.Sprintf("%o %d:%d", st.Mode, st.Uid, st.Gid)
	}
	set := ""
	if st.Mtim.Nsec == 5000 || st.Mtim.Sec < 1<<30 {
		set = fmt.Sprint(" ", st.Mtim.Sec, ".", st.Mtim.Nsec)
	}
	return fmt.Sprintf("%o %d:%d %d links %d%s", st.Mode, st.Uid, st.Gid, st.Size, st.Nlink, set)
}

func look(p string) string {
	var st syscall.Stat_t
	if err := syscall.Lstat(p, &st); err != nil {
		return code(err)
	}
	return describe(&st)
}

func about(fd int) string {
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return code(err)
	}
	return describe(&st)
}

func list(p string) string {
	all, err := os.ReadDir(p)
	if err != nil {
		return code(err)
	}
	text := []string{}
	for _, e := range all {
		text = append(text, fmt.Sprintf("%q", e.Name()))
	}
	return strings.Join(text, " ")
}

func mapped(fd int, shared bool, seed byte) string {
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil || st.Size == 0 || st.Mode&syscall.S_IFMT != syscall.S_IFREG {
		return "not a file"
	}
	flags, _, _ := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), syscall.F_GETFL, 0)
	if flags&syscall.O_ACCMODE == syscall.O_WRONLY {
		return "not to be read"
	}
	prot, kind := syscall.PROT_READ, syscall.MAP_PRIVATE
	if shared {
		kind = syscall.MAP_SHARED
	}
	if !shared || flags&syscall.O_ACCMODE == syscall.O_RDWR {
		prot |= syscall.PROT_WRITE
	}
	m, err := syscall.Mmap(fd, 0, int(st.Size), prot, kind)
	if err != nil {
		return code(err)
	}
	defer syscall.Munmap(m)
	before := sum(m)
	if prot&syscall.PROT_WRITE != 0 {
		m[len(m)/2] = seed
		syscall.Syscall(syscall.SYS_MSYNC, uintptr(unsafe.Pointer(&m[0])), uintptr(len(m)), syscall.MS_SYNC)
	}
	buf := make([]byte, len(m))
	n, err := syscall.Pread(fd, buf, 0)
	return fmt.Sprint(before, " then ", n, " ", code(err), " ", sum(buf[:max(n, 0)]))
}

func state(dir string) {
	os.Chdir(dir)
	filepath.Walk(".", func(path string, info os.FileInfo, err error) error {
		if err != nil {
			fmt.Printf("%q: %s\n", path, code(err))
			return nil
		}
		more := ""
		if info.Mode()&os.ModeSymlink != 0 {
			more, _ = os.Readlink(path)
		} else if info.Mode().IsRegular() {
			if f, err := os.Open(path); err != nil {
				more = code(err)
			} else {
				hash := sha256.New()
				io.Copy(hash, f)
				f.Close()
				more = fmt.Sprintf("%x", hash.Sum(nil))[:16]
			}
		}
		fmt.Printf("%q %s %s\n", path, look(path), more)
		return nil
	})
}
