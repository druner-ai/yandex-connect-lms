package main

// Environment self-test helpers (P0-A): ABI/static linking, TLS roots.

import (
	"crypto/x509"
	"debug/elf"
	"fmt"
	"runtime"
)

func isStatic() bool {
	// A statically linked ELF has no PT_INTERP program header.
	f, err := elf.Open("/proc/self/exe")
	if err != nil {
		return false
	}
	defer f.Close()
	for _, p := range f.Progs {
		if p.Type == elf.PT_INTERP {
			return false
		}
	}
	return true
}

func checkTLSRoots() (bool, string) {
	pool, err := x509.SystemCertPool()
	if err != nil {
		return false, fmt.Sprintf("system cert pool unavailable: %v", err)
	}
	// Count roots without network access.
	n := 0
	subjects := pool.Subjects()
	for range subjects {
		n++
	}
	if n == 0 {
		return false, "cert pool is empty"
	}
	return true, fmt.Sprintf("system cert pool OK (%d roots), GOOS=%s", n, runtime.GOOS)
}
