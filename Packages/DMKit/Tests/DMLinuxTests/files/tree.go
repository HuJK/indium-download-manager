package main

import (
	"fmt"
	"os"
	"path/filepath"
)

func content(size int, seed byte) []byte {
	b := make([]byte, size)
	for i := range b {
		b[i] = byte(i*7) ^ byte(i>>8) ^ seed
	}
	return b
}

func tree(dir string) {
	must := func(err error) {
		if err != nil {
			panic(err)
		}
	}
	must(os.MkdirAll(dir, 0755))
	n := byte(0)
	for _, d := range []string{"", "a", "a/b", "a/b/c", "d", "d/e", "many", "empty"} {
		must(os.MkdirAll(filepath.Join(dir, d), 0755))
		for _, size := range []int{0, 1, 100, 2048, 2049, 4096, 5000, 65535, 65536, 65537, 300000} {
			if d == "empty" || d == "many" || (size > 5000 && len(d) > 1) {
				continue
			}
			n++
			must(os.WriteFile(filepath.Join(dir, d, fmt.Sprint("f", size)), content(size, n), 0644))
		}
	}
	for i := 0; i < 700; i++ {
		must(os.WriteFile(filepath.Join(dir, "many", fmt.Sprintf("%03d-with-a-rather-long-name", i)), content(i%50, byte(i)), 0600))
	}
	must(os.Symlink("f100", filepath.Join(dir, "s1")))
	must(os.Symlink("a/b", filepath.Join(dir, "s2")))
	must(os.Symlink("nowhere", filepath.Join(dir, "s3")))
	must(os.Symlink("../../f5000", filepath.Join(dir, "a/b/s4")))
	must(os.Link(filepath.Join(dir, "f4096"), filepath.Join(dir, "a/hard")))
	must(os.Chmod(filepath.Join(dir, "f1"), 0755))
	must(os.Chmod(filepath.Join(dir, "d/e"), 0700))
}
