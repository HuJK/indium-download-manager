package main

import (
	"errors"
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

const afVsock = 40

// listenVsock listens on a port that only the app can connect to: AF_VSOCK, which Go's net package does not know. What it
// returns waits for the next connection.
func listenVsock(port uint32) (func() (*os.File, error), error) {
	fd, err := syscall.Socket(afVsock, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, os.NewSyscallError("socket", err)
	}
	address := struct {
		family, reserved uint16
		port, cid        uint32
		zero             uint32
	}{family: afVsock, port: port, cid: 0xffffffff}
	if _, _, e := syscall.Syscall(syscall.SYS_BIND, uintptr(fd), uintptr(unsafe.Pointer(&address)), unsafe.Sizeof(address)); e != 0 {
		return nil, os.NewSyscallError("bind", e)
	}
	if err := syscall.Listen(fd, 4); err != nil {
		return nil, os.NewSyscallError("listen", err)
	}
	return func() (*os.File, error) {
		for {
			conn, _, e := syscall.Syscall6(syscall.SYS_ACCEPT4, uintptr(fd), 0, 0, syscall.SOCK_CLOEXEC|syscall.SOCK_NONBLOCK, 0, 0)
			if e == 0 {
				return os.NewFile(conn, "vsock"), nil
			}
			if e != syscall.EINTR {
				return nil, os.NewSyscallError("accept", e)
			}
		}
	}, nil
}

type vsockAddress struct {
	Family, Reserved uint16
	Port, Cid, Zero  uint32
}

// greet says who it is to whoever connects, what the system says about the two ends, and what comes of connecting to others.
func greet(port uint32, name string) string {
	accept, err := listenVsock(port)
	if err != nil {
		return err.Error()
	}
	_, taken := listenVsock(port)
	conn, err := accept()
	if err != nil {
		return err.Error()
	}
	defer conn.Close()
	var own, peer vsockAddress
	size := uint32(unsafe.Sizeof(own))
	syscall.Syscall(syscall.SYS_GETSOCKNAME, conn.Fd(), uintptr(unsafe.Pointer(&own)), uintptr(unsafe.Pointer(&size)))
	syscall.Syscall(syscall.SYS_GETPEERNAME, conn.Fd(), uintptr(unsafe.Pointer(&peer)), uintptr(unsafe.Pointer(&size)))
	var cid uint32
	if device, err := os.Open("/dev/vsock"); err == nil {
		syscall.Syscall(syscall.SYS_IOCTL, device.Fd(), 0x7b9, uintptr(unsafe.Pointer(&cid)))
	}
	others := ""
	for _, other := range []uint32{1, 2, 4, 5, cid} {
		fd, _ := syscall.Socket(afVsock, syscall.SOCK_STREAM, 0)
		address := vsockAddress{Family: afVsock, Port: port, Cid: other}
		_, _, e := syscall.Syscall(syscall.SYS_CONNECT, uintptr(fd), uintptr(unsafe.Pointer(&address)), unsafe.Sizeof(address))
		others += fmt.Sprint(int(e), " ")
		syscall.Close(fd)
	}
	question := make([]byte, 100)
	n, _ := conn.Read(question)
	fmt.Fprintf(conn, "%s heard %s; same cid %t, port %d, from %d, taken %t, others %s", name, question[:n], own.Cid == cid, own.Port, peer.Cid,
		errors.Is(taken, syscall.EADDRINUSE), others)
	return ""
}
