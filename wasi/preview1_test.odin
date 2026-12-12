package wasi

import w "../wasmo"
import "core:testing"

@(test)
argument_layout :: proc(t: ^testing.T) {
	args := [2]string{"app", "42"}
	h := Host {
		args = args[:],
	}
	buf: [64]byte
	testing.expect(t, syscall(&h, "args_sizes_get", buf[:], {0 = 0, 1 = 4}, nil) == 0)
	testing.expect(t, get(buf[:], 0) == 2 && get(buf[:], 4) == 7)
	testing.expect(t, syscall(&h, "args_get", buf[:], {0 = 0, 1 = 8}, nil) == 0)
	testing.expect(t, get(buf[:], 0) == 8 && get(buf[:], 4) == 12)
	testing.expect(t, string(buf[8:15]) == "app\x0042\x00")
	testing.expect(t, syscall(&h, "args_get", buf[:], {0 = 0, 1 = 60}, nil) == 21)
	testing.expect(t, syscall(&h, "random_get", buf[:], {0 = 63, 1 = 2}, nil) == 21)
}

@(test)
descriptor_boundaries :: proc(t: ^testing.T) {
	buf: [64]byte
	host: Host
	args: [4]w.Value
	testing.expect(t, syscall(&host, "fd_write", buf[:], {0 = 1, 1 = 60, 2 = 2, 3 = 0}, args[:]) == 21)
	testing.expect(t, syscall(&host, "fd_read", buf[:], {0 = 8, 1 = 0, 2 = 1, 3 = 0}, args[:]) == 8)
	testing.expect(t, syscall(&host, "fd_prestat_get", buf[:], {0 = 3, 1 = 0}, args[:]) == 8)
	testing.expect(t, syscall(&host, "sock_recv", buf[:], {}, nil) == 52)
	host.directory = "."
	copy(buf[:], transmute([]byte)string("../outside"))
	_, err := resolve(&host, 3, buf[:], 0, 10)
	testing.expect(t, err == 76)
}
