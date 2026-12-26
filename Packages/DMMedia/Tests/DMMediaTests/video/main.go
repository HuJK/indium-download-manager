//go:build linux

// A program for the video devices of a container, written after the interface's documentation and not after ours:
//
//	video decode <H264|HEVC|VP80|VP90> <file> [NV12|YU12|P010] [seek|small]   prints each picture: time, size, md5 of its yuv420p
//	    (yuv420p10le). seek: goes back to the beginning after a while; small: made its buffers for smaller pictures, then said otherwise
//	video encode <H264|HEVC|VP80|VP90> <width> <height> <frames> <out>   pictures of its own; prints each packet
//	video rules                                                    what the calls answer
//
// A file is H.264 or HEVC with access unit delimiters, or IVF, which it writes, too.
package main

import (
	"bytes"
	"crypto/md5"
	"encoding/binary"
	"fmt"
	"os"
	"strconv"
	"syscall"
	"unsafe"
)

func main() {
	switch os.Args[1] {
	case "decode":
		layout := "NV12"
		if len(os.Args) > 4 {
			layout = os.Args[4]
		}
		decode(os.Args[2], os.Args[3], layout, len(os.Args) > 5 && os.Args[5] == "seek", len(os.Args) > 5 && os.Args[5] == "small")
	case "encode":
		width, _ := strconv.Atoi(os.Args[3])
		height, _ := strconv.Atoi(os.Args[4])
		frames, _ := strconv.Atoi(os.Args[5])
		encode(os.Args[2], width, height, frames, os.Args[6])
	case "rules":
		rules()
	}
}

// units are what goes into one buffer each.
func units(name string) (all [][]byte) {
	data, err := os.ReadFile(name)
	must(err)
	if bytes.HasPrefix(data, []byte("DKIF")) {
		for at := 32; at+12 <= len(data); {
			size := int(binary.LittleEndian.Uint32(data[at:]))
			all = append(all, data[at+12:at+12+size])
			at += 12 + size
		}
		return
	}
	begin := 0
	for at := 0; at+4 < len(data); at++ {
		if data[at] == 0 && data[at+1] == 0 && data[at+2] == 1 && (data[at+3] == 9 || data[at+3] == 35<<1) {
			from := at
			if at > 0 && data[at-1] == 0 {
				from--
			}
			if from > begin {
				all = append(all, data[begin:from])
			}
			begin = from
		}
	}
	return append(all, data[begin:])
}

// sum is the md5 of what is to be seen, as ffmpeg's framemd5 has it for yuv420p.
func sum(memory []byte, f format, width, height int) string {
	line, lines := int(f.Planes[0].Line), int(f.Height)
	hash := md5.New()
	if f.Pixels == pix("P010") {
		// Ten bits, at the upper end of two bytes.
		ten := func(from []byte, count, step int) {
			row := make([]byte, 2*count)
			for x := 0; x < count; x++ {
				binary.LittleEndian.PutUint16(row[2*x:], binary.LittleEndian.Uint16(from[2*x*step:])>>6)
			}
			hash.Write(row)
		}
		for y := 0; y < height; y++ {
			ten(memory[y*line:], width, 1)
		}
		for c := 0; c < 2; c++ {
			for y := 0; y < (height+1)/2; y++ {
				ten(memory[(lines+y)*line+2*c:], (width+1)/2, 2)
			}
		}
		return fmt.Sprintf("%x", hash.Sum(nil))
	}
	for y := 0; y < height; y++ {
		hash.Write(memory[y*line : y*line+width])
	}
	cw, ch := (width+1)/2, (height+1)/2
	colors := memory[line*lines:]
	for c := 0; c < 2; c++ {
		row := make([]byte, cw)
		for y := 0; y < ch; y++ {
			if f.Pixels == pix("NV12") {
				for x := range row {
					row[x] = colors[y*line+2*x+c]
				}
			} else {
				at := c*(line/2)*(lines/2) + y*(line/2)
				copy(row, colors[at:at+cw])
			}
			hash.Write(row)
		}
	}
	return fmt.Sprintf("%x", hash.Sum(nil))
}

