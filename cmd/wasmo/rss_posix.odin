#+build !windows
package main

import "core:sys/posix"
import "core:fmt"

print_peak_rss :: proc() {
	rss: posix.rusage
	if posix.getrusage(.SELF, &rss) == .OK {
		scale := 1024 if ODIN_OS == .Linux else 1
		fmt.eprintln("Peak RSS bytes", int(rss.ru_maxrss) * scale)
	}
}
