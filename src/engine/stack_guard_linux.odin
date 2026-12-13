#+build linux
package engine

import "core:sys/posix"

foreign import libc "system:c"

foreign libc {
	// A GNU extension: the attributes of a running thread, its stack included.
	pthread_getattr_np :: proc "c" (thread: posix.pthread_t, attr: ^posix.pthread_attr_t) -> posix.Errno ---
}

@(private)
stack_os_low_limit :: proc() -> uintptr {
	attr: posix.pthread_attr_t
	if pthread_getattr_np(posix.pthread_self(), &attr) != .NONE do return 0
	defer posix.pthread_attr_destroy(&attr)
	address: [^]byte
	size: uint
	if posix.pthread_attr_getstack(&attr, &address, &size) != .NONE do return 0
	return uintptr(address)
}
