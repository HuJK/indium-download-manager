//go:build linux

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

func wants(what string, got error, e syscall.Errno) {
	if !is(got, e) {
		fail(what, "gave", got, "instead of", e)
	}
}

func rules() {
	found, _ := filepath.Glob("/dev/video*")
	if fmt.Sprint(found) != "[/dev/video0 /dev/video1]" {
		fail("devices", found)
	}
	for i, path := range found {
		d := open(path, syscall.O_NONBLOCK)
		common(d, i == 1)
		syscall.Close(d.fd)
	}
	decoder()
	blocking()
	many()
	done()
}

func common(d *device, encoder bool) {
	caps := make([]byte, 104)
	must(d.call(querycap, unsafe.Pointer(&caps[0])))
	device := *(*uint32)(unsafe.Pointer(&caps[88]))
	if string(caps[:4]) != "ish-" || device&0x4004000 != 0x4004000 {
		fail("capabilities", string(caps), device)
	}
	for _, kind := range []uint32{output, capture} {
		count := uint32(0)
		for ; ; count++ {
			desc := [16]uint32{0: count, 1: kind}
			if err := d.call(enumFmt, unsafe.Pointer(&desc)); err != nil {
				wants("the end of formats", err, syscall.EINVAL)
				break
			}
			coded := (kind == output) != encoder
			if (desc[2]&1 != 0) != coded {
				fail("format", count, "of", kind, "flags", desc[2])
			}
			f := format{Type: kind, Pixels: desc[11], Width: 321, Height: 243}
			must(d.call(tryFmt, unsafe.Pointer(&f)))
			again := f
			must(d.call(tryFmt, unsafe.Pointer(&again)))
			if f.Pixels != desc[11] || f != again || f.Count != 1 || f.Planes[0].Size == 0 || f.Field != 1 {
				fail("tried", f, again)
			}
			sizes := [11]uint32{1: desc[11]}
			must(d.call(enumSizes, unsafe.Pointer(&sizes)))
		}
		if count < 2 {
			fail("formats", count)
		}
		f := format{Type: kind, Pixels: pix("ABCD"), Width: 1 << 30, Height: 0}
		must(d.call(tryFmt, unsafe.Pointer(&f)))
		if f.Pixels == pix("ABCD") || f.Width > 8192 || f.Height == 0 {
			fail("a format there is not", f)
		}
	}
	bad := format{Type: 1}
	wants("a format of a single plane", d.call(gFmt, unsafe.Pointer(&bad)), syscall.EINVAL)
	wants("a call there is not", d.call(0xc0045699, unsafe.Pointer(&bad)), syscall.ENOTTY)
	wants("a bad pointer", d.call(gFmt, unsafe.Pointer(uintptr(8))), syscall.EFAULT)

	// Controls, one after the other.
	id, names := uint32(0), map[string]uint32{}
	for {
		var q struct {
			ID, Type              uint32
			Name                  [32]byte
			Min, Max, Step, Value int32
			Flags                 uint32
			r                     [2]uint32
		}
		q.ID = id | nextCtrl
		if err := d.call(queryctrl, unsafe.Pointer(&q)); err != nil {
			wants("the end of controls", err, syscall.EINVAL)
			break
		}
		if q.ID <= id {
			fail("controls out of order", q.ID, id)
			break
		}
		id = q.ID
		names[string(q.Name[:])] = id
		c := control{ID: id}
		err := d.call(gCtrl, unsafe.Pointer(&c))
		if q.Flags&0x40 != 0 {
			wants("reading what is only written", err, syscall.EACCES)
			continue
		}
		must(err)
		if c.Value < q.Min || c.Value > q.Max {
			fail("control", string(q.Name[:]), c.Value)
		}
		if q.Flags&4 != 0 {
			wants("writing what is only read", d.control(id, c.Value), syscall.EACCES)
			continue
		}
		must(d.control(id, q.Max))
		if q.Type == 3 {
			menu := struct {
				ID, Index uint32
				Name      [32]byte
				r         uint32
			}{ID: id, Index: uint32(q.Max)}
			must(d.call(querymenu, unsafe.Pointer(&menu)))
			wants("a menu's hole", d.control(id, q.Max+1), syscall.ERANGE)
		} else {
			c.Value = 1 << 30
			must(d.call(sCtrl, unsafe.Pointer(&c)))
			if c.Value != q.Max {
				fail("too much for", string(q.Name[:]), "became", c.Value)
			}
		}
	}
	if len(names) < 2 {
		fail("controls", names)
	}
	wants("a control there is not", d.control(0x123456, 1), syscall.EINVAL)
	if encoder {
		list := make([]byte, 40)
		*(*uint32)(unsafe.Pointer(&list[0])) = cidBitrate
		*(*uint32)(unsafe.Pointer(&list[12])) = 2000000
		*(*uint32)(unsafe.Pointer(&list[20])) = cidGop
		*(*uint32)(unsafe.Pointer(&list[32])) = 50
		all := struct {
			Which, Count, Bad uint32
			fd                int32
			r, pad            uint32
			List              *byte
		}{Which: 0x990000, Count: 2, List: &list[0]}
		must(d.call(sExtCtrls, unsafe.Pointer(&all)))
		list[12], list[32] = 0, 0
		must(d.call(gExtCtrls, unsafe.Pointer(&all)))
		if *(*uint32)(unsafe.Pointer(&list[12])) != 2000000 || list[32] != 50 {
			fail("controls at once", list)
		}
		*(*uint32)(unsafe.Pointer(&list[20])) = 0x990fff
		wants("one of several", d.call(gExtCtrls, unsafe.Pointer(&all)), syscall.EINVAL)
		if all.Bad != all.Count { // as Linux documents it for a control that is not there
			fail("which one was wrong:", all.Bad)
		}
	}

	// Buffers.
	r := requestBuffers{Count: 3, Type: output, Memory: 2}
	wants("memory of the program's own", d.call(reqbufs, unsafe.Pointer(&r)), syscall.EINVAL)
	wants("a stream without buffers", d.stream(output, true), syscall.EINVAL)
	q := d.buffers(output, 3)
	kept := q.memory[0]
	wants("a format with buffers there", d.call(sFmt, unsafe.Pointer(&format{Type: output})), syscall.EBUSY)
	var p plane
	b := buffer{Index: 0, Type: output, Memory: 1, Planes: &p, Length: 1}
	must(d.call(querybuf, unsafe.Pointer(&b)))
	if b.Flags&flagMapped == 0 {
		fail("a mapped buffer's flags", b.Flags)
	}
	_, err := syscall.Mmap(d.fd, int64(p.Offset), int(p.Length), syscall.PROT_READ, syscall.MAP_PRIVATE)
	wants("a map of its own", err, syscall.EINVAL)
	_, err = syscall.Mmap(d.fd, int64(p.Offset)+4096, int(p.Length), syscall.PROT_READ, syscall.MAP_SHARED)
	wants("a map of nothing", err, syscall.EINVAL)
	_, err = syscall.Mmap(d.fd, int64(p.Offset), int(p.Length)+1<<20, syscall.PROT_READ, syscall.MAP_SHARED)
	wants("a map too large", err, syscall.EINVAL)
	if d.poll(0)&pollErr == 0 {
		fail("poll without a stream")
	}
	_, _, err = q.take()
	wants("taking without a stream", err, syscall.EINVAL)
	p.Used = p.Length + 1
	wants("more than there is room for", d.call(qbuf, unsafe.Pointer(&b)), syscall.EINVAL)
	p.Used = 16
	must(d.call(qbuf, unsafe.Pointer(&b)))
	b.Planes = &p
	wants("queued twice", d.call(qbuf, unsafe.Pointer(&b)), syscall.EINVAL)
	b.Index = 9
	wants("a buffer there is not", d.call(qbuf, unsafe.Pointer(&b)), syscall.EINVAL)
	must(d.stream(output, false))
	b.Index = 0
	must(d.call(querybuf, unsafe.Pointer(&b)))
	if b.Flags&2 != 0 {
		fail("still queued", b.Flags)
	}
	must(d.call(reqbufs, unsafe.Pointer(&requestBuffers{Type: output, Memory: 1})))
	// The memory stays as long as it is mapped.
	kept[0], kept[len(kept)-1] = 1, 2
	if kept[0] != 1 {
		fail("mapped memory is gone")
	}
	for _, m := range q.memory {
		must(syscall.Munmap(m))
	}
	_, err = d.event()
	wants("an event there is not", err, syscall.ENOENT)
	wants("an event of no kind", d.call(subscribe, unsafe.Pointer(&subscription{Type: 77})), syscall.EINVAL)
}

