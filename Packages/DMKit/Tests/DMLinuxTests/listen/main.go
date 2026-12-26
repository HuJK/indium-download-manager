// Listens for TCP and UDP on every address, at the port it is given, and says "hi" to whoever comes (LinuxFirewallTests).
package main

import (
	"fmt"
	"net"
	"os"
)

func main() {
	tcp, err := net.Listen("tcp4", "0.0.0.0:"+os.Args[1])
	if err != nil {
		fmt.Println("tcp", err)
		os.Exit(1)
	}
	udp, err := net.ListenPacket("udp4", "0.0.0.0:"+os.Args[1])
	if err != nil {
		fmt.Println("udp", err)
		os.Exit(1)
	}
	fmt.Println("ready")
	go func() {
		buffer := make([]byte, 100)
		for {
			n, from, err := udp.ReadFrom(buffer)
			if err != nil {
				return
			}
			udp.WriteTo(buffer[:n], from)
		}
	}()
	for {
		conn, err := tcp.Accept()
		if err != nil {
			fmt.Println("accept", err)
			return
		}
		conn.Write([]byte("hi"))
		conn.Close()
	}
}
