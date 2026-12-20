package server

import (
	"bytes"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func newTestServer(t *testing.T, fault bool) (*Server, *bytes.Buffer) {
	t.Helper()
	var logs bytes.Buffer
	log := slog.New(slog.NewJSONHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	return New(Info{Version: "1.2.3", Commit: "abc123", Environment: "test"}, log, fault), &logs
}

func do(t *testing.T, h http.Handler, method, path string) *httptest.ResponseRecorder {
	t.Helper()
	rr := httptest.NewRecorder()
	h.ServeHTTP(rr, httptest.NewRequest(method, path, nil))
	return rr
}

func TestRoot(t *testing.T) {
	s, _ := newTestServer(t, false)
	rr := do(t, s.Handler(), http.MethodGet, "/")

	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rr.Code)
	}
	if ct := rr.Header().Get("Content-Type"); ct != "application/json" {
		t.Fatalf("content-type = %q", ct)
	}
	var body map[string]string
	if err := json.Unmarshal(rr.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"message": "Hello from DevOps Task!", "status": "running", "version": "1.2.3"}
	for k, v := range want {
		if body[k] != v {
			t.Errorf("%s = %q, want %q", k, body[k], v)
		}
	}
	if len(body) != len(want) {
		t.Errorf("unexpected extra fields: %v", body)
	}
}

func TestHealth(t *testing.T) {
	s, _ := newTestServer(t, false)
	h := s.Handler()

	if rr := do(t, h, http.MethodGet, "/health"); rr.Code != http.StatusOK || !strings.Contains(rr.Body.String(), `"ok"`) {
		t.Fatalf("healthy: got %d %s", rr.Code, rr.Body)
	}

	s.SetDraining()
	if rr := do(t, h, http.MethodGet, "/health"); rr.Code != http.StatusServiceUnavailable {
		t.Fatalf("draining: status = %d, want 503", rr.Code)
	}
}

func TestMetricsExposition(t *testing.T) {
	s, _ := newTestServer(t, false)
	h := s.Handler()

	do(t, h, http.MethodGet, "/")
	do(t, h, http.MethodGet, "/")
	do(t, h, http.MethodGet, "/does-not-exist")

	rr := do(t, h, http.MethodGet, "/metrics")
	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d", rr.Code)
	}
	if ct := rr.Header().Get("Content-Type"); !strings.HasPrefix(ct, "text/plain; version=0.0.4") {
		t.Fatalf("content-type = %q", ct)
	}
	body, _ := io.ReadAll(rr.Body)
	out := string(body)

	for _, want := range []string{
		"# TYPE http_requests_total counter",
		`http_requests_total{method="GET",path="/",status="200"} 2`,
		`http_requests_total{method="GET",path="other",status="404"} 1`,
		"# TYPE http_request_errors_total counter",
		"# TYPE http_request_duration_seconds histogram",
		`http_request_duration_seconds_bucket{method="GET",path="/",le="+Inf"} 2`,
		`http_request_duration_seconds_count{method="GET",path="/"} 2`,
		`app_info{version="1.2.3",commit="abc123",env="test"} 1`,
		"# TYPE go_goroutines gauge",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("metrics missing %q", want)
		}
	}
	if strings.Contains(out, "does-not-exist") {
		t.Error("unknown path leaked into metric labels (cardinality risk)")
	}
}

func TestErrorCounting(t *testing.T) {
	s, logs := newTestServer(t, true)
	h := s.Handler()

	if rr := do(t, h, http.MethodGet, "/error"); rr.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want 500", rr.Code)
	}
	if got := s.errors.Value("GET", "/error"); got != 1 {
		t.Fatalf("error counter = %v, want 1", got)
	}
	if !strings.Contains(logs.String(), `"level":"ERROR"`) {
		t.Fatalf("5xx should log at ERROR, logs:\n%s", logs)
	}
}

func TestFaultEndpointDisabledByDefault(t *testing.T) {
	s, _ := newTestServer(t, false)
	if rr := do(t, s.Handler(), http.MethodGet, "/error"); rr.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", rr.Code)
	}
}

func TestMethodNotAllowed(t *testing.T) {
	s, _ := newTestServer(t, false)
	if rr := do(t, s.Handler(), http.MethodPost, "/health"); rr.Code != http.StatusMethodNotAllowed {
		t.Fatalf("status = %d, want 405", rr.Code)
	}
}

func TestStructuredAccessLog(t *testing.T) {
	s, logs := newTestServer(t, false)
	do(t, s.Handler(), http.MethodGet, "/")

	line := strings.TrimSpace(strings.Split(logs.String(), "\n")[0])
	var entry map[string]any
	if err := json.Unmarshal([]byte(line), &entry); err != nil {
		t.Fatalf("log line is not JSON: %q", line)
	}
	for _, k := range []string{"time", "level", "msg", "request_id", "method", "path", "status", "duration_ms"} {
		if _, ok := entry[k]; !ok {
			t.Errorf("log entry missing %q: %v", k, entry)
		}
	}
	if entry["level"] != "INFO" || entry["path"] != "/" {
		t.Errorf("unexpected entry: %v", entry)
	}
}

func TestProbeLogsAreDebug(t *testing.T) {
	s, logs := newTestServer(t, false)
	do(t, s.Handler(), http.MethodGet, "/health")
	if !strings.Contains(logs.String(), `"level":"DEBUG"`) {
		t.Fatalf("health probe should log at DEBUG, got:\n%s", logs)
	}
}

func TestRequestIDPropagation(t *testing.T) {
	s, _ := newTestServer(t, false)
	req := httptest.NewRequest(http.MethodGet, "/", nil)
	req.Header.Set("X-Request-ID", "trace-me")
	rr := httptest.NewRecorder()
	s.Handler().ServeHTTP(rr, req)
	if got := rr.Header().Get("X-Request-ID"); got != "trace-me" {
		t.Fatalf("X-Request-ID = %q, want trace-me", got)
	}

	rr = do(t, s.Handler(), http.MethodGet, "/")
	if len(rr.Header().Get("X-Request-ID")) != 16 {
		t.Fatalf("expected generated 16-char request id, got %q", rr.Header().Get("X-Request-ID"))
	}
}

func TestPanicRecovery(t *testing.T) {
	s, logs := newTestServer(t, false)
	h := s.instrument(s.recoverer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		panic("boom")
	})))
	rr := do(t, h, http.MethodGet, "/")
	if rr.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want 500", rr.Code)
	}
	if !strings.Contains(logs.String(), "panic recovered") {
		t.Fatal("panic was not logged")
	}
}
