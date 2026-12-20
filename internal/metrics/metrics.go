// Package metrics implements a tiny, dependency-free Prometheus registry.
//
// Only the three metric types this service needs are supported (counter,
// gauge, histogram) and output follows the Prometheus text exposition format
// v0.0.4. Keeping this in the standard library means the final image carries
// zero third-party Go modules, which keeps the vulnerability surface minimal.
// Swapping to github.com/prometheus/client_golang later is a drop-in change
// confined to this package.
package metrics

import (
	"fmt"
	"io"
	"math"
	"sort"
	"strconv"
	"strings"
	"sync"
)

// DefaultBuckets mirrors prometheus.DefBuckets (seconds).
var DefaultBuckets = []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10}

type metricType string

const (
	typeCounter   metricType = "counter"
	typeGauge     metricType = "gauge"
	typeHistogram metricType = "histogram"
)

// Registry holds every metric family and renders them on demand.
type Registry struct {
	mu       sync.RWMutex
	families map[string]family
}

type family interface {
	name() string
	write(w io.Writer)
}

// NewRegistry returns an empty registry.
func NewRegistry() *Registry {
	return &Registry{families: map[string]family{}}
}

func (r *Registry) register(f family) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, dup := r.families[f.name()]; dup {
		panic("metrics: duplicate registration of " + f.name())
	}
	r.families[f.name()] = f
}

// Render renders all families in a stable (sorted) order.
func (r *Registry) Render(w io.Writer) {
	r.mu.RLock()
	names := make([]string, 0, len(r.families))
	for n := range r.families {
		names = append(names, n)
	}
	sort.Strings(names)
	fams := make([]family, 0, len(names))
	for _, n := range names {
		fams = append(fams, r.families[n])
	}
	r.mu.RUnlock()

	for _, f := range fams {
		f.write(w)
	}
}

// ---------------------------------------------------------------------------
// Counter / Gauge (share an implementation, only the TYPE line differs)
// ---------------------------------------------------------------------------

// Vec is a counter or gauge partitioned by a fixed set of label names.
type Vec struct {
	n, help    string
	typ        metricType
	labelNames []string

	mu     sync.Mutex
	values map[string]*sample
}

type sample struct {
	labels []string
	value  float64
}

func newVec(r *Registry, typ metricType, name, help string, labels ...string) *Vec {
	v := &Vec{n: name, help: help, typ: typ, labelNames: labels, values: map[string]*sample{}}
	r.register(v)
	return v
}

// NewCounterVec registers a monotonically increasing counter.
func NewCounterVec(r *Registry, name, help string, labels ...string) *Vec {
	return newVec(r, typeCounter, name, help, labels...)
}

// NewGaugeVec registers a gauge.
func NewGaugeVec(r *Registry, name, help string, labels ...string) *Vec {
	return newVec(r, typeGauge, name, help, labels...)
}

func (v *Vec) name() string { return v.n }

func (v *Vec) get(lv []string) *sample {
	if len(lv) != len(v.labelNames) {
		panic(fmt.Sprintf("metrics: %s expects %d label values, got %d", v.n, len(v.labelNames), len(lv)))
	}
	key := strings.Join(lv, "\xff")
	s, ok := v.values[key]
	if !ok {
		s = &sample{labels: append([]string(nil), lv...)}
		v.values[key] = s
	}
	return s
}

// Inc adds 1.
func (v *Vec) Inc(lv ...string) { v.Add(1, lv...) }

// Add adds delta. Counters reject negative deltas.
func (v *Vec) Add(delta float64, lv ...string) {
	if v.typ == typeCounter && delta < 0 {
		panic("metrics: counter cannot decrease")
	}
	v.mu.Lock()
	v.get(lv).value += delta
	v.mu.Unlock()
}

// Set sets a gauge value.
func (v *Vec) Set(val float64, lv ...string) {
	if v.typ != typeGauge {
		panic("metrics: Set is only valid on gauges")
	}
	v.mu.Lock()
	v.get(lv).value = val
	v.mu.Unlock()
}

// Value returns the current value (used in tests).
func (v *Vec) Value(lv ...string) float64 {
	v.mu.Lock()
	defer v.mu.Unlock()
	if s, ok := v.values[strings.Join(lv, "\xff")]; ok {
		return s.value
	}
	return 0
}

func (v *Vec) write(w io.Writer) {
	v.mu.Lock()
	defer v.mu.Unlock()
	writeHeader(w, v.n, v.help, v.typ)
	for _, k := range sortedKeys(v.values) {
		s := v.values[k]
		fmt.Fprintf(w, "%s%s %s\n", v.n, formatLabels(v.labelNames, s.labels, "", ""), formatFloat(s.value))
	}
}