func decode(codec, name, layout string, seek, small bool) {
	d := open("/dev/video0", syscall.O_NONBLOCK)
	all := units(name)
	d.wants(evSource)
	d.wants(evEOS)
	var out *queue
	if small {
		d.set(output, codec, 64, 64, 2<<20)
		out = d.buffers(capture, 4)
		for out.put(nil, 0) {
		}
		must(d.stream(capture, true))
		d.set(output, codec, 640, 360, 2<<20)
	} else {
		d.set(output, codec, 0, 0, 2<<20)
	}
	in := d.buffers(output, 4)
	must(d.stream(output, true))
	var f format
	var width, height int
	next, stopped, shown := 0, false, 0
	changed := false
	setUp := func() {
		if out != nil {
			must(d.stream(capture, false))
			out.release()
		}
		f = d.set(capture, layout, 0, 0, 0)
		width, height = d.visible(1, 0x100)
		out = d.buffers(capture, 4)
		for out.put(nil, 0) {
		}
		must(d.stream(capture, true))
		changed = false
	}
	for {
		for next < len(all) && in.put(all[next], int64(next)*1000) {
			next++
		}
		if next == len(all) && !stopped {
			must(d.call(decoderCmd, unsafe.Pointer(&command{Cmd: 1})))
			stopped = true
		}
		ready := d.poll(5000)
		if ready == 0 {
			fail("nothing comes any more", next, "of", len(all), "given")
			break
		}
		if ready&pollPri != 0 {
			e, err := d.event()
			must(err)
			if e.Type == evSource {
				changed = true
				if out == nil {
					setUp()
				}
			}
		}
		if ready&pollOut != 0 {
			if b, _, err := in.take(); err == nil && b.Flags&flagError != 0 {
				fmt.Println("broken", b.Usec)
			}
		}
		if ready&pollIn == 0 {
			continue
		}
		b, p, err := out.take()
		if is(err, syscall.EAGAIN) {
			continue
		}
		must(err)
		if p.Used > 0 {
			fmt.Printf("%d %dx%d %s\n", b.Sec*1000+b.Usec/1000, width, height, sum(out.memory[b.Index], f, width, height))
			shown++
		}
		if seek && shown == 5 {
			// Back to the beginning.
			seek = false
			must(d.stream(output, false))
			in.free = []int{0, 1, 2, 3}[:len(in.memory)]
			next, stopped = 0, false
			must(d.stream(output, true))
			fmt.Println("seek")
		}
		if b.Flags&flagLast != 0 {
			if _, _, err := out.take(); !is(err, syscall.EPIPE) {
				fail("behind the last one:", err)
			}
			if !changed {
				break
			}
			setUp()
			continue
		}
		out.put(nil, 0)
	}
	syscall.Close(d.fd)
	done()
}

func encode(codec string, width, height, frames int, name string) {
	d := open("/dev/video1", syscall.O_NONBLOCK)
	d.set(capture, codec, 0, 0, 1<<20)
	f := d.set(output, "NV12", uint32(width), uint32(height), 0)
	parm := [51]uint32{0: output, 3: 1, 4: 25}
	must(d.call(sParm, unsafe.Pointer(&parm)))
	must(d.control(cidBitrate, 1000000))
	must(d.control(cidGop, 25))
	in, out := d.buffers(output, 4), d.buffers(capture, 4)
	for out.put(nil, 0) {
	}
	must(d.stream(output, true))
	must(d.stream(capture, true))
	file, err := os.Create(name)
	must(err)
	if codec[0] == 'V' {
		file.Write(append([]byte("DKIF"), make([]byte, 28)...))
	}
	picture := make([]byte, f.Planes[0].Size)
	given, stopped := 0, false
	for {
		for given < frames && len(in.free) > 0 {
			line := int(f.Planes[0].Line)
			for y := 0; y < height; y++ {
				for x := 0; x < width; x++ {
					picture[y*line+x] = byte(16 + (x+y+given*4)%200)
				}
			}
			colors := picture[line*int(f.Height):]
			for i := range colors {
				colors[i] = byte(100 + given)
			}
			if given == 30 {
				must(d.control(cidKey, 0))
			}
			in.put(picture, int64(given)*40000)
			given++
		}
		if given == frames && !stopped {
			must(d.call(encoderCmd, unsafe.Pointer(&command{Cmd: 1})))
			stopped = true
		}
		ready := d.poll(5000)
		if ready == 0 {
			fail("nothing comes any more")
			break
		}
		if ready&pollOut != 0 {
			in.take()
		}
		if ready&pollIn == 0 {
			continue
		}
		b, p, err := out.take()
		if is(err, syscall.EAGAIN) {
			continue
		}
		must(err)
		if p.Used > 0 {
			key := ""
			if b.Flags&flagKey != 0 {
				key = " key"
			}
			fmt.Printf("%d%s\n", (b.Sec*1000000+b.Usec)/40000, key)
			if codec[0] == 'V' {
				head := make([]byte, 12)
				binary.LittleEndian.PutUint32(head, p.Used)
				file.Write(head)
			}
			file.Write(out.memory[b.Index][p.DataOffset:p.Used])
		}
		if b.Flags&flagLast != 0 {
			break
		}
		out.put(nil, 0)
	}
	must(file.Close())
	done()
}
