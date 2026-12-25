package main

import (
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
