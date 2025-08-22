//go:build linux

package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"time"

	"golang.org/x/sys/unix"
)

type ctxKey int

const (
	tcpMetricsKey ctxKey = iota
	tcpMCKey
)

type TCPMetrics struct {
	RemoteAddr string `json:"remote_addr"`
	LocalAddr  string `json:"local_addr"`
	SndMSS     int    `json:"snd_mss,omitempty"`
	RcvMSS     int    `json:"rcv_mss,omitempty"`
	TCPMaxSeg  int    `json:"tcp_maxseg,omitempty"`
}

// Wrap the TLS connection so we can resample tcp_info after the first read.
type metricsConn struct {
	net.Conn
	tcpUnder  *net.TCPConn
	m         TCPMetrics
	inBytes   int
	resampled bool
}

func (mc *metricsConn) Read(b []byte) (int, error) {
	n, err := mc.Conn.Read(b)
	if n > 0 && !mc.resampled {
		// Resample right after the first application read to let rcv_mss update
		m2 := collectTCPMetrics(mc.tcpUnder)
		mc.m.SndMSS = m2.SndMSS
		mc.m.RcvMSS = m2.RcvMSS
		mc.m.TCPMaxSeg = m2.TCPMaxSeg
		mc.resampled = true
	}
	mc.inBytes += n
	return n, err
}

type tcpTLSListener struct {
	inner     *net.TCPListener
	tlsConfig *tls.Config
}

func (l *tcpTLSListener) Accept() (net.Conn, error) {
	tcpConn, err := l.inner.AcceptTCP()
	if err != nil {
		return nil, err
	}
	_ = tcpConn.SetKeepAlive(true)
	_ = tcpConn.SetKeepAlivePeriod(3 * time.Minute)

	// Initial snapshot (may show rcv_mss=536 before any reads)
	metrics := collectTCPMetrics(tcpConn)

	// Wrap with TLS for http.Server but keep raw TCP for later resampling
	tlsConn := tls.Server(tcpConn, l.tlsConfig)
	return &metricsConn{Conn: tlsConn, tcpUnder: tcpConn, m: metrics}, nil
}

func (l *tcpTLSListener) Close() error   { return l.inner.Close() }
func (l *tcpTLSListener) Addr() net.Addr { return l.inner.Addr() }

// Collect minimal tcp_info + TCP_MAXSEG
func collectTCPMetrics(c *net.TCPConn) TCPMetrics {
	m := TCPMetrics{
		RemoteAddr: c.RemoteAddr().String(),
		LocalAddr:  c.LocalAddr().String(),
	}
	rc, err := c.SyscallConn()
	if err != nil {
		return m
	}
	_ = rc.Control(func(fd uintptr) {
		// New x/sys/unix API: returns (*TCPInfo, error)
		if ti, err := unix.GetsockoptTCPInfo(int(fd), unix.SOL_TCP, unix.TCP_INFO); err == nil && ti != nil {
			m.SndMSS = int(ti.Snd_mss)
			m.RcvMSS = int(ti.Rcv_mss)
		}
		if v, err := unix.GetsockoptInt(int(fd), unix.SOL_TCP, unix.TCP_MAXSEG); err == nil {
			m.TCPMaxSeg = v
		}
	})
	return m
}

func main() {
	addr := envOr("ADDR", ":8443")

	// Load cert/key from image (overridable via env)
	certPath := envOr("CERT_PATH", "/app/cert.crt")
	keyPath := envOr("KEY_PATH", "/app/key.key")

	cert, err := tls.LoadX509KeyPair(certPath, keyPath)
	if err != nil {
		log.Fatalf("failed to load cert/key: %v", err)
	}

	tlsConf := &tls.Config{
		Certificates: []tls.Certificate{cert},
		MinVersion:   tls.VersionTLS12,
		MaxVersion:   tls.VersionTLS12,
		CipherSuites: []uint16{
			tls.TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,
			tls.TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,
			tls.TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305,
		},
		NextProtos: []string{"http/1.1"}, // explicitly no HTTP/2
	}

	la, err := net.ResolveTCPAddr("tcp", addr)
	if err != nil {
		log.Fatalf("resolve addr: %v", err)
	}
	tcpLn, err := net.ListenTCP("tcp", la)
	if err != nil {
		log.Fatalf("listen tcp: %v", err)
	}
	defer tcpLn.Close()

	ln := &tcpTLSListener{inner: tcpLn, tlsConfig: tlsConf}

	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintln(w, "hello over TLS 1.2 👋")
	})
	mux.HandleFunc("/mss", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")

		// Pull the live metrics pointer and the metricsConn (for just-in-time refresh)
		mptr, ok := r.Context().Value(tcpMetricsKey).(*TCPMetrics)
		if !ok || mptr == nil {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		if mc, ok := r.Context().Value(tcpMCKey).(*metricsConn); ok && mc != nil && mc.tcpUnder != nil {
			m2 := collectTCPMetrics(mc.tcpUnder)
			mptr.SndMSS = m2.SndMSS
			mptr.RcvMSS = m2.RcvMSS
			mptr.TCPMaxSeg = m2.TCPMaxSeg
		}
		_ = json.NewEncoder(w).Encode(mptr)
	})

	srv := &http.Server{
		Handler:      mux,
		TLSNextProto: map[string]func(*http.Server, *tls.Conn, http.Handler){}, // disable HTTP/2
		ConnContext: func(ctx context.Context, c net.Conn) context.Context {
			if mc, ok := c.(*metricsConn); ok {
				log.Printf("conn %s -> %s snd_mss=%d rcv_mss=%d maxseg=%d",
					mc.m.RemoteAddr, mc.m.LocalAddr, mc.m.SndMSS, mc.m.RcvMSS, mc.m.TCPMaxSeg)
				ctx = context.WithValue(ctx, tcpMetricsKey, &mc.m) // store pointer so updates are visible
				ctx = context.WithValue(ctx, tcpMCKey, mc)         // store conn for JIT refresh
				return ctx
			}
			return ctx
		},
	}

	log.Printf("listening on https://%s (TLS1.2 only)", addr)
	if err := srv.Serve(ln); err != nil && err != http.ErrServerClosed {
		log.Fatalf("server error: %v", err)
	}
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}
