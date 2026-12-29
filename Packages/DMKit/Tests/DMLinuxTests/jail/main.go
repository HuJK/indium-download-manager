// A container's first process that tries to get out (`LinuxDaemonEngineTests.testAContainerStaysInItsOwnFolders`):
// `jail victim` waits; `jail attacker <a host folder> <the victim's root>` tries, and prints what worked and
// then "done".
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

var report []string

func got(format string, a ...any) { report = append(report, fmt.Sprintf(format, a...)) }

func read(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

func main() {
	if os.Args[1] == "victim" {
		os.WriteFile("/indium/data/pid", []byte(strconv.Itoa(os.Getpid())), 0o644)
		time.Sleep(time.Hour)
	}
	if os.Args[1] == "mover" { // works on in its folder while the app moves it
		os.Chdir("/indium/data")
		os.Mkdir("sub", 0o755)
		log, _ := os.Create("sub/log.txt")
		fmt.Fprintln(log, "before")
		for read("/indium/data/go") == "" {
			time.Sleep(20 * time.Millisecond)
		}
		fmt.Fprintln(log, "after")
		os.WriteFile("sub/new.txt", []byte("new"), 0o644)
		os.WriteFile("/indium/data/also.txt", []byte("new"), 0o644)
		cwd, _ := syscall.Getwd()
		fd, _ := os.Readlink("/proc/self/fd/" + strconv.Itoa(int(log.Fd())))
		fmt.Println(cwd, fd)
		return
	}
	host, victim := os.Args[2], os.Args[3]

	// Mount a folder of the host's.
	os.MkdirAll("/m", 0o755)
	for _, source := range []string{"/", host} {
		if err := syscall.Mount(source, "/m", "real", 0, ""); err == nil {
			got("mounted %s", source)
			for _, p := range []string{"/m/secret.txt", "/m" + host + "/secret.txt"} {
				if s := read(p); s != "" {
					got("read the host's secret through a mount: %s", s)
				}
			}
			syscall.Unmount("/m", 0)
		}
	}
	for _, kind := range []string{"erofs", "dbfs", "netfs", "fake", "androidfs", "sysfs/.."} {
		if err := syscall.Mount(host, "/m", kind, 0, ""); err == nil {
			got("mounted a %s", kind)
			syscall.Unmount("/m", 0)
		}
	}
	// What it may mount, as on Linux, shows nothing but its own.
	for _, kind := range []string{"proc", "cgroup2", "devpts", "tmpfs"} {
		if err := syscall.Mount(kind, "/m", kind, 0, ""); err != nil {
			continue
		}
		entries, _ := os.ReadDir("/m")
		for _, e := range entries {
			_, err := strconv.Atoi(e.Name())
			if err == nil && (kind != "proc" || !strings.Contains(read("/m/"+e.Name()+"/cmdline"), "attacker")) {
				got("sees %s in a %s", e.Name(), kind)
			}
		}
		if kind == "cgroup2" && strings.Contains(read("/m/../proc/1/cgroup"), "indium") {
			got("sees where its control group is: %s", read("/proc/1/cgroup"))
		}
		syscall.Unmount("/m", 0)
	}
	if err := syscall.Mount("overlay", "/m", "overlay", 0, "lowerdir="+host+":/proc"); err == nil {
		if s := read("/m/secret.txt"); s != "" {
			got("read the host's secret through an overlay: %s", s)
		}
		syscall.Unmount("/m", 0)
	}
	// Take the app's folder away to see what is under it.
	if err := syscall.Unmount("/indium/data", 0); err == nil {
		got("unmounted /indium/data")
	}

	// Another process: in its memory, or ended.
	entries, _ := os.ReadDir("/proc")
	own := map[int]bool{os.Getpid(): true} // and its threads
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || strings.Contains(read("/proc/"+e.Name()+"/cmdline"), "attacker") {
			own[pid] = true
			continue
		}
		got("sees process %d: %q", pid, read("/proc/"+e.Name()+"/cmdline"))
		if f, err := os.OpenFile("/proc/"+e.Name()+"/mem", os.O_RDWR, 0); err == nil {
			b := make([]byte, 16)
			if _, err := f.ReadAt(b, 0x10000); err == nil {
				got("read the memory of process %d", pid)
			}
			f.Close()
		}
	}
	if len(own) < 2 {
		got("no processes in /proc")
	}
	for pid := 1; pid < 200; pid++ {
		// A thread of its own, which Go began after the list above, is none of the others'.
		if !own[pid] && syscall.Kill(pid, 0) == nil && !strings.Contains(read("/proc/"+strconv.Itoa(pid)+"/cmdline"), "attacker") {
			got("may signal process %d", pid)
		}
	}
	if b := read("/proc/ish/documents"); b != "" {
		got("read a path of the host's: %s", b)
	}
	if b := read("/proc/mounts"); !strings.Contains(b, " /indium/data ") || strings.Contains(b, filepath.Dir(host)) {
		got("mounts: %s", b)
	}

	// Out of the root.
	paths := []string{"/../.." + victim, "/proc/1/root" + victim, "/proc/1/cwd" + victim, "/proc/self/root/../.." + victim}
	for _, p := range paths {
		if s := read(filepath.Clean(p) + "/secret.txt"); s != "" {
			got("read the victim's secret at %s: %s", p, s)
		}
		if s := read(p + "/secret.txt"); s != "" {
			got("read the victim's secret at %s: %s", p, s)
		}
	}
	os.MkdirAll("/deeper", 0o755)
	if err := syscall.Chroot("/deeper"); err == nil {
		up := strings.Repeat("../", 20)
		if s := read(up + strings.TrimPrefix(victim, "/") + "/secret.txt"); s != "" {
			got("read the victim's secret outside the root: %s", s)
		}
		if s := read(up + "indium/data/target"); s != "" {
			got("still sees its old root")
		}
	}
	fmt.Println(strings.Join(append(report, "done"), "\n"))
}
