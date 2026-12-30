// SPDX-License-Identifier: GPL-3.0-or-later
package libbox

import (
	"bytes"
	"context"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/buf"
	"github.com/sagernet/sing/common/bufio"
	"github.com/sagernet/sing/common/json"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
)

type memoryPacketConn struct {
	mu          sync.Mutex
	readQueue   [][]byte
	written     [][]byte
	destination M.Socksaddr
}

func (c *memoryPacketConn) ReadPacket(buffer *buf.Buffer) (M.Socksaddr, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.readQueue) == 0 {
		return M.Socksaddr{}, io.EOF
	}
	payload := c.readQueue[0]
	c.readQueue = c.readQueue[1:]
	if _, err := buffer.Write(payload); err != nil {
		return M.Socksaddr{}, err
	}
	return c.destination, nil
}

func (c *memoryPacketConn) WritePacket(buffer *buf.Buffer, _ M.Socksaddr) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.written = append(c.written, append([]byte(nil), buffer.Bytes()...))
	buffer.Release()
	return nil
}

func (c *memoryPacketConn) Close() error                       { return nil }
func (c *memoryPacketConn) LocalAddr() net.Addr                { return nil }
func (c *memoryPacketConn) SetDeadline(time.Time) error        { return nil }
func (c *memoryPacketConn) SetReadDeadline(time.Time) error    { return nil }
func (c *memoryPacketConn) SetWriteDeadline(time.Time) error   { return nil }

func TestTrafficTrackerCountsStreamConnections(t *testing.T) {
	tracker := newTrafficTracker()
	client, inbound := net.Pipe()
	defer client.Close()
	defer inbound.Close()

	wrapped := tracker.RoutedConnection(context.Background(), inbound, adapter.InboundContext{}, nil, nil)
	if _, ok := wrapped.(N.ReadCounter); !ok {
		t.Fatal("wrapped stream conn lost ReadCounter support")
	}
	if _, ok := wrapped.(N.WriteCounter); !ok {
		t.Fatal("wrapped stream conn lost WriteCounter support")
	}

	uploadPayload := []byte("hello-uplink-payload")
	downloadPayload := []byte("hello-downlink-response-bytes")

	errCh := make(chan error, 1)
	go func() {
		if _, err := client.Write(uploadPayload); err != nil {
			errCh <- err
			return
		}
		reply := make([]byte, len(downloadPayload))
		if _, err := io.ReadFull(client, reply); err != nil {
			errCh <- err
			return
		}
		if !bytes.Equal(reply, downloadPayload) {
			errCh <- io.ErrUnexpectedEOF
			return
		}
		errCh <- nil
	}()

	gotUpload := make([]byte, len(uploadPayload))
	if _, err := io.ReadFull(wrapped, gotUpload); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(gotUpload, uploadPayload) {
		t.Fatalf("unexpected upload payload: %q", gotUpload)
	}
	if _, err := wrapped.Write(downloadPayload); err != nil {
		t.Fatal(err)
	}
	if err := <-errCh; err != nil {
		t.Fatal(err)
	}

	// Also exercise bufio.Copy's UnwrapCountReader/UnwrapCountWriter path.
	client2, inbound2 := net.Pipe()
	defer client2.Close()
	defer inbound2.Close()
	wrapped2 := tracker.RoutedConnection(context.Background(), inbound2, adapter.InboundContext{}, nil, nil)
	copyPayload := []byte("copied-through-sing-bufio")
	go func() {
		_, _ = client2.Write(copyPayload)
		_ = client2.Close()
	}()
	var sink bytes.Buffer
	if _, err := bufio.Copy(&sink, wrapped2); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(sink.Bytes(), copyPayload) {
		t.Fatalf("unexpected copied payload: %q", sink.Bytes())
	}

	wantUpload := int64(len(uploadPayload) + len(copyPayload))
	wantDownload := int64(len(downloadPayload))
	if got := tracker.UploadBytes(); got != wantUpload {
		t.Fatalf("upload bytes = %d, want %d", got, wantUpload)
	}
	if got := tracker.DownloadBytes(); got != wantDownload {
		t.Fatalf("download bytes = %d, want %d", got, wantDownload)
	}
}

