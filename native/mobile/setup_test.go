// SPDX-License-Identifier: GPL-3.0-or-later
package libbox

import (
	"runtime/debug"
	"testing"
)

func TestApplyMemoryPolicySetsIOSGCPercentAndMemoryLimit(t *testing.T) {
	originalGC := debug.SetGCPercent(-1)
	debug.SetGCPercent(originalGC)
	originalLimit := debug.SetMemoryLimit(-1)
	t.Cleanup(func() {
		debug.SetGCPercent(originalGC)
		debug.SetMemoryLimit(originalLimit)
	})

	// Disabled OOM killer must leave runtime GC and memory limit unchanged.
	debug.SetGCPercent(100)
	debug.SetMemoryLimit(128 * 1024 * 1024)
	applyMemoryPolicy(true, false, 0)
	if got := debug.SetGCPercent(100); got != 100 {
		t.Fatalf("disabled OOM killer changed GCPercent to %d", got)
	}
	if got := debug.SetMemoryLimit(-1); got != 128*1024*1024 {
		t.Fatalf("disabled OOM killer changed MemoryLimit to %d", got)
	}

	// Non-iOS with explicit budget sets memory limit without forcing iOS GC%.
	debug.SetGCPercent(100)
	applyMemoryPolicy(false, true, 100*1024*1024)
	if got := debug.SetGCPercent(100); got != 100 {
		t.Fatalf("non-iOS policy changed GCPercent to %d", got)
	}
	if got := debug.SetMemoryLimit(-1); got != 80*1024*1024 {
		t.Fatalf("non-iOS MemoryLimit = %d, want %d", got, 80*1024*1024)
	}

	// iOS with default 0 budget enforces 50 MiB (40 MiB Go heap limit) + GCPercent=50.
	debug.SetGCPercent(100)
	applyMemoryPolicy(true, true, 0)
	if got := debug.SetGCPercent(100); got != defaultAppleNetworkExtensionGCPercent {
		t.Fatalf("iOS GCPercent = %d, want %d", got, defaultAppleNetworkExtensionGCPercent)
	}
	wantLimit := int64(defaultAppleNetworkExtensionMemoryLimit / 5 * 4)
	if got := debug.SetMemoryLimit(-1); got != wantLimit {
		t.Fatalf("iOS MemoryLimit = %d, want %d", got, wantLimit)
	}

	// iOS with custom budget still enforces GCPercent=50.
	debug.SetGCPercent(100)
	applyMemoryPolicy(true, true, 60*1024*1024)
	if got := debug.SetGCPercent(100); got != defaultAppleNetworkExtensionGCPercent {
		t.Fatalf("iOS custom-budget GCPercent = %d, want %d", got, defaultAppleNetworkExtensionGCPercent)
	}
	if got := debug.SetMemoryLimit(-1); got != 60*1024*1024/5*4 {
		t.Fatalf("iOS custom MemoryLimit = %d, want %d", got, 60*1024*1024/5*4)
	}
}
