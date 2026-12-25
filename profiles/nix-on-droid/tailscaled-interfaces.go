// Interface listing for an unprivileged Android app (Nix-on-Droid).
//
// Android forbids apps to send RTM_GETLINK, which net.Interfaces relies on, so
// tailscaled exits at startup with "netlinkrib: permission denied". The SIOCGIF*
// ioctls are still allowed: use them when, and only when, netlink is refused.

//go:build linux && !android

package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"net"
	"os"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
	"tailscale.com/net/netmon"
)

func init() { netmon.RegisterInterfaceGetter(listInterfaces) }

func listInterfaces() ([]netmon.Interface, error) {
	ifs, err := net.Interfaces()
	if err == nil {
		ret := make([]netmon.Interface, len(ifs))
		for i := range ifs {
			ret[i].Interface = &ifs[i]
		}
		return ret, nil
	}
	if !errors.Is(err, syscall.EACCES) && !errors.Is(err, os.ErrPermission) {
		return nil, err
	}
	return ioctlInterfaces()
}

// ifreq is struct ifreq on 64-bit Linux: a name and a 24-byte union.
type ifreq struct {
	name [unix.IFNAMSIZ]byte
	data [24]byte
}

func ioctl(fd int, req uint, arg unsafe.Pointer) error {
	if _, _, e := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), uintptr(req), uintptr(arg)); e != 0 {
		return e
	}
	return nil
}

func ioctlInterfaces() ([]netmon.Interface, error) {
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	defer unix.Close(fd)

	reqs := make([]ifreq, 128)
	size := int32(unsafe.Sizeof(ifreq{}))
	conf := struct {
		len int32
		_   int32
		buf unsafe.Pointer
	}{len: size * int32(len(reqs)), buf: unsafe.Pointer(&reqs[0])}
	if err := ioctl(fd, unix.SIOCGIFCONF, unsafe.Pointer(&conf)); err != nil {
		return nil, os.NewSyscallError("SIOCGIFCONF", err)
	}

	var ret []netmon.Interface
	byName := map[string]int{}
	for _, r := range reqs[:conf.len/size] {
		label, _, _ := bytes.Cut(r.name[:], []byte{0})
		ip := net.IPv4(r.data[4], r.data[5], r.data[6], r.data[7]).To4()

		get := func(req uint) (d [24]byte, ok bool) {
			q := ifreq{name: r.name}
			ok = ioctl(fd, req, unsafe.Pointer(&q)) == nil
			return q.data, ok
		}
		mask := net.CIDRMask(32, 32)
		if d, ok := get(unix.SIOCGIFNETMASK); ok {
			mask = net.IPv4Mask(d[4], d[5], d[6], d[7])
		}
		addr := &net.IPNet{IP: ip, Mask: mask}

		name, _, _ := bytes.Cut(label, []byte{':'}) // "wlan0:1" is an alias
		if i, ok := byName[string(name)]; ok {
			ret[i].AltAddrs = append(ret[i].AltAddrs, addr)
			continue
		}
		ifc := &net.Interface{Name: string(name)}
		if d, ok := get(unix.SIOCGIFINDEX); ok {
			ifc.Index = int(binary.NativeEndian.Uint32(d[:]))
		}
		if d, ok := get(unix.SIOCGIFMTU); ok {
			ifc.MTU = int(binary.NativeEndian.Uint32(d[:]))
		}
		if d, ok := get(unix.SIOCGIFFLAGS); ok {
			f := binary.NativeEndian.Uint16(d[:])
			for _, m := range []struct {
				bit  uint16
				flag net.Flags
			}{
				{unix.IFF_UP, net.FlagUp}, {unix.IFF_BROADCAST, net.FlagBroadcast},
				{unix.IFF_LOOPBACK, net.FlagLoopback}, {unix.IFF_POINTOPOINT, net.FlagPointToPoint},
				{unix.IFF_MULTICAST, net.FlagMulticast}, {unix.IFF_RUNNING, net.FlagRunning},
			} {
				if f&m.bit != 0 {
					ifc.Flags |= m.flag
				}
			}
		}
		byName[string(name)] = len(ret)
		ret = append(ret, netmon.Interface{Interface: ifc, AltAddrs: []net.Addr{addr}})
	}
	return ret, nil
}