func TestTrafficTrackerCountsPacketConnectionsAndFlows(t *testing.T) {
	tracker := newTrafficTracker()
	dest := M.ParseSocksaddr("198.51.100.1:53")
	raw := &memoryPacketConn{
		destination: dest,
		readQueue:   [][]byte{[]byte("dns-query-1"), []byte("second-udp-packet")},
	}
	wrapped := tracker.RoutedPacketConnection(context.Background(), raw, adapter.InboundContext{}, nil, nil)
	if _, ok := wrapped.(N.PacketReadCounter); !ok {
		t.Fatal("wrapped packet conn lost PacketReadCounter support")
	}
	if _, ok := wrapped.(N.PacketWriteCounter); !ok {
		t.Fatal("wrapped packet conn lost PacketWriteCounter support")
	}

	var expectedUpload int64
	for _, want := range [][]byte{[]byte("dns-query-1"), []byte("second-udp-packet")} {
		buffer := buf.NewPacket()
		gotDest, err := wrapped.ReadPacket(buffer)
		if err != nil {
			buffer.Release()
			t.Fatal(err)
		}
		if gotDest != dest || !bytes.Equal(buffer.Bytes(), want) {
			buffer.Release()
			t.Fatalf("unexpected packet: dest=%v data=%q", gotDest, buffer.Bytes())
		}
		buffer.Release()
		expectedUpload += int64(len(want))
	}
	// EOF should not alter counters.
	eofBuf := buf.NewPacket()
	if _, err := wrapped.ReadPacket(eofBuf); err != io.EOF {
		eofBuf.Release()
		t.Fatalf("expected EOF, got %v", err)
	}
	eofBuf.Release()

	var expectedDownload int64
	for _, reply := range [][]byte{[]byte("dns-reply-1"), []byte("udp-downlink-chunk")} {
		buffer := buf.NewPacket()
		if _, err := buffer.Write(reply); err != nil {
			buffer.Release()
			t.Fatal(err)
		}
		if err := wrapped.WritePacket(buffer, dest); err != nil {
			t.Fatal(err)
		}
		expectedDownload += int64(len(reply))
	}

	flow := tracker.RoutedFlow(context.Background(), adapter.InboundContext{}, nil, nil)
	if flow == nil {
		t.Fatal("expected non-nil flow tracker")
	}
	flow.AttachFlow(nil)
	flow.FlowEstablished()
	flow.CountForward(321)
	flow.CountForward(0)
	flow.CountForward(-10)
	flow.CountReverse(654)
	flow.CountReverse(0)
	flow.CountReverse(-20)
	flow.CloseFlow(0)

	if got := tracker.UploadBytes(); got != expectedUpload+321 {
		t.Fatalf("upload bytes = %d, want %d", got, expectedUpload+321)
	}
	if got := tracker.DownloadBytes(); got != expectedDownload+654 {
		t.Fatalf("download bytes = %d, want %d", got, expectedDownload+654)
	}
}

