package main

import (
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
)

func portOf(t *testing.T, srv *httptest.Server) int {
	t.Helper()
	return srv.Listener.Addr().(*net.TCPAddr).Port
}

func TestProbeHealthy(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {}))
	defer srv.Close()
	if code := probe(portOf(t, srv)); code != 0 {
		t.Fatalf("probe = %d, want 0", code)
	}
}

func TestProbeUnhealthy(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer srv.Close()
	if code := probe(portOf(t, srv)); code != 1 {
		t.Fatalf("probe = %d, want 1", code)
	}
}

func TestProbeConnectionRefused(t *testing.T) {
	srv := httptest.NewServer(http.NotFoundHandler())
	port := portOf(t, srv)
	srv.Close()
	if code := probe(port); code != 1 {
		t.Fatalf("probe = %d, want 1", code)
	}
}
