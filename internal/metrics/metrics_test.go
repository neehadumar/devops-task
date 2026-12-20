package metrics

import (
	"bytes"
	"strings"
	"sync"
	"testing"
)

func TestCounterExposition(t *testing.T) {
	r := NewRegistry()
	c := NewCounterVec(r, "reqs_total", "Total requests.", "path", "code")
	c.Inc("/", "200")
	c.Inc("/", "200")
	c.Add(3, "/health", "200")

	var buf bytes.Buffer
	r.Render(&buf)
	out := buf.String()

	for _, want := range []string{
		"# HELP reqs_total Total requests.\n",
		"# TYPE reqs_total counter\n",
		`reqs_total{path="/",code="200"} 2` + "\n",
		`reqs_total{path="/health",code="200"} 3` + "\n",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("output missing %q\n---\n%s", want, out)
		}
	}
}

func TestCounterRejectsNegative(t *testing.T) {
	defer func() {
		if recover() == nil {
			t.Fatal("expected panic on negative counter add")
		}
	}()
	NewCounterVec(NewRegistry(), "c", "h").Add(-1)
}

func TestGaugeSet(t *testing.T) {
	r := NewRegistry()
	g := NewGaugeVec(r, "app_info", "Info.", "version")
	g.Set(1, "1.2.3")
	if got := g.Value("1.2.3"); got != 1 {
		t.Fatalf("gauge = %v, want 1", got)
	}
}

func TestHistogramCumulativeBuckets(t *testing.T) {
	r := NewRegistry()
	h := NewHistogramVec(r, "lat_seconds", "Latency.", []float64{0.1, 0.5, 1}, "path")
	for _, v := range []float64{0.05, 0.1, 0.3, 0.7, 2} {
		h.Observe(v, "/")
	}

	var buf bytes.Buffer
	r.Render(&buf)
	out := buf.String()

	for _, want := range []string{
		"# TYPE lat_seconds histogram\n",
		`lat_seconds_bucket{path="/",le="0.1"} 2` + "\n", // 0.05, 0.1 (le is inclusive)
		`lat_seconds_bucket{path="/",le="0.5"} 3` + "\n",
		`lat_seconds_bucket{path="/",le="1"} 4` + "\n",
		`lat_seconds_bucket{path="/",le="+Inf"} 5` + "\n",
		`lat_seconds_sum{path="/"} 3.15` + "\n",
		`lat_seconds_count{path="/"} 5` + "\n",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("output missing %q\n---\n%s", want, out)
		}
	}
}

func TestLabelEscaping(t *testing.T) {
	r := NewRegistry()
	c := NewCounterVec(r, "c_total", "h", "v")
	c.Inc("a\"b\\c\nd")
	var buf bytes.Buffer
	r.Render(&buf)
	if want := `c_total{v="a\"b\\c\nd"} 1`; !strings.Contains(buf.String(), want) {
		t.Fatalf("escaping wrong, want %q in\n%s", want, buf.String())
	}
}

func TestDuplicateRegistrationPanics(t *testing.T) {
	r := NewRegistry()
	NewCounterVec(r, "dup", "h")
	defer func() {
		if recover() == nil {
			t.Fatal("expected panic on duplicate registration")
		}
	}()
	NewCounterVec(r, "dup", "h")
}

func TestConcurrentUse(t *testing.T) {
	r := NewRegistry()
	c := NewCounterVec(r, "c_total", "h", "k")
	h := NewHistogramVec(r, "h_seconds", "h", DefaultBuckets, "k")
	var wg sync.WaitGroup
	for i := 0; i < 50; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 100; j++ {
				c.Inc("x")
				h.Observe(0.01, "x")
				var buf bytes.Buffer
				r.Render(&buf)
			}
		}()
	}
	wg.Wait()
	if got := c.Value("x"); got != 5000 {
		t.Fatalf("counter = %v, want 5000", got)
	}
	if got := h.Count("x"); got != 5000 {
		t.Fatalf("histogram count = %v, want 5000", got)
	}
}
