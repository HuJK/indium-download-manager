//go:build linux

package main

import (
	"errors"
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

// The V4L2 calls the tests make, with the structures of a 64-bit Linux.
const (
	querycap   = 0x80685600
	enumFmt    = 0xc0405602
	gFmt       = 0xc0d05604
	sFmt       = 0xc0d05605
	tryFmt     = 0xc0d05640
	reqbufs    = 0xc0145608
	querybuf   = 0xc0585609
	qbuf       = 0xc058560f
	dqbuf      = 0xc0585611
	streamon   = 0x40045612
	streamoff  = 0x40045613
	sParm      = 0xc0cc5616
	gCtrl      = 0xc008561b
	sCtrl      = 0xc008561c
	queryctrl  = 0xc0445624
	querymenu  = 0xc02c5625
	gExtCtrls  = 0xc0205647
	sExtCtrls  = 0xc0205648
	encoderCmd = 0xc028564d
	decoderCmd = 0xc0485660
	dqevent    = 0x80885659
	subscribe  = 0x4020565a
	gSelection = 0xc040565e
	sSelection = 0xc040565f
	enumSizes  = 0xc02c564a
	capture    = 9
	output     = 10
	flagLast   = 0x100000
	flagKey    = 8
	flagError  = 0x40
	flagMapped = 1
	evEOS      = 2
	evSource   = 5
	pollIn     = 1
	pollPri    = 2
	pollOut    = 4
	pollErr    = 8
	nextCtrl   = 0x80000000
	cidBitrate = 0x9909cf
	cidGop     = 0x9909cb
	cidKey     = 0x9909e5
	cidMinCap  = 0x980927
	cidHeader  = 0x9909d8
	cidProfile = 0x990a6b
)

type format struct {
	Type, pad                                uint32
	Width, Height, Pixels, Field, Colorspace uint32
	Planes                                   [8]struct {
		Size, Line uint32
		reserved   [6]uint16
	}
	Count, Flags, Ycbcr, Quantization, Xfer uint8
	reserved                                [15]uint8
}
type requestBuffers struct{ Count, Type, Memory, Caps, Flags uint32 }
type plane struct {
	Used, Length uint32
	Offset       uint64
	DataOffset   uint32
	reserved     [11]uint32
}
type buffer struct {
	Index, Type, Used, Flags, Field, pad uint32
	Sec, Usec                            int64
	timecode                             [16]byte
	Sequence, Memory                     uint32
	Planes                               *plane
	Length, r1, r2, r3                   uint32
}
type event struct {
	Type, pad, Changes uint32
	data               [15]uint32
	Pending, Sequence  uint32
	Sec, Nsec          int64
	ID                 uint32
	reserved           [9]uint32
}
type subscription struct {
	Type, ID, Flags uint32
	reserved        [5]uint32
}
type command struct {
	Cmd, Flags uint32
	data       [16]uint32
}
type selection struct {
	Type, Target, Flags uint32
	Left, Top           int32
	Width, Height       uint32
	reserved            [9]uint32
}
type control struct {
	ID    uint32
	Value int32
}

func pix(s string) uint32 {
	return uint32(s[0]) | uint32(s[1])<<8 | uint32(s[2])<<16 | uint32(s[3])<<24
}

type device struct {
	fd int
}

func open(path string, flags int) *device {
	fd, err := syscall.Open(path, syscall.O_RDWR|flags, 0)
	must(err)
	return &device{fd}
}

func (d *device) call(cmd uintptr, arg unsafe.Pointer) error {
	if _, _, e := syscall.Syscall(syscall.SYS_IOCTL, uintptr(d.fd), cmd, uintptr(arg)); e != 0 {
		return e
	}
	return nil
}

func (d *device) format(kind uint32) format {
	f := format{Type: kind}
	must(d.call(gFmt, unsafe.Pointer(&f)))
	return f
}

func (d *device) set(kind uint32, pixels string, width, height, size uint32) format {
	f := format{Type: kind, Pixels: pix(pixels), Width: width, Height: height, Count: 1}
	f.Planes[0].Size = size
	must(d.call(sFmt, unsafe.Pointer(&f)))
	return f
}

func (d *device) stream(kind uint32, on bool) error {
	if on {
		return d.call(streamon, unsafe.Pointer(&kind))
	}
	return d.call(streamoff, unsafe.Pointer(&kind))
}

func (d *device) wants(kind uint32) {
	must(d.call(subscribe, unsafe.Pointer(&subscription{Type: kind})))
}

func (d *device) control(id uint32, value int32) error {
	return d.call(sCtrl, unsafe.Pointer(&control{id, value}))
}

// queue is one side of the device with its mapped buffers.
type queue struct {
	d      *device
	kind   uint32
	memory [][]byte
	free   []int
}

func (d *device) buffers(kind uint32, count int) *queue {
	r := requestBuffers{Count: uint32(count), Type: kind, Memory: 1}
	must(d.call(reqbufs, unsafe.Pointer(&r)))
	q := &queue{d: d, kind: kind}
	for i := 0; i < int(r.Count); i++ {
		var p plane
		b := buffer{Index: uint32(i), Type: kind, Memory: 1, Planes: &p, Length: 1}
		must(d.call(querybuf, unsafe.Pointer(&b)))
		memory, err := syscall.Mmap(d.fd, int64(p.Offset), int(p.Length), syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
		must(err)
		q.memory = append(q.memory, memory)
		q.free = append(q.free, i)
	}
	return q
}

func (q *queue) release() {
	for _, m := range q.memory {
		must(syscall.Munmap(m))
	}
	q.memory, q.free = nil, nil
	must(q.d.call(reqbufs, unsafe.Pointer(&requestBuffers{Type: q.kind, Memory: 1})))
}

// put queues a free buffer with `data` in it; false: none is free.
func (q *queue) put(data []byte, stamp int64) bool {
	if len(q.free) == 0 {
		return false
	}
	i := q.free[0]
	q.free = q.free[1:]
	p := plane{Used: uint32(copy(q.memory[i], data))}
	must(q.d.call(qbuf, unsafe.Pointer(&buffer{Index: uint32(i), Type: q.kind, Memory: 1, Planes: &p, Length: 1, Sec: stamp / 1000000, Usec: stamp % 1000000})))
	return true
}

// take dequeues one. Its buffer is free again: its content is good until the next put.
func (q *queue) take() (buffer, plane, error) {
	p := new(plane)
	b := buffer{Type: q.kind, Memory: 1, Planes: p, Length: 1}
	if err := q.d.call(dqbuf, unsafe.Pointer(&b)); err != nil {
		return b, *p, err
	}
	q.free = append(q.free, int(b.Index))
	return b, *p, nil
}

func (d *device) poll(ms int) int {
	fds := struct {
		fd              int32
		events, revents int16
	}{fd: int32(d.fd), events: pollIn | pollOut | pollPri}
	timeout := syscall.NsecToTimespec(int64(ms) * 1e6)
	for {
		_, _, e := syscall.Syscall6(syscall.SYS_PPOLL, uintptr(unsafe.Pointer(&fds)), 1, uintptr(unsafe.Pointer(&timeout)), 0, 0, 0)
		if e == 0 {
			return int(fds.revents)
		}
		if e != syscall.EINTR {
			must(e)
		}
	}
}

func (d *device) event() (event, error) {
	var e event
	return e, d.call(dqevent, unsafe.Pointer(&e))
}

func (d *device) visible(kind uint32, target uint32) (int, int) {
	s := selection{Type: kind, Target: target}
	must(d.call(gSelection, unsafe.Pointer(&s)))
	return int(s.Width), int(s.Height)
}

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func is(err error, e syscall.Errno) bool { return errors.Is(err, e) }

func fail(words ...any) {
	fmt.Println(append([]any{"WRONG:"}, words...)...)
	failed = true
}

var failed bool

func done() {
	if failed {
		os.Exit(1)
	}
	fmt.Println("fine")
}
