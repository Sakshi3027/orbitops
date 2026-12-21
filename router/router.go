package main

import (
	"context"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus"
)

// Router sends each request to the most preferred cloud that is healthy for
// that host. every host is tracked on its own, so a broken ledger in aws
// moves ledger traffic to gcp while conveyor stays put.
type Router struct {
	cfg       *Config
	client    *http.Client
	transport http.RoundTripper
	now       func() time.Time
	m         *metrics

	mu     sync.RWMutex
	routes map[string]*route
}

type route struct {
	host   string
	cfg    Host
	pinned bool          // failed over with failback off: stays put until released
	state  []*cloudState // same order as cfg.Clouds
	active int           // index into state, -1 when nothing is healthy
}

type cloudState struct {
	healthy  bool
	since    time.Time // when it last turned healthy
	ok, fail int       // consecutive results
}

func NewRouter(cfg *Config, reg prometheus.Registerer) *Router {
	r := &Router{
		cfg:    cfg,
		client: &http.Client{Timeout: cfg.Timeout},
		transport: &http.Transport{
			Proxy:                 nil,
			MaxIdleConnsPerHost:   32,
			IdleConnTimeout:       90 * time.Second,
			ResponseHeaderTimeout: cfg.UpstreamTimeout,
		},
		now:    time.Now,
		m:      newMetrics(reg),
		routes: map[string]*route{},
	}
	for host, h := range cfg.Hosts {
		rt := &route{host: host, cfg: h, active: 0}
		for range cfg.Clouds {
			// start optimistic and long healthy, so the primary takes traffic
			// right away and the first failed checks move it if it's not
			rt.state = append(rt.state, &cloudState{healthy: true})
		}
		r.routes[host] = rt
		r.publish(rt)
	}
	return r
}

// Run checks every cloud for every host on the configured interval.
func (r *Router) Run(ctx context.Context) {
	t := time.NewTicker(r.cfg.Interval)
	defer t.Stop()
	for {
		r.CheckOnce(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// CheckOnce probes everything in parallel, then decides where each host goes.
func (r *Router) CheckOnce(ctx context.Context) {
	type result struct {
		host  string
		cloud int
		ok    bool
	}
	var wg sync.WaitGroup
	results := make(chan result, len(r.cfg.Hosts)*len(r.cfg.Clouds))
	for host, h := range r.cfg.Hosts {
		path := h.Health
		for i, c := range r.cfg.Clouds {
			wg.Add(1)
			go func(host, path string, i int, c Cloud) {
				defer wg.Done()
				results <- result{host, i, r.probe(ctx, c, host, path)}
			}(host, path, i, c)
		}
	}
	wg.Wait()
	close(results)

	r.mu.Lock()
	defer r.mu.Unlock()
	now := r.now()
	for res := range results {
		st := r.routes[res.host].state[res.cloud]
		if res.ok {
			st.ok, st.fail = st.ok+1, 0
			if !st.healthy && st.ok >= r.cfg.Rise {
				st.healthy, st.since = true, now
				slog.Info("cloud up", "host", res.host, "cloud", r.cfg.Clouds[res.cloud].Name)
			}
		} else {
			st.ok, st.fail = 0, st.fail+1
			if st.healthy && st.fail >= r.cfg.Fall {
				st.healthy = false
				slog.Warn("cloud down", "host", res.host, "cloud", r.cfg.Clouds[res.cloud].Name)
				rt := r.routes[res.host]
				if res.cloud == 0 && rt.cfg.OnPrimaryDown != "" && len(r.cfg.Clouds) > 1 {
					go r.hook(rt.host, rt.cfg.OnPrimaryDown, r.cfg.Clouds[0].Name, r.cfg.Clouds[1].Name)
				}
			}
		}
	}
	for _, rt := range r.routes {
		r.decide(rt, now)
		r.publish(rt)
	}
}

// decide picks the cloud for a host. leaving an unhealthy cloud is
// immediate; coming back to a more preferred one waits until it has been
// healthy for failback_after, so a flapping primary doesn't drag traffic
// back and forth.
func (r *Router) decide(rt *route, now time.Time) {
	prev := rt.active
	if rt.pinned && prev >= 0 && rt.state[prev].healthy {
		return
	}
	next := -1
	for i, st := range rt.state {
		if !st.healthy {
			continue
		}
		if i == prev || prev == -1 || !rt.state[prev].healthy || now.Sub(st.since) >= r.cfg.FailbackAfter {
			next = i
			break
		}
		// healthier preferred cloud, but too fresh: stay where we are for now
		next = prev
		break
	}
	if next == prev {
		return
	}
	rt.active = next
	rt.pinned = !rt.cfg.failback() && next > 0
	r.m.failovers.WithLabelValues(rt.host, r.name(prev), r.name(next)).Inc()
	slog.Warn("traffic moved", "host", rt.host, "from", r.name(prev), "to", r.name(next))
}

func (r *Router) name(i int) string {
	if i < 0 {
		return "none"
	}
	return r.cfg.Clouds[i].Name
}

func (r *Router) probe(ctx context.Context, c Cloud, host, path string) bool {
	ctx, cancel := context.WithTimeout(ctx, r.cfg.Timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.url.JoinPath(path).String(), nil)
	if err != nil {
		return false
	}
	req.Host = host // the ingress routes by host
	resp, err := r.client.Do(req)
	if err != nil {
		return false
	}
	resp.Body.Close()
	return resp.StatusCode >= 200 && resp.StatusCode < 300
}

func (r *Router) publish(rt *route) {
	for i, st := range rt.state {
		name := r.cfg.Clouds[i].Name
		r.m.healthy.WithLabelValues(rt.host, name).Set(b2f(st.healthy))
		r.m.active.WithLabelValues(rt.host, name).Set(b2f(i == rt.active))
	}
}

// Release lets a pinned host fail back once its primary is healthy again,
// after whoever moved its data back says so
func (r *Router) Release(host string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	rt, ok := r.routes[host]
	if ok {
		rt.pinned = false
		r.decide(rt, r.now())
		r.publish(rt)
	}
	return ok
}

// hook runs a host's on_primary_down command. it gets a minute; the router
// keeps routing on health checks meanwhile, the hook only makes the other
// cloud able to take over
func (r *Router) hook(host, command, from, to string) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, "sh", "-c", command)
	cmd.Env = append(os.Environ(), "HOST="+host, "FROM="+from, "TO="+to)
	start := time.Now()
	out, err := cmd.CombinedOutput()
	result := "ok"
	if err != nil {
		result = "failed"
	}
	r.m.hooks.WithLabelValues(host, result).Inc()
	slog.Warn("primary down hook", "host", host, "result", result, "took", time.Since(start).Round(time.Millisecond),
		"output", strings.TrimSpace(string(out)))
}

// Active reports where a host is going right now ("" when nowhere).
func (r *Router) Active(host string) string {
	r.mu.RLock()
	defer r.mu.RUnlock()
	rt, ok := r.routes[host]
	if !ok || rt.active < 0 {
		return ""
	}
	return r.cfg.Clouds[rt.active].Name
}

func (r *Router) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	host := req.Host
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	r.mu.RLock()
	rt, ok := r.routes[host]
	idx := -1
	if ok {
		idx = rt.active
	}
	r.mu.RUnlock()
	switch {
	case !ok:
		http.Error(w, "unknown host", http.StatusNotFound)
		return
	case idx < 0:
		r.m.requests.WithLabelValues(host, "none", "503").Inc()
		http.Error(w, "no healthy cloud for "+host, http.StatusServiceUnavailable)
		return
	}
	start := r.now()
	rec := &statusRecorder{ResponseWriter: w, code: http.StatusOK}
	cloud := r.forward(rec, req, host, idx, true)
	r.m.requests.WithLabelValues(host, cloud, strconv.Itoa(rec.code)).Inc()
	r.m.latency.WithLabelValues(host, cloud).Observe(r.now().Sub(start).Seconds())
}

