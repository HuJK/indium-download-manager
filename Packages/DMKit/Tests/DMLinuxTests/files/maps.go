//go:build linux

package main

import (
	"fmt"
	"os"
	"runtime/debug"
	"syscall"
)

func shared(path string, size int) (int, []byte) {
	if err := os.WriteFile(path, content(size, 7), 0644); err != nil {
		panic(err)
	}
	fd, err := syscall.Open(path, syscall.O_RDWR, 0)
	if err != nil {
		panic(err)
	}
	m, err := syscall.Mmap(fd, 0, size, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
	if err != nil {
		panic(err)
	}
	return fd, m
}

func cut(path string) {
	fd, m := shared(path, 300000)
	syscall.Ftruncate(fd, 100000)
	syscall.Pwrite(fd, []byte("more"), 100000)
	fmt.Println(about(fd), sum(m[:100004]))
	for {
		syscall.Pause()
	}
}

func beyond(path string) {
	fd, m := shared(path, 300000)
	// Linux tells who touches it, by SIGBUS.
	debug.SetPanicOnFault(true)
	touch := func(at int, writes bool) (said string) {
		defer func() {
			if recover() != nil {
				said = "fault"
			}
		}()
		if writes {
			m[at] = 1
		}
		return fmt.Sprint(m[at])
	}
	fmt.Println(code(syscall.Ftruncate(fd, 100000)), touch(200000, false), touch(299999, false), touch(250000, true))
	fmt.Println("and goes on:", about(fd), sum(m[:100000]) == sum(content(300000, 7)[:100000]))
}
