//go:build !linux

package main

import "os"

func main() { tree(os.Args[2]) }