// forward proxies to cloud idx. a request that is safe to send twice (GET,
// HEAD) and fails there, or gets a 502/503/504 back, is retried once on the
// other cloud: the health checks need a few seconds to notice an outage, and
// this covers that gap for reads. writes are never retried, a job enqueued
// twice is worse than an error the client can retry itself.
func (r *Router) forward(w http.ResponseWriter, req *http.Request, host string, idx int, retry bool) string {
	c := r.cfg.Clouds[idx]
	alt := -1
	if retry && (req.Method == http.MethodGet || req.Method == http.MethodHead) {
		alt = r.fallback(host, idx)
	}
	served := c.Name
	proxy := &httputil.ReverseProxy{
		Transport: r.transport,
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(c.url)
			pr.Out.Host = pr.In.Host
			pr.SetXForwarded()
		},
		ModifyResponse: func(resp *http.Response) error {
			if alt >= 0 && (resp.StatusCode == 502 || resp.StatusCode == 503 || resp.StatusCode == 504) {
				return errRetry
			}
			resp.Header.Set("X-Orbit-Cloud", c.Name)
			return nil
		},
		ErrorHandler: func(w http.ResponseWriter, _ *http.Request, err error) {
			if alt >= 0 {
				r.m.retries.WithLabelValues(host, c.Name, r.cfg.Clouds[alt].Name).Inc()
				served = r.forward(w, req, host, alt, false)
				return
			}
			slog.Warn("upstream error", "host", host, "cloud", c.Name, "err", err)
			w.Header().Set("X-Orbit-Cloud", c.Name)
			w.WriteHeader(http.StatusBadGateway)
		},
	}
	proxy.ServeHTTP(w, req)
	return served
}

var errRetry = errors.New("upstream unavailable, trying the other cloud")

// fallback is the cloud to retry on: the first other cloud that passes its
// health checks, or failing that any other cloud at all
func (r *Router) fallback(host string, not int) int {
	r.mu.RLock()
	defer r.mu.RUnlock()
	rt := r.routes[host]
	other := -1
	for i, st := range rt.state {
		if i == not {
			continue
		}
		if st.healthy {
			return i
		}
		if other < 0 {
			other = i
		}
	}
	return other
}

type statusRecorder struct {
	http.ResponseWriter
	code int
}

func (s *statusRecorder) WriteHeader(code int) {
	s.code = code
	s.ResponseWriter.WriteHeader(code)
}

func b2f(b bool) float64 {
	if b {
		return 1
	}
	return 0
}
