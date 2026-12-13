#+build windows
package engine

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	GetCurrentThreadStackLimits :: proc(low_limit: ^uintptr, high_limit: ^uintptr) ---
}

@(private)
stack_os_low_limit :: proc() -> uintptr {
	low, high: uintptr
	GetCurrentThreadStackLimits(&low, &high)
	return low
}
