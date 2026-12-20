// Package server wires HTTP routes, instrumentation and structured logging.
package server

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"log/slog"
	"net/http"
	"runtime"
	"strconv"
	"sync/atomic"
	"time"

	"github.com/neehad/devops-task/internal/metrics"
)

// Info is static build/runtime metadata exposed by the service.
type Info struct {
	Version     string
	Commit      string
	Environment string
}

// Server holds handler dependencies.
type Server struct {
	info     Info
	log      *slog.Logger
	registry *metrics.Registry
	draining atomic.Bool

	requests  *metrics.Vec
	errors    *metrics.Vec
	latency   *metrics.HistogramVec
	inflight  *metrics.Vec
	goroutine *metrics.Vec
	heapBytes *metrics.Vec

	enableFault bool
}

// knownRoutes bounds the cardinality of the "path" metric label: anything not
// listed is reported as "other", so a scanner hitting random URLs cannot
// explode the number of Prometheus series.
var knownRoutes = map[string]struct{}{
	"/": {}, "/health": {}, "/metrics": {}, "/error": {},
}

// noisyRoutes are logged at DEBUG so probes and scrapes don't drown real traffic.
var noisyRoutes = map[string]struct{}{"/health": {}, "/metrics": {}}

// New builds a Server. enableFault turns on GET /error, which always returns
// 500; it exists only to demo alerting and dashboards and is off by default.
func New(info Info, log *slog.Logger, enableFault bool) *Server {
	r := metrics.NewRegistry()
	s := &Server{
		info:        info,
		log:         log,
		registry:    r,
		enableFault: enableFault,
		requests: metrics.NewCounterVec(r, "http_requests_total",
			"Total HTTP requests processed, by method, route and status code.", "method", "path", "status"),
		errors: metrics.NewCounterVec(r, "http_request_errors_total",
			"Total HTTP requests that resulted in a 5xx response.", "method", "path"),
		latency: metrics.NewHistogramVec(r, "http_request_duration_seconds",
			"HTTP request latency in seconds.", metrics.DefaultBuckets, "method", "path"),
		inflight: metrics.NewGaugeVec(r, "http_requests_in_flight",
			"Number of HTTP requests currently being served."),
		goroutine: metrics.NewGaugeVec(r, "go_goroutines", "Number of goroutines that currently exist."),
		heapBytes: metrics.NewGaugeVec(r, "go_memstats_heap_alloc_bytes", "Bytes of allocated heap objects."),
	}
	metrics.NewGaugeVec(r, "app_info", "Build and runtime information (value is always 1).",
		"version", "commit", "env").Set(1, info.Version, info.Commit, info.Environment)
	metrics.NewGaugeVec(r, "process_start_time_seconds",
		"Start time of the process since unix epoch in seconds.").Set(float64(time.Now().Unix()))
	return s
}

// SetDraining flips /health to 503 so load balancers stop sending new traffic
// while in-flight requests finish during graceful shutdown.
func (s *Server) SetDraining() { s.draining.Store(true) }

// Handler returns the fully wrapped HTTP handler.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", s.handleRoot)
	mux.HandleFunc("GET /health", s.handleHealth)
	mux.HandleFunc("GET /metrics", s.handleMetrics)
	if s.enableFault {
		mux.HandleFunc("GET /error", s.handleError)
	}
	return s.instrument(s.recoverer(mux))
}

func (s *Server) handleRoot(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{
		"message": "Hello from DevOps Task!",
		"status":  "running",
		"version": s.info.Version,
	})
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	if s.draining.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "draining"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) handleMetrics(w http.ResponseWriter, _ *http.Request) {
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	s.goroutine.Set(float64(runtime.NumGoroutine()))
	s.heapBytes.Set(float64(ms.HeapAlloc))

	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	s.registry.Render(w)
}

func (s *Server) handleError(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "simulated failure"})
}

// recoverer turns a handler panic into a 500 and an ERROR log line instead of
// killing the connection silently.
func (s *Server) recoverer(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if rec := recover(); rec != nil {
				s.log.Error("panic recovered", "panic", rec, "path", r.URL.Path)
				writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "internal server error"})
			}
		}()
		next.ServeHTTP(w, r)
	})
}

// instrument records metrics and writes one structured access-log line per request.
func (s *Server) instrument(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		route := r.URL.Path
		if _, ok := knownRoutes[route]; !ok {
			route = "other"
		}

		reqID := r.Header.Get("X-Request-ID")
		if reqID == "" {
			reqID = newRequestID()
		}
		w.Header().Set("X-Request-ID", reqID)

		s.inflight.Add(1)
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)
		s.inflight.Add(-1)

		dur := time.Since(start)
		status := strconv.Itoa(rec.status)
		s.requests.Inc(r.Method, route, status)
		s.latency.Observe(dur.Seconds(), r.Method, route)
		if rec.status >= 500 {
			s.errors.Inc(r.Method, route)
		}

		level := slog.LevelInfo
		switch {
		case rec.status >= 500:
			level = slog.LevelError
		case rec.status >= 400:
			level = slog.LevelWarn
		default:
			if _, noisy := noisyRoutes[route]; noisy {
				level = slog.LevelDebug
			}
		}
		s.log.LogAttrs(r.Context(), level, "http request",
			slog.String("request_id", reqID),
			slog.String("method", r.Method),
			slog.String("path", r.URL.Path),
			slog.String("route", route),
			slog.Int("status", rec.status),
			slog.Float64("duration_ms", float64(dur.Microseconds())/1000),
			slog.Int("bytes", rec.bytes),
			slog.String("remote_addr", r.RemoteAddr),
			slog.String("user_agent", r.UserAgent()),
		)
	})
}

type statusRecorder struct {
	http.ResponseWriter
	status      int
	bytes       int
	wroteHeader bool
}

func (r *statusRecorder) WriteHeader(code int) {
	if !r.wroteHeader {
		r.status = code
		r.wroteHeader = true
	}
	r.ResponseWriter.WriteHeader(code)
}

func (r *statusRecorder) Write(b []byte) (int, error) {
	r.wroteHeader = true
	n, err := r.ResponseWriter.Write(b)
	r.bytes += n
	return n, err
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func newRequestID() string {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "unknown"
	}
	return hex.EncodeToString(b[:])
}
