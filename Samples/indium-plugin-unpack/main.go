// 下載後解壓縮: an engine area in WebAssembly (GOOS=wasip1 GOARCH=wasm). The app fetches the archive
// with a delegated transfer (so it keeps downloading in the background); this module then unpacks
// it into the task folder (/task, WASI preview 1) and reports the files.
//
// .gz (one file), .tar.gz / .tgz, .tar and .zip. Entries keep their folders; when an archive does
// not have one top folder of its own, its entries go into a folder named after the archive.
package main

import (
	"archive/tar"
	"archive/zip"
	"bufio"
	"bytes"
	"compress/gzip"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"strings"
)

const (
	archiveFile = "archive.download"
	maxTotal    = int64(8) << 30 // what an archive may unpack to
	maxEntries  = 100000
)

var errStopped = errors.New("stopped")

func main() {
	for {
		m := Next()
		switch m.Type {
		case "start":
			if err := run(m); err != nil && err != errStopped {
				Failed(err.Error())
			}
			return
		case "stop":
			return
		}
	}
}

func run(start Message) error {
	name := start.Descriptor.Name
	if name == "" {
		name = "download"
	}
	if len(start.Descriptor.Requests) == 0 {
		return errors.New("沒有下載網址")
	}
	// A transfer from an earlier run that finished: unpack what it fetched.
	done := false
	for _, t := range start.Transfers {
		if t.File == archiveFile && t.Phase == "finished" {
			done = true
		}
		if t.File == archiveFile && t.Phase == "failed" {
			return fmt.Errorf("下載失敗：%s", t.Error)
		}
	}
	if !done {
		running := false
		for _, t := range start.Transfers {
			running = running || (t.File == archiveFile && t.Phase == "running")
		}
		if !running {
			if _, err := Transfer(start.Descriptor.Requests[0], archiveFile); err != nil {
				return err
			}
		}
		for !done {
			m := Next()
			switch m.Type {
			case "stop":
				return errStopped
			case "transfer":
				switch m.Event {
				case "progress":
					expected := int64(-1)
					if m.Expected != nil {
						expected = *m.Expected
					}
					Progress(m.Received, expected, "下載中")
				case "finished":
					done = true
				case "failed":
					return fmt.Errorf("下載失敗：%s", m.Error)
				}
			}
		}
	}
	files, err := unpack("/task/"+archiveFile, name)
	if err != nil {
		return err
	}
	os.Remove("/task/" + archiveFile)
	Files(files)
	Completed()
	return nil
}

// entry is one file of an archive, opened when it is written out.
type entry struct {
	name string
	open func() (io.Reader, func(), error)
}

func unpack(file, archiveName string) ([]File, error) {
	f, err := os.Open(file)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	head := make([]byte, 262)
	n, _ := io.ReadFull(f, head)
	head = head[:n]
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	base := baseName(archiveName)
	switch {
	case bytes.HasPrefix(head, []byte("PK\x03\x04")) || bytes.HasPrefix(head, []byte("PK\x05\x06")):
		info, err := f.Stat()
		if err != nil {
			return nil, err
		}
		zr, err := zip.NewReader(f, info.Size())
		if err != nil {
			return nil, fmt.Errorf("不是有效的 zip：%v", err)
		}
		var entries []entry
		for _, zf := range zr.File {
			if zf.FileInfo().IsDir() {
				continue
			}
			zf := zf
			entries = append(entries, entry{zf.Name, func() (io.Reader, func(), error) {
				rc, err := zf.Open()
				if err != nil {
					return nil, nil, err
				}
				return rc, func() { rc.Close() }, nil
			}})
		}
		return write(entries, base)
	case bytes.HasPrefix(head, []byte{0x1f, 0x8b}):
		zr, err := gzip.NewReader(bufio.NewReaderSize(f, 1<<20))
		if err != nil {
			return nil, fmt.Errorf("不是有效的 gzip：%v", err)
		}
		br := bufio.NewReaderSize(zr, 1<<20)
		peek, _ := br.Peek(262)
		if isTar(peek) {
			return writeTar(tar.NewReader(br), base)
		}
		// One file: the archive's name without .gz (or the name gzip kept).
		inner := strings.TrimSuffix(archiveName, path.Ext(archiveName))
		if zr.Name != "" {
			inner = zr.Name
		}
		return write([]entry{{inner, func() (io.Reader, func(), error) { return br, func() {}, nil }}}, "")
	case isTar(head):
		return writeTar(tar.NewReader(bufio.NewReaderSize(f, 1<<20)), base)
	}
	return nil, errors.New("看不出是哪一種壓縮檔（支援 .gz、.tar.gz、.tgz、.tar、.zip）")
}

