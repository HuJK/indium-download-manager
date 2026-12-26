// Connects to each "<mark>,<host:port>" it is given, with that SO_MARK, and says whether it got there (LinuxFirewallTests).
package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"strconv"
	"syscall"
	"time"
)

func main() {
	for _, line := range os.Args[1:] {
		var mark int
		var target string
		fmt.Sscanf(line, "%d,%s", &mark, &target)
		dialer := net.Dialer{Timeout: 5 * time.Second, Resolver: &net.Resolver{PreferGo: true}}
		set := func(_, _ string, c syscall.RawConn) error {
			return c.Control(func(fd uintptr) {
				if mark != 0 {
					syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, 36, mark)
				}
			})
		}
		dialer.Control = set
		dialer.Resolver.Dial = func(ctx context.Context, network, address string) (net.Conn, error) {
			inner := net.Dialer{Control: set}
			return inner.DialContext(ctx, network, address)
		}
		conn, err := dialer.Dial("tcp4", target)
		if err == nil {
			conn.Close()
		}
		fmt.Print(strconv.FormatBool(err == nil), " ")
	}
	fmt.Println()
}