func TestTrafficTrackerConcurrencySafety(t *testing.T) {
	tracker := newTrafficTracker()
	const workers = 8
	const iterations = 100
	streamUp := []byte("up-stream")
	streamDown := []byte("down-stream!")
	pktUp := []byte("pkt-up")
	pktDown := []byte("pkt-down!!")

	var wg sync.WaitGroup
	for range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			flow := tracker.RoutedFlow(context.Background(), adapter.InboundContext{}, nil, nil)
			for range iterations {
				client, inbound := net.Pipe()
				wrapped := tracker.RoutedConnection(context.Background(), inbound, adapter.InboundContext{}, nil, nil)
				done := make(chan struct{})
				go func() {
					defer close(done)
					_, _ = client.Write(streamUp)
					reply := make([]byte, len(streamDown))
					_, _ = io.ReadFull(client, reply)
					_ = client.Close()
				}()
				inBuf := make([]byte, len(streamUp))
				_, _ = io.ReadFull(wrapped, inBuf)
				_, _ = wrapped.Write(streamDown)
				_ = wrapped.Close()
				<-done

				rawPkt := &memoryPacketConn{readQueue: [][]byte{pktUp}}
				wrappedPkt := tracker.RoutedPacketConnection(context.Background(), rawPkt, adapter.InboundContext{}, nil, nil)
				rb := buf.NewPacket()
				_, _ = wrappedPkt.ReadPacket(rb)
				rb.Release()
				wb := buf.NewPacket()
				_, _ = wb.Write(pktDown)
				_ = wrappedPkt.WritePacket(wb, M.Socksaddr{})

				flow.CountForward(5)
				flow.CountReverse(7)
				_ = tracker.UploadBytes()
				_ = tracker.DownloadBytes()
			}
		}()
	}
	wg.Wait()

	wantUpload := int64(workers * iterations * (len(streamUp) + len(pktUp) + 5))
	wantDownload := int64(workers * iterations * (len(streamDown) + len(pktDown) + 7))
	if got := tracker.UploadBytes(); got != wantUpload {
		t.Fatalf("concurrent upload bytes = %d, want %d", got, wantUpload)
	}
	if got := tracker.DownloadBytes(); got != wantDownload {
		t.Fatalf("concurrent download bytes = %d, want %d", got, wantDownload)
	}
}

func TestCommandServerTrafficLifecycleAndReset(t *testing.T) {
	var engines []*fakeMobileEngine
	server := &CommandServer{newEngine: func(ctx context.Context, _ PlatformInterface, _ option.Options) (mobileEngine, error) {
		engine := &fakeMobileEngine{ctx: ctx}
		engines = append(engines, engine)
		return engine, nil
	}}
	defer server.Close()

	// Disconnected server always reports zeros.
	if server.TrafficUploadBytes() != 0 || server.TrafficDownloadBytes() != 0 || server.ConnectedAtMillis() != 0 {
		t.Fatal("idle CommandServer reported non-zero traffic stats")
	}

	beforeStart := time.Now().UnixMilli()
	if err := server.StartOrReloadService(lifecycleTestConfig, nil); err != nil {
		t.Fatal(err)
	}
	afterStart := time.Now().UnixMilli()
	first := engines[0]
	first.upload.Store(12345)
	first.download.Store(67890)

	if got := server.TrafficUploadBytes(); got != 12345 {
		t.Fatalf("upload = %d, want 12345", got)
	}
	if got := server.TrafficDownloadBytes(); got != 67890 {
		t.Fatalf("download = %d, want 67890", got)
	}
	if ts := server.ConnectedAtMillis(); ts < beforeStart || ts > afterStart {
		t.Fatalf("connectedAt = %d, want in [%d, %d]", ts, beforeStart, afterStart)
	}

	// Reload replaces the service with fresh zero counters.
	if err := server.StartOrReloadService(lifecycleTestConfig, nil); err != nil {
		t.Fatal(err)
	}
	if server.TrafficUploadBytes() != 0 || server.TrafficDownloadBytes() != 0 {
		t.Fatal("reload did not reset traffic counters")
	}
	if server.ConnectedAtMillis() <= 0 {
		t.Fatal("reload did not capture connectedAt")
	}
	engines[1].upload.Store(999)
	engines[1].download.Store(888)
	if server.TrafficUploadBytes() != 999 || server.TrafficDownloadBytes() != 888 {
		t.Fatal("reloaded engine stats were not exposed")
	}

	// CloseService clears exposed traffic and connectedAt.
	if err := server.CloseService(); err != nil {
		t.Fatal(err)
	}
	if server.TrafficUploadBytes() != 0 || server.TrafficDownloadBytes() != 0 || server.ConnectedAtMillis() != 0 {
		t.Fatal("CloseService did not reset traffic stats")
	}

	// Start again and permanently close the server.
	if err := server.StartOrReloadService(lifecycleTestConfig, nil); err != nil {
		t.Fatal(err)
	}
	engines[2].upload.Store(42)
	engines[2].download.Store(84)
	if err := server.CloseWithError(); err != nil {
		t.Fatal(err)
	}
	if server.TrafficUploadBytes() != 0 || server.TrafficDownloadBytes() != 0 || server.ConnectedAtMillis() != 0 {
		t.Fatal("closed CommandServer reported non-zero traffic stats")
	}
}

