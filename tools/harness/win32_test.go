//go:build windows

package main

import (
	"os"
	"testing"
)

// The supervisor enumerates windows every second for as long as a run lasts: a callback made per
// call ran out at about 2000 (half an hour). 3000 calls must not crash the process.
func TestWindowsOfManyCalls(t *testing.T) {
	for i := 0; i < 3000; i++ {
		windowsOf(os.Getpid())
		dialogText(0)
	}
}
