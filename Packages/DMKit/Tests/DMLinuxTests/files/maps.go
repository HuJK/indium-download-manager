//go:build linux

package main

import (
	"fmt"
	"os"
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
	fmt.Println(code(syscall.Ftruncate(fd, 100000)), m[200000], m[299999])
	m[250000] = 1
	fmt.Println("and goes on:", about(fd), sum(m[:100000]) == sum(content(300000, 7)[:100000]))
}
