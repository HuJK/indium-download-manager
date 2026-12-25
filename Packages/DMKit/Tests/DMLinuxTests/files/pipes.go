//go:build linux

package main

import (
	"crypto/sha256"
	"fmt"
	"io"
	"os"
	"os/exec"
	"syscall"
	"time"
	"unsafe"
)

const (
	fdR  = syscall.O_RDONLY
	fdW  = syscall.O_WRONLY
	fdRW = syscall.O_RDWR
	nb   = syscall.O_NONBLOCK
)

type pollFd struct {
	fd      int32
	events  int16
	revents int16
}

// IN 1, OUT 4, ERR 8, HUP 16
func ready(fd int) string {
	p := pollFd{fd: int32(fd), events: 5}
	var now syscall.Timespec
	syscall.Syscall6(syscall.SYS_PPOLL, uintptr(unsafe.Pointer(&p)), 1, uintptr(unsafe.Pointer(&now)), 0, 0, 0)
	return fmt.Sprint(p.revents)
}

func pending(fd int) string {
	var n int32
	_, _, e := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), syscall.TIOCINQ, uintptr(unsafe.Pointer(&n)))
	return fmt.Sprint(n, " ", int(e))
}

func get(fd, size int) string {
	buf := make([]byte, size)
	n, err := syscall.Read(fd, buf)
	text := string(buf[:max(n, 0)])
	if len(text) > 20 {
		text = sum([]byte(text))
	}
	return fmt.Sprintf("%d %s %q", n, code(err), text)
}

func put(fd int, data []byte) string {
	n, err := syscall.Write(fd, data)
	return fmt.Sprint(n, " ", code(err))
}