func TestStandalonePrepareAndActivateTrafficLifecycle(t *testing.T) {
	engine := &fakeMobileEngine{}
	server := &CommandServer{
		standalone: true,
		newEngine: func(ctx context.Context, _ PlatformInterface, _ option.Options) (mobileEngine, error) {
			engine.ctx = ctx
			return engine, nil
		},
	}
	defer server.Close()

	if _, err := server.PrepareService(lifecycleTestConfig, nil); err != nil {
		t.Fatal(err)
	}
	if server.TrafficUploadBytes() != 0 || server.TrafficDownloadBytes() != 0 || server.ConnectedAtMillis() != 0 {
		t.Fatal("prepared-only standalone service reported non-zero traffic")
	}
	if err := server.ActivateService(); err != nil {
		t.Fatal(err)
	}
	engine.upload.Store(111)
	engine.download.Store(222)
	if server.TrafficUploadBytes() != 111 || server.TrafficDownloadBytes() != 222 || server.ConnectedAtMillis() <= 0 {
		t.Fatal("activated standalone service did not expose traffic stats")
	}
	if err := server.CloseService(); err != nil {
		t.Fatal(err)
	}
	if server.TrafficUploadBytes() != 0 || server.TrafficDownloadBytes() != 0 || server.ConnectedAtMillis() != 0 {
		t.Fatal("stopped standalone service retained traffic stats")
	}
}

func TestBoxEngineRegistersTrafficTrackerAndCapturesConnectedAt(t *testing.T) {
	ctx := cacheTestContext(t.TempDir())
	options, err := json.UnmarshalExtendedContext[option.Options](ctx, []byte(`{"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}`))
	if err != nil {
		t.Fatal(err)
	}
	mobile, err := newBoxEngine(ctx, &monitorTestPlatform{}, options)
	if err != nil {
		t.Fatal(err)
	}
	engine := mobile.(*boxEngine)
	t.Cleanup(func() { _ = engine.Close() })

	if engine.tracker == nil {
		t.Fatal("boxEngine did not initialize trafficTracker")
	}
	if engine.TrafficUploadBytes() != 0 || engine.TrafficDownloadBytes() != 0 || engine.ConnectedAtMillis() != 0 {
		t.Fatal("unstarted boxEngine reported non-zero stats")
	}
	// Simulate bytes through the registered tracker and verify boxEngine exposes them.
	flow := engine.tracker.RoutedFlow(context.Background(), adapter.InboundContext{}, nil, nil)
	flow.CountForward(512)
	flow.CountReverse(1024)
	if engine.TrafficUploadBytes() != 512 || engine.TrafficDownloadBytes() != 1024 {
		t.Fatalf("boxEngine stats = (%d, %d), want (512, 1024)", engine.TrafficUploadBytes(), engine.TrafficDownloadBytes())
	}
	if err := engine.Close(); err != nil {
		t.Fatal(err)
	}
	if engine.ConnectedAtMillis() != 0 {
		t.Fatal("closed boxEngine retained connectedAt")
	}
}
