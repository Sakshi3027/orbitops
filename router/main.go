// orbit-router is the local stand in for a global load balancer: it sits in
// front of both clouds' ingresses, health checks every app in every cloud,
// and sends each host to the most preferred cloud that's ready for it. in
// the cloud the same job is done by route53 failover records (see
// terraform/modules/global-dns).
package main

import (
	"context"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

func main() {
	cfgPath := flag.String("config", "router.yaml", "config file")
	flag.Parse()
	cfg, err := LoadConfig(*cfgPath)
	if err != nil {
		slog.Error("config", "err", err)
		os.Exit(1)
	}

	reg := prometheus.NewRegistry()
	reg.MustRegister(collectors.NewGoCollector(), collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}))
	r := NewRouter(cfg, reg)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	go r.Run(ctx)

	admin := http.NewServeMux()
	admin.Handle("/metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{}))
	admin.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok\n")) })
	admin.HandleFunc("/release", func(w http.ResponseWriter, req *http.Request) {
		if req.Method != http.MethodPost || !r.Release(req.URL.Query().Get("host")) {
			http.Error(w, "POST /release?host=<known host>", http.StatusBadRequest)
			return
		}
		w.Write([]byte("released\n"))
	})
	admin.HandleFunc("/routes", func(w http.ResponseWriter, _ *http.Request) {
		for host := range cfg.Hosts {
			a := r.Active(host)
			if a == "" {
				a = "none"
			}
			w.Write([]byte(host + " -> " + a + "\n"))
		}
	})
	servers := []*http.Server{
		{Addr: cfg.Listen, Handler: r, ReadHeaderTimeout: 5 * time.Second},
		{Addr: cfg.Admin, Handler: admin, ReadHeaderTimeout: 5 * time.Second},
	}
	for _, s := range servers {
		go func(s *http.Server) {
			slog.Info("listening", "addr", s.Addr)
			if err := s.ListenAndServe(); err != nil && err != http.ErrServerClosed {
				slog.Error("listen", "addr", s.Addr, "err", err)
				stop()
			}
		}(s)
	}
	<-ctx.Done()
	shut, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for _, s := range servers {
		s.Shutdown(shut)
	}
}
