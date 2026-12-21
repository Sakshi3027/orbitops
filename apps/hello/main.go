// hello is the smallest real service: it says which cloud answered and
// counts what it served. it exists to prove the onboarding path end to
// end: scripts/new-app.sh, ci build and signing, argo, the router, the
// dashboard. nothing about it is special, which is the point.
package main

import (
	"encoding/json"
	"log"
	"net/http"
	"os"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

var served = promauto.NewCounterVec(prometheus.CounterOpts{
	Name: "hello_requests_total", Help: "requests answered, by path",
}, []string{"path"})

func main() {
	cloud := os.Getenv("CLOUD")
	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		served.WithLabelValues("/").Inc()
		w.Header().Set("content-type", "application/json")
		json.NewEncoder(w).Encode(map[string]string{"hello": "from orbitops", "cloud": cloud})
	})
	mux.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok\n")) })
	mux.Handle("/metrics", promhttp.Handler())
	addr := ":8080"
	if a := os.Getenv("ADDR"); a != "" {
		addr = a
	}
	log.Printf("hello on %s (cloud %q)", addr, cloud)
	log.Fatal(http.ListenAndServe(addr, mux))
}