// ---------------------------------------------------------------------------
// Histogram
// ---------------------------------------------------------------------------

// HistogramVec is a histogram partitioned by labels.
type HistogramVec struct {
	n, help    string
	labelNames []string
	buckets    []float64

	mu     sync.Mutex
	values map[string]*histSample
}

type histSample struct {
	labels []string
	counts []uint64 // non-cumulative, one per bucket
	count  uint64
	sum    float64
}

// NewHistogramVec registers a histogram with the given upper bounds.
func NewHistogramVec(r *Registry, name, help string, buckets []float64, labels ...string) *HistogramVec {
	b := append([]float64(nil), buckets...)
	sort.Float64s(b)
	h := &HistogramVec{n: name, help: help, labelNames: labels, buckets: b, values: map[string]*histSample{}}
	r.register(h)
	return h
}

func (h *HistogramVec) name() string { return h.n }

// Observe records one value.
func (h *HistogramVec) Observe(val float64, lv ...string) {
	if len(lv) != len(h.labelNames) {
		panic(fmt.Sprintf("metrics: %s expects %d label values, got %d", h.n, len(h.labelNames), len(lv)))
	}
	key := strings.Join(lv, "\xff")
	h.mu.Lock()
	defer h.mu.Unlock()
	s, ok := h.values[key]
	if !ok {
		s = &histSample{labels: append([]string(nil), lv...), counts: make([]uint64, len(h.buckets))}
		h.values[key] = s
	}
	// First bucket whose upper bound >= val. Values above the last bound only
	// land in +Inf, which is represented by the total count.
	if i := sort.SearchFloat64s(h.buckets, val); i < len(h.buckets) {
		s.counts[i]++
	}
	s.count++
	s.sum += val
}

// Count returns the number of observations (used in tests).
func (h *HistogramVec) Count(lv ...string) uint64 {
	h.mu.Lock()
	defer h.mu.Unlock()
	if s, ok := h.values[strings.Join(lv, "\xff")]; ok {
		return s.count
	}
	return 0
}

func (h *HistogramVec) write(w io.Writer) {
	h.mu.Lock()
	defer h.mu.Unlock()
	writeHeader(w, h.n, h.help, typeHistogram)
	for _, k := range sortedKeys(h.values) {
		s := h.values[k]
		var cum uint64
		for i, ub := range h.buckets {
			cum += s.counts[i]
			fmt.Fprintf(w, "%s_bucket%s %d\n", h.n, formatLabels(h.labelNames, s.labels, "le", formatFloat(ub)), cum)
		}
		fmt.Fprintf(w, "%s_bucket%s %d\n", h.n, formatLabels(h.labelNames, s.labels, "le", "+Inf"), s.count)
		fmt.Fprintf(w, "%s_sum%s %s\n", h.n, formatLabels(h.labelNames, s.labels, "", ""), formatFloat(s.sum))
		fmt.Fprintf(w, "%s_count%s %d\n", h.n, formatLabels(h.labelNames, s.labels, "", ""), s.count)
	}
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

func writeHeader(w io.Writer, name, help string, t metricType) {
	help = strings.NewReplacer(`\`, `\\`, "\n", `\n`).Replace(help)
	fmt.Fprintf(w, "# HELP %s %s\n# TYPE %s %s\n", name, help, name, t)
}

var labelEscaper = strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", `\n`)

func formatLabels(names, values []string, extraName, extraValue string) string {
	if len(names) == 0 && extraName == "" {
		return ""
	}
	var b strings.Builder
	b.WriteByte('{')
	for i, n := range names {
		if i > 0 {
			b.WriteByte(',')
		}
		fmt.Fprintf(&b, `%s="%s"`, n, labelEscaper.Replace(values[i]))
	}
	if extraName != "" {
		if len(names) > 0 {
			b.WriteByte(',')
		}
		fmt.Fprintf(&b, `%s="%s"`, extraName, extraValue)
	}
	b.WriteByte('}')
	return b.String()
}

func formatFloat(f float64) string {
	switch {
	case math.IsInf(f, +1):
		return "+Inf"
	case math.IsInf(f, -1):
		return "-Inf"
	case math.IsNaN(f):
		return "NaN"
	}
	return strconv.FormatFloat(f, 'g', -1, 64)
}

func sortedKeys[T any](m map[string]T) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}
