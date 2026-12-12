package main

import win "core:sys/windows"
import "core:fmt"

print_peak_rss :: proc() {
	counters: win.PROCESS_MEMORY_COUNTERS
	counters.cb = size_of(counters)
	if win.GetProcessMemoryInfo(win.GetCurrentProcess(), &counters, counters.cb) {
		fmt.eprintln("Peak RSS bytes", counters.PeakWorkingSetSize)
	}
}
