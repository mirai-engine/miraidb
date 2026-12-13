#+build !windows
#+build !linux
package engine

// Where the stack ends is not asked for on this platform: nesting is bounded by
// its counts alone.
@(private)
stack_os_low_limit :: proc() -> uintptr {
	return 0
}
