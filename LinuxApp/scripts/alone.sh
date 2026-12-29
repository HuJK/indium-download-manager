# alone.sh PROGRAM [WORD...]: with a network of its own, that has only this computer in it.
# (Not every system that the packages are tried in has `ip`: SIOCSIFFLAGS, IFF_UP.)
exec env NETWORK_OF_ITS_OWN=1 unshare -n bash -c 'python3 -Ic "import fcntl, socket, struct; fcntl.ioctl(socket.socket(), 0x8914, struct.pack(\"16sH22x\", b\"lo\", 1))" && exec "$@"' "$0" "$@"
