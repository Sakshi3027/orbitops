package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus"
)

// fakeCloud is an ingress that answers health checks per host and echoes
// which cloud served a request
type fakeCloud struct {
	name string
	down map[string]*atomic.Bool
	srv  *httptest.Server
}

func newFakeCloud(t *testing.T, name string, hosts ...string) *fakeCloud {
	f := &fakeCloud{name: name, down: map[string]*atomic.Bool{}}
	for _, h := range hosts {
		f.down[h] = &atomic.Bool{}
	}
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if d, ok := f.down[r.Host]; !ok || d.Load() {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		io.WriteString(w, f.name+" "+r.Host)
	}))
	t.Cleanup(f.srv.Close)
	return f
}

type clock struct{ t time.Time }

func (c *clock) now() time.Time      { return c.t }
func (c *clock) add(d time.Duration) { c.t = c.t.Add(d) }

func setup(t *testing.T) (*Router, *fakeCloud, *fakeCloud, *clock) {
	hosts := []string{"conveyor.orbit.local", "ledger.orbit.local"}
	aws, gcp := newFakeCloud(t, "aws", hosts...), newFakeCloud(t, "gcp", hosts...)
	cfg := &Config{
		Timeout: time.Second, UpstreamTimeout: 500 * time.Millisecond, Fall: 3, Rise: 2, FailbackAfter: 30 * time.Second,
		Clouds: []Cloud{{Name: "aws", URL: aws.srv.URL}, {Name: "gcp", URL: gcp.srv.URL}},
		Hosts:  map[string]string{"conveyor.orbit.local": "/health", "ledger.orbit.local": "/ready"},
	}
	if err := cfg.validate(); err != nil {
		t.Fatal(err)
	}
	r := NewRouter(cfg, prometheus.NewRegistry())
	c := &clock{t: time.Unix(1_000_000, 0)}
	r.now = c.now
	return r, aws, gcp, c
}

func checks(r *Router, c *clock, n int) {
	for i := 0; i < n; i++ {
		c.add(2 * time.Second)
		r.CheckOnce(context.Background())
	}
}

func get(t *testing.T, r *Router, host string) (int, string) {
	req := httptest.NewRequest(http.MethodGet, "http://"+host+"/x", nil)
	w := httptest.NewRecorder()
	r.ServeHTTP(w, req)
	return w.Code, w.Header().Get("X-Orbit-Cloud")
}

func TestPrimaryTakesTraffic(t *testing.T) {
	r, _, _, c := setup(t)
	checks(r, c, 1)
	if code, cloud := get(t, r, "ledger.orbit.local"); code != 200 || cloud != "aws" {
		t.Fatalf("got %d from %q, want 200 from aws", code, cloud)
	}
}

func TestFailoverNeedsFallChecks(t *testing.T) {
	r, aws, _, c := setup(t)
	aws.down["ledger.orbit.local"].Store(true)
	checks(r, c, 2)
	if got := r.Active("ledger.orbit.local"); got != "aws" {
		t.Fatalf("moved after 2 failed checks, fall is 3: %s", got)
	}
	checks(r, c, 1)
	if got := r.Active("ledger.orbit.local"); got != "gcp" {
		t.Fatalf("still on %s after 3 failed checks", got)
	}
	if _, cloud := get(t, r, "ledger.orbit.local"); cloud != "gcp" {
		t.Fatalf("request went to %s", cloud)
	}
}

func TestHostsFailOverIndependently(t *testing.T) {
	r, aws, _, c := setup(t)
	aws.down["ledger.orbit.local"].Store(true)
	checks(r, c, 3)
	if r.Active("ledger.orbit.local") != "gcp" || r.Active("conveyor.orbit.local") != "aws" {
		t.Fatalf("ledger %s conveyor %s, want gcp and aws",
			r.Active("ledger.orbit.local"), r.Active("conveyor.orbit.local"))
	}
}

