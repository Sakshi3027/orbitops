package main

import "github.com/prometheus/client_golang/prometheus"

type metrics struct {
	healthy   *prometheus.GaugeVec
	active    *prometheus.GaugeVec
	failovers *prometheus.CounterVec
	requests  *prometheus.CounterVec
	latency   *prometheus.HistogramVec
	retries   *prometheus.CounterVec
	hooks     *prometheus.CounterVec
}

func newMetrics(reg prometheus.Registerer) *metrics {
	m := &metrics{
		healthy: prometheus.NewGaugeVec(prometheus.GaugeOpts{
			Name: "orbit_router_cloud_healthy", Help: "1 if the cloud passes the host's health check",
		}, []string{"host", "cloud"}),
		active: prometheus.NewGaugeVec(prometheus.GaugeOpts{
			Name: "orbit_router_active", Help: "1 for the cloud a host's traffic goes to",
		}, []string{"host", "cloud"}),
		failovers: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "orbit_router_failovers_total", Help: "times a host's traffic moved between clouds",
		}, []string{"host", "from", "to"}),
		requests: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "orbit_router_requests_total", Help: "proxied requests by host, cloud and status",
		}, []string{"host", "cloud", "code"}),
		latency: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name: "orbit_router_request_duration_seconds", Help: "time to proxy a request",
			Buckets: prometheus.DefBuckets,
		}, []string{"host", "cloud"}),
	}
	m.retries = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "orbit_router_retries_total", Help: "reads retried on another cloud after the first one failed",
	}, []string{"host", "from", "to"})
	m.hooks = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "orbit_router_hooks_total", Help: "on_primary_down hooks run, by result",
	}, []string{"host", "result"})
	reg.MustRegister(m.healthy, m.active, m.failovers, m.requests, m.latency, m.retries, m.hooks)
	return m
}
