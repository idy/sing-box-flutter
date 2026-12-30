// SPDX-License-Identifier: GPL-3.0-or-later
package libbox

import (
	"context"
	"net"
	"sync/atomic"

	"github.com/sagernet/sing-box/adapter"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/bufio"
	N "github.com/sagernet/sing/common/network"
)

var (
	_ adapter.ConnectionTracker = (*trafficTracker)(nil)
	_ tun.FlowTracker           = (*trafficTracker)(nil)
)

// trafficTracker counts monotonic uplink and downlink bytes routed through a
// single box instance using lock-free atomics and zero allocations per I/O op.
type trafficTracker struct {
	upload        atomic.Int64
	download      atomic.Int64
	readCounters  []N.CountFunc
	writeCounters []N.CountFunc
}

func newTrafficTracker() *trafficTracker {
	tracker := &trafficTracker{}
	tracker.readCounters = []N.CountFunc{func(n int64) {
		if n > 0 {
			tracker.upload.Add(n)
		}
	}}
	tracker.writeCounters = []N.CountFunc{func(n int64) {
		if n > 0 {
			tracker.download.Add(n)
		}
	}}
	return tracker
}

func (t *trafficTracker) UploadBytes() int64 {
	return t.upload.Load()
}

func (t *trafficTracker) DownloadBytes() int64 {
	return t.download.Load()
}

func (t *trafficTracker) RoutedConnection(_ context.Context, conn net.Conn, _ adapter.InboundContext, _ adapter.Rule, _ adapter.Outbound) net.Conn {
	return bufio.NewCounterConn(conn, t.readCounters, t.writeCounters)
}

func (t *trafficTracker) RoutedPacketConnection(_ context.Context, conn N.PacketConn, _ adapter.InboundContext, _ adapter.Rule, _ adapter.Outbound) N.PacketConn {
	return bufio.NewCounterPacketConn(conn, t.readCounters, t.writeCounters)
}

func (t *trafficTracker) RoutedFlow(_ context.Context, _ adapter.InboundContext, _ adapter.Rule, _ adapter.Outbound) tun.FlowTracker {
	return t
}

func (t *trafficTracker) AttachFlow(tun.FlowHandle) {}

func (t *trafficTracker) CountForward(n int) {
	if n > 0 {
		t.upload.Add(int64(n))
	}
}

func (t *trafficTracker) CountReverse(n int) {
	if n > 0 {
		t.download.Add(int64(n))
	}
}

func (t *trafficTracker) FlowEstablished() {}

func (t *trafficTracker) CloseFlow(tun.FlowCloseReason) {}