func pipes(dir string) {
	syscall.Umask(022)
	say := func(what string, results ...string) { fmt.Println(what+":", results) }
	open := func(p string, flags int) int {
		fd, err := syscall.Open(p, flags, 0)
		if err != nil {
			say("  open "+fmt.Sprintf("%x", flags), code(err))
		}
		return fd
	}
	if err := syscall.Chdir(dir); err != nil {
		panic(err)
	}
	say("make", code(syscall.Mkfifo("p", 0640)), code(syscall.Mkfifo("p", 0640)), look("p"))

	say("only one that writes")
	open("p", fdW|nb)
	r := open("p", fdR|nb)
	say("only one that reads", get(r, 10), ready(r), pending(r))
	w := open("p", fdW|nb)
	say("both", get(r, 10), ready(r), ready(w), about(r))
	say("written", put(w, []byte("hello")), ready(r), pending(r), get(r, 2), get(r, 10), get(r, 10))
	say("of the wrong end", put(r, []byte("x")), get(w, 1))
	say("nothing", put(w, nil), get(r, 0))
	put(w, []byte("last"))
	syscall.Close(w)
	say("hung up", ready(r), get(r, 10), ready(r), get(r, 10))
	w = open("p", fdW)
	say("another one writes", ready(r), get(r, 10), put(w, []byte("again")), get(r, 10))
	w2 := open("p", fdW)
	syscall.Close(w)
	say("one of two hung up", ready(r), get(r, 10))
	syscall.Close(r)
	say("nobody reads", ready(w2), put(w2, []byte("x")))
	r = open("p", fdR)
	say("again somebody", ready(w2), put(w2, []byte("y")), get(r, 10))

	say("what does not go")
	_, err := syscall.Seek(r, 0, 1)
	_, err2 := syscall.Pread(r, make([]byte, 1), 0)
	_, err3 := syscall.Pwrite(w2, make([]byte, 1), 0)
	_, err4 := syscall.Mmap(r, 0, 4096, syscall.PROT_READ, syscall.MAP_SHARED)
	say("  seek, pread, pwrite, mmap, ftruncate, truncate", code(err), code(err2), code(err3), code(err4), code(syscall.Ftruncate(w2, 5)), code(syscall.Truncate("p", 5)))
	syscall.Close(r)
	syscall.Close(w2)

	say("one for both")
	both := open("p", fdRW)
	say("  alone", ready(both), put(both, []byte("mine")), ready(both), get(both, 10))
	syscall.SetNonblock(both, true)
	total := 0
	for {
		n, err := syscall.Write(both, content(4096, byte(total>>12)))
		if err != nil {
			say("  full", fmt.Sprint(total), code(err), ready(both), pending(both), put(both, []byte("x")))
			break
		}
		total += n
	}
	say("  a little room", get(both, 4096), ready(both), put(both, content(5000, 9)), pending(both))
	put(both, []byte("lost"))
	syscall.Close(both)
	r = open("p", fdR|nb)
	say("  everybody left", pending(r), get(r, 10))
	syscall.Close(r)

	say("names")
	both = open("p", fdRW|nb)
	say("  link, rename", code(syscall.Link("p", "q")), code(syscall.Rename("p", "p2")))
	other := open("q", fdRW|nb)
	say("  the same", put(both, []byte("one")), get(other, 10))
	syscall.Unlink("q")
	syscall.Unlink("p2")
	say("  without a name", put(other, []byte("two")), get(both, 10), about(both))
	syscall.Close(both)
	syscall.Close(other)
	syscall.Mkfifo("p2", 0600)
	r = open("p2", fdR|nb)
	say("  a new one", get(r, 10), look("p2"))
	syscall.Close(r)

	// Who opens waits for the other end.
	say("waiting")
	for _, first := range []int{fdR, fdW} {
		opened := make(chan int)
		go func() { opened <- open("p2", first) }()
		early := "waits"
		select {
		case <-opened:
			early = "did not wait"
		case <-time.After(100 * time.Millisecond):
		}
		second := open("p2", fdR+fdW-first)
		fd := <-opened
		if first == fdR {
			say("  one that reads", early, put(second, []byte("in time")), get(fd, 10))
		} else {
			say("  one that writes", early, put(fd, []byte("in time")), get(second, 10))
		}
		syscall.Close(second)
		syscall.Close(fd)
	}
	both = open("p2", fdRW)
	got := make(chan string)
	go func() { got <- get(both, 10) }()
	time.Sleep(50 * time.Millisecond)
	put(both, []byte("later"))
	say("  a read", <-got)
	syscall.Close(both)

	// Another process, killed while it waits: with the pipe as it was then.
	self, _ := os.Executable()
	child := exec.Command(self, "pipe-end", "open", "p2")
	child.Start()
	time.Sleep(100 * time.Millisecond)
	child.Process.Kill()
	say("killed", fmt.Sprint(child.Wait()))
	open("p2", fdW|nb)

	// Much more than it holds, through two processes, with and without a poller.
	for _, how := range []string{"read", "poll"} {
		child = exec.Command(self, "pipe-end", how, "p2")
		child.Stdout = os.Stdout
		child.Start()
		var out io.WriteCloser
		if how == "read" {
			out = os.NewFile(uintptr(open("p2", fdW)), "p2")
		} else {
			out, _ = os.OpenFile("p2", os.O_WRONLY, 0)
		}
		hash := sha256.New()
		for i := 0; i < 60; i++ {
			part := content([]int{1, 4096, 100000, 65536, 3}[i%5], byte(i))
			hash.Write(part)
			if n, err := out.Write(part); n != len(part) || err != nil {
				say("  short", fmt.Sprint(n), code(err))
			}
		}
		out.Close()
		say("much, "+how, fmt.Sprint(child.Wait()), fmt.Sprintf("%x", hash.Sum(nil))[:16])
	}

	// Several that write a page at most: never mixed.
	r = open("p2", fdR|nb)
	syscall.SetNonblock(r, false)
	const writers, each = 4, 200
	keep := open("p2", fdW)
	for i := 0; i < writers; i++ {
		go func() {
			fd := open("p2", fdW)
			for k := 0; k < each; k++ {
				line := make([]byte, 1000)
				for j := range line {
					line[j] = byte(i)
				}
				syscall.Write(fd, line)
			}
			syscall.Close(fd)
		}()
	}
	mixed := 0
	in := os.NewFile(uintptr(r), "p2")
	for k := 0; k < writers*each; k++ {
		line := make([]byte, 1000)
		io.ReadFull(in, line)
		for _, c := range line {
			if c != line[0] {
				mixed++
				break
			}
		}
	}
	say("mixed", fmt.Sprint(mixed))
	syscall.Close(keep)
	in.Close()
	say("left", list("."), look("p2"))
}

func pipeEnd(how, path string) {
	var in io.ReadCloser
	if how == "poll" {
		fd, _ := syscall.Open(path, fdR|nb, 0)
		// Until somebody writes it says it is at its end.
		for ready(fd) == "0" {
			time.Sleep(time.Millisecond)
		}
		in = os.NewFile(uintptr(fd), path)
	} else {
		fd, _ := syscall.Open(path, fdR, 0)
		in = os.NewFile(uintptr(fd), path)
	}
	hash := sha256.New()
	n, err := io.Copy(hash, in)
	fmt.Println("  arrived", n, err, fmt.Sprintf("%x", hash.Sum(nil))[:16])
}