func isTar(head []byte) bool { return len(head) >= 262 && string(head[257:262]) == "ustar" }

func writeTar(tr *tar.Reader, base string) ([]File, error) {
	// A tar is read once, front to back: the folder rule needs every name first, so names are
	// checked as they come and the files go to a staging folder, moved at the end if needed.
	var files []File
	var total int64
	staging := "/task/.unpack"
	for {
		h, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("壓縮檔損壞：%v", err)
		}
		if h.Typeflag != tar.TypeReg {
			continue
		}
		name, ok := clean(h.Name)
		if !ok {
			continue
		}
		if len(files) >= maxEntries {
			return nil, errors.New("壓縮檔裡的檔案太多")
		}
		size, err := save(staging+"/"+name, tr, &total)
		if err != nil {
			return nil, err
		}
		files = append(files, File{Path: name, Size: size, Received: size})
		if err := checkStop(); err != nil {
			return nil, err
		}
	}
	return place(files, staging, base)
}

func write(entries []entry, base string) ([]File, error) {
	if len(entries) > maxEntries {
		return nil, errors.New("壓縮檔裡的檔案太多")
	}
	var files []File
	var total int64
	staging := "/task/.unpack"
	for _, e := range entries {
		name, ok := clean(e.name)
		if !ok {
			continue
		}
		r, done, err := e.open()
		if err != nil {
			return nil, fmt.Errorf("讀不出 %s：%v", e.name, err)
		}
		size, err := save(staging+"/"+name, r, &total)
		done()
		if err != nil {
			return nil, err
		}
		files = append(files, File{Path: name, Size: size, Received: size})
		if err := checkStop(); err != nil {
			return nil, err
		}
	}
	return place(files, staging, base)
}

// place moves the unpacked files from staging into the task folder, under base when the archive
// has no single top folder of its own.
func place(files []File, staging, base string) ([]File, error) {
	if len(files) == 0 {
		return nil, errors.New("壓縮檔是空的")
	}
	prefix := ""
	if base != "" && !oneTopFolder(files) {
		prefix = base + "/"
	}
	out := make([]File, 0, len(files))
	for _, f := range files {
		target := "/task/" + prefix + f.Path
		if err := os.MkdirAll(path.Dir(target), 0o755); err != nil {
			return nil, err
		}
		if err := os.Rename(staging+"/"+f.Path, target); err != nil {
			return nil, err
		}
		f.Path = prefix + f.Path
		out = append(out, f)
	}
	os.RemoveAll(staging)
	return out, nil
}

func oneTopFolder(files []File) bool {
	top := ""
	for _, f := range files {
		i := strings.IndexByte(f.Path, '/')
		if i < 0 {
			return false
		}
		if top == "" {
			top = f.Path[:i]
		} else if top != f.Path[:i] {
			return false
		}
	}
	return true
}

func save(target string, r io.Reader, total *int64) (int64, error) {
	if err := os.MkdirAll(path.Dir(target), 0o755); err != nil {
		return 0, err
	}
	out, err := os.Create(target)
	if err != nil {
		return 0, err
	}
	defer out.Close()
	n, err := io.Copy(out, io.LimitReader(r, maxTotal-*total+1))
	*total += n
	if err != nil {
		return n, fmt.Errorf("解壓縮失敗：%v", err)
	}
	if *total > maxTotal {
		return n, errors.New("解壓縮後超過 8 GB，停止")
	}
	Progress(*total, -1, "解壓縮中")
	return n, nil
}

// clean keeps a name inside the folder: no absolute paths, no "..", no empty parts.
func clean(name string) (string, bool) {
	name = strings.ReplaceAll(name, "\\", "/")
	var parts []string
	for _, p := range strings.Split(name, "/") {
		switch p {
		case "", ".":
			continue
		case "..":
			return "", false
		}
		parts = append(parts, p)
	}
	if len(parts) == 0 || strings.HasPrefix(parts[0], ".unpack") {
		return "", false
	}
	return strings.Join(parts, "/"), true
}

func baseName(name string) string {
	lower := strings.ToLower(name)
	for _, ext := range []string{".tar.gz", ".tgz", ".tar", ".zip", ".gz"} {
		if strings.HasSuffix(lower, ext) {
			return name[:len(name)-len(ext)]
		}
	}
	return name
}

func checkStop() error {
	for {
		m, ok := Poll()
		if !ok {
			return nil
		}
		if m.Type == "stop" {
			return errStopped
		}
	}
}