func TestFailbackWaits(t *testing.T) {
	r, aws, _, c := setup(t)
	aws.down["ledger.orbit.local"].Store(true)
	checks(r, c, 3)
	aws.down["ledger.orbit.local"].Store(false)
	checks(r, c, 2) // rise: aws healthy again, but only just
	if got := r.Active("ledger.orbit.local"); got != "gcp" {
		t.Fatalf("failed back to %s straight away", got)
	}
	c.add(31 * time.Second)
	checks(r, c, 1)
	if got := r.Active("ledger.orbit.local"); got != "aws" {
		t.Fatalf("no failback after failback_after: %s", got)
	}
}

func TestFlappingPrimaryDoesntStealTraffic(t *testing.T) {
	r, aws, _, c := setup(t)
	d := aws.down["ledger.orbit.local"]
	d.Store(true)
	checks(r, c, 3)
	for i := 0; i < 5; i++ { // up for a moment, down again, never 30s straight
		d.Store(false)
		checks(r, c, 2)
		d.Store(true)
		checks(r, c, 3)
	}
	if got := r.Active("ledger.orbit.local"); got != "gcp" {
		t.Fatalf("traffic followed a flapping primary to %s", got)
	}
}

func TestNothingHealthy(t *testing.T) {
	r, aws, gcp, c := setup(t)
	aws.down["conveyor.orbit.local"].Store(true)
	gcp.down["conveyor.orbit.local"].Store(true)
	checks(r, c, 3)
	if code, _ := get(t, r, "conveyor.orbit.local"); code != http.StatusServiceUnavailable {
		t.Fatalf("got %d with both clouds down, want 503", code)
	}
	gcp.down["conveyor.orbit.local"].Store(false)
	checks(r, c, 2)
	if got := r.Active("conveyor.orbit.local"); got != "gcp" {
		t.Fatalf("first cloud back should take traffic at once, got %q", got)
	}
}

func TestUnknownHost(t *testing.T) {
	r, _, _, _ := setup(t)
	if code, _ := get(t, r, "nope.orbit.local"); code != http.StatusNotFound {
		t.Fatalf("got %d", code)
	}
}

func TestReadsRetryOnTheOtherCloudBeforeFailover(t *testing.T) {
	r, aws, _, c := setup(t)
	checks(r, c, 1)
	aws.down["ledger.orbit.local"].Store(true) // broken, not yet noticed
	if got := r.Active("ledger.orbit.local"); got != "aws" {
		t.Fatalf("active %s", got)
	}
	code, cloud := get(t, r, "ledger.orbit.local")
	if code != 200 || cloud != "gcp" {
		t.Fatalf("read got %d from %q, want 200 from gcp via retry", code, cloud)
	}
}

func TestWritesAreNotRetried(t *testing.T) {
	r, aws, _, c := setup(t)
	checks(r, c, 1)
	aws.down["conveyor.orbit.local"].Store(true)
	req := httptest.NewRequest(http.MethodPost, "http://conveyor.orbit.local/jobs", nil)
	w := httptest.NewRecorder()
	r.ServeHTTP(w, req)
	if w.Code != http.StatusServiceUnavailable || w.Header().Get("X-Orbit-Cloud") != "aws" {
		t.Fatalf("post got %d from %q, want aws's 503 passed through", w.Code, w.Header().Get("X-Orbit-Cloud"))
	}
}

func TestFrozenUpstreamTimesOutAndRetries(t *testing.T) {
	r, aws, _, c := setup(t)
	checks(r, c, 1)
	hang := make(chan struct{})
	t.Cleanup(func() { close(hang) })
	aws.srv.Config.Handler = http.HandlerFunc(func(http.ResponseWriter, *http.Request) { <-hang })
	start := time.Now()
	code, cloud := get(t, r, "conveyor.orbit.local")
	if code != 200 || cloud != "gcp" {
		t.Fatalf("got %d from %q", code, cloud)
	}
	if d := time.Since(start); d > 2*time.Second {
		t.Fatalf("took %v, upstream_timeout should cut it short", d)
	}
}