func decoder() {
	d := open("/dev/video0", syscall.O_NONBLOCK)
	f := d.set(output, "H264", 1920, 1080, 0)
	c := d.format(capture)
	if f.Width != 1920 || f.Height != 1080 || c.Width != 1920 || c.Height != 1088 || c.Pixels != pix("NV12") || c.Planes[0].Size != 1920*1088*3/2 {
		fail("the size the program says", f, c)
	}
	if w, h := d.visible(1, 0x100); w != 1920 || h != 1080 {
		fail("what is to be seen", w, h)
	}
	wants("the other device's command", d.call(encoderCmd, unsafe.Pointer(&command{Cmd: 1})), syscall.ENOTTY)
	// Rubbish harms nobody.
	q := d.buffers(output, 2)
	must(d.stream(output, true))
	rubbish := make([]byte, 5000)
	for i := range rubbish {
		rubbish[i] = byte(i * i >> 3)
	}
	q.put(rubbish, 0)
	q.put(append([]byte{0, 0, 0, 1, 0x65}, rubbish...), 1)
	for n := 0; n < 2; {
		if d.poll(3000)&pollOut == 0 {
			fail("rubbish does not come back")
			break
		}
		if _, _, err := q.take(); err == nil {
			n++
		}
	}
	syscall.Close(d.fd)
}

// A program that waits in its call, and what ends the wait.
func blocking() {
	d := open("/dev/video0", 0)
	d.set(output, "H264", 0, 0, 0)
	q := d.buffers(output, 2)
	must(d.stream(output, true))
	var group sync.WaitGroup
	group.Add(1)
	go func() {
		defer group.Done()
		if b, _, err := q.take(); err != nil || b.Index != 0 {
			fail("waited for a buffer and got", err)
		}
		_, _, err := q.take()
		wants("waiting while the stream stops", err, syscall.EINVAL)
	}()
	time.Sleep(50 * time.Millisecond)
	q.put([]byte{0, 0, 0, 1, 9, 16}, 0)
	time.Sleep(50 * time.Millisecond)
	must(d.stream(output, false))
	group.Wait()
	syscall.Close(d.fd)
}

func many() {
	var all []int
	for {
		fd, err := syscall.Open("/dev/video0", syscall.O_RDWR, 0)
		if err != nil {
			wants("too many at once", err, syscall.EBUSY)
			break
		}
		all = append(all, fd)
		// As on Linux, there is an end to what is open, or there is none.
		if len(all) > 100 {
			break
		}
	}
	for _, fd := range all {
		syscall.Close(fd)
	}
	fd, err := syscall.Open("/dev/video1", syscall.O_RDWR, 0)
	if err != nil {
		fail("they are not given back", err)
	}
	syscall.Close(fd)
	if _, err := os.Stat("/dev/video2"); err == nil {
		fail("a third device")
	}
}
