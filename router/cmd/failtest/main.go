// failtest drives steady traffic through the global router while breaking
// things, and measures what users would have seen: how long until the
// router noticed, how long until traffic moved, how many requests failed on
// the way, and how long until it came back. scenarios break and fix things
// with shell commands (docker, kubectl), so the same binary runs against
// the local clouds or anything else the commands can reach.
//
//	go run ./cmd/failtest -out ../docs/failover-results.json
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
)

var (
	routerURL = flag.String("router", "http://127.0.0.1:8080", "router traffic port")
	adminURL  = flag.String("admin", "http://127.0.0.1:9101", "router admin port")
	rate      = flag.Duration("every", 400*time.Millisecond, "time between requests, per host")
	only      = flag.String("only", "", "run just this scenario")
	out       = flag.String("out", "", "write results as json here")
	ledgerKey = flag.String("ledger-key", os.Getenv("LEDGER_KEY"), "an aws tenant key, to show what a tenant sees after failover")
	ledgerAcc = flag.String("ledger-account", os.Getenv("LEDGER_ACCOUNT"), "an account in that tenant")
)

// a request users would send: method, path, body. anything under 500 counts
// as served (a 404 for an unknown account is the app answering)
type probe struct {
	host, method, path, body string
}

var probes = []probe{
	{"conveyor.orbit.local", "POST", "/jobs", `{"kind":"noop","queue":"default","payload":{}}`},
	{"ledger.orbit.local", "GET", "/v3/api-docs", ""},
	{"activity.orbit.local", "GET", "/accounts/00000000-0000-0000-0000-000000000000/activity", ""},
}

type sample struct {
	at    time.Time
	host  string
	cloud string
	code  int // 0: transport error
}

type scenario struct {
	Name, Description string
	Host              string // the host whose switch we time
	Break, Fix        []string
	// for flapping: repeat break/fix this many times, hold each this long
	Flaps int
	Hold  time.Duration
	// both clouds broken: no failover expected, measure time to 503 instead
	NoFailover bool
	After      time.Duration // how long to watch after the fix
}

type Result struct {
	Scenario    string        `json:"scenario"`
	Description string        `json:"description"`
	Host        string        `json:"host"`
	Detect      time.Duration `json:"detect_ns"`       // break -> router marks primary down
	Failover    time.Duration `json:"failover_ns"`     // break -> traffic on gcp
	Failed      int           `json:"failed_requests"` // 5xx or errors for Host, break -> failover (or fix)
	Sent        int           `json:"requests_in_window"`
	Failback    time.Duration `json:"failback_ns"` // fix -> traffic back on aws
	OtherHosts  string        `json:"other_hosts"` // where the rest were while Host was moved
	Moves       int           `json:"moves"`       // traffic moves for Host during the scenario
	TenantOnGCP string        `json:"tenant_on_gcp,omitempty"`
	Notes       string        `json:"notes,omitempty"`
}

var scenarios = []scenario{
	{
		Name: "aws-down", Description: "the whole aws cluster freezes (docker pause), then comes back",
		Host: "ledger.orbit.local", Break: []string{"docker pause orbit-aws"}, Fix: []string{"docker unpause orbit-aws"},
		Hold: 30 * time.Second, After: 60 * time.Second,
	},
	{
		Name: "ledger-down-in-aws", Description: "only the ledger in aws goes away (scaled to zero); conveyor in aws is fine",
		Host:  "ledger.orbit.local",
		Break: []string{"kubectl --context orbit-aws -n ledger scale deploy/ledger --replicas=0"},
		Fix:   []string{"kubectl --context orbit-aws -n ledger scale deploy/ledger --replicas=2"},
		Hold:  30 * time.Second, After: 150 * time.Second,
	},
	{
		Name: "flapping-aws", Description: "aws freezes for 10s, recovers for 10s, five times over",
		Host: "conveyor.orbit.local", Break: []string{"docker pause orbit-aws"}, Fix: []string{"docker unpause orbit-aws"},
		Flaps: 5, Hold: 10 * time.Second, After: 60 * time.Second,
	},
	{
		Name: "conveyor-down-everywhere", Description: "the conveyor api goes away in both clouds at once",
		Host: "conveyor.orbit.local",
		Break: []string{
			"kubectl --context orbit-aws -n conveyor scale rollout/conveyor-api --replicas=0",
			"kubectl --context orbit-gcp -n conveyor scale rollout/conveyor-api --replicas=0",
		},
		Fix: []string{
			"kubectl --context orbit-aws -n conveyor scale rollout/conveyor-api --replicas=1",
			"kubectl --context orbit-gcp -n conveyor scale rollout/conveyor-api --replicas=1",
		},
		NoFailover: true, Hold: 30 * time.Second, After: 90 * time.Second,
	},
}

type recorder struct {
	mu      sync.Mutex
	samples []sample
	// router state over time, from /metrics
	states []state
}

type state struct {
	at      time.Time
	active  map[string]string // host -> cloud ("none")
	healthy map[string]bool   // host/cloud -> healthy
}

func main() {
	flag.Parse()
	log.SetFlags(log.Ltime)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	rec := &recorder{}
	client := &http.Client{Timeout: 3 * time.Second}
	for _, p := range probes {
		go traffic(ctx, client, rec, p)
	}
	go watch(ctx, client, rec)

	time.Sleep(5 * time.Second) // a baseline before anything breaks
	var results []Result
	for _, sc := range scenarios {
		if *only != "" && sc.Name != *only {
			continue
		}
		waitAllOnAWS(rec, 3*time.Minute)
		log.Printf("== %s: %s", sc.Name, sc.Description)
		res := run(sc, rec, client)
		log.Printf("   detect %v, failover %v, failed %d/%d, failback %v, moves %d, others: %s",
			res.Detect.Round(100*time.Millisecond), res.Failover.Round(100*time.Millisecond), res.Failed, res.Sent,
			res.Failback.Round(100*time.Millisecond), res.Moves, res.OtherHosts)
		results = append(results, res)
	}
	if *out != "" {
		b, _ := json.MarshalIndent(results, "", "  ")
		if err := os.WriteFile(*out, b, 0o644); err != nil {
			log.Fatal(err)
		}
	}
	fmt.Println(table(results))
}

func run(sc scenario, rec *recorder, client *http.Client) Result {
	res := Result{Scenario: sc.Name, Description: sc.Description, Host: sc.Host}
	broke := time.Now()
	flaps := sc.Flaps
	if flaps == 0 {
		flaps = 1
	}
	var fixed time.Time
	for i := 0; i < flaps; i++ {
		sh(sc.Break)
		if i == 0 {
			// while the primary is broken, a tenant tries its aws account
			go func() {
				time.Sleep(sc.Hold - 2*time.Second)
				res.TenantOnGCP = tenantCheck(client)
			}()
		}
		time.Sleep(sc.Hold)
		sh(sc.Fix)
		fixed = time.Now()
		if i < flaps-1 {
			time.Sleep(sc.Hold)
		}
	}
	time.Sleep(sc.After)

	rec.mu.Lock()
	defer rec.mu.Unlock()
	// detect: primary's check for Host goes unhealthy
	for _, st := range rec.states {
		if st.at.After(broke) && !st.healthy[sc.Host+"/aws"] {
			res.Detect = st.at.Sub(broke)
			break
		}
	}
	// failover: Host's traffic leaves aws
	var switched time.Time
	want := "gcp"
	if sc.NoFailover {
		want = "none"
	}
	prev := "aws"
	for _, st := range rec.states {
		if !st.at.After(broke) {
			continue
		}
		a := st.active[sc.Host]
		if a != prev {
			res.Moves++
			prev = a
		}
		if switched.IsZero() && a == want {
			switched = st.at
			res.Failover = switched.Sub(broke)
			// where were the other hosts at that moment
			var others []string
			for _, p := range probes {
				if p.host != sc.Host {
					others = append(others, strings.Split(p.host, ".")[0]+"="+st.active[p.host])
				}
			}
			res.OtherHosts = strings.Join(others, " ")
		}
	}
	// failback: Host's traffic back on aws after the (last) fix
	for _, st := range rec.states {
		if st.at.After(fixed) && st.active[sc.Host] == "aws" {
			res.Failback = st.at.Sub(fixed)
			break
		}
	}
	// failed requests for Host between the break and the switch (or the
	// fix, when nothing can take over)
	end := switched
	if sc.NoFailover || end.IsZero() {
		end = fixed
	}
	for _, s := range rec.samples {
		if s.host == sc.Host && s.at.After(broke) && s.at.Before(end) {
			res.Sent++
			if s.code == 0 || s.code >= 500 {
				res.Failed++
			}
		}
	}
	return res
}

func traffic(ctx context.Context, client *http.Client, rec *recorder, p probe) {
	t := time.NewTicker(*rate)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		go func(at time.Time) {
			var body io.Reader
			if p.body != "" {
				body = strings.NewReader(p.body)
			}
			req, _ := http.NewRequest(p.method, *routerURL+p.path, body)
			req.Host = p.host
			if p.body != "" {
				req.Header.Set("content-type", "application/json")
			}
			s := sample{at: at, host: p.host}
			if resp, err := client.Do(req); err == nil {
				io.Copy(io.Discard, resp.Body)
				resp.Body.Close()
				s.code, s.cloud = resp.StatusCode, resp.Header.Get("X-Orbit-Cloud")
			}
			rec.mu.Lock()
			rec.samples = append(rec.samples, s)
			rec.mu.Unlock()
		}(time.Now())
	}
}

// watch polls the router's own metrics so the timings are what the router
// decided, not what one unlucky request saw
func watch(ctx context.Context, client *http.Client, rec *recorder) {
	t := time.NewTicker(250 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		resp, err := client.Get(*adminURL + "/metrics")
		if err != nil {
			continue
		}
		st := state{at: time.Now(), active: map[string]string{}, healthy: map[string]bool{}}
		sc := bufio.NewScanner(resp.Body)
		for sc.Scan() {
			line := sc.Text()
			host, cloud, val, ok := parse(line)
			if !ok {
				continue
			}
			switch {
			case strings.HasPrefix(line, "orbit_router_active{") && val == "1":
				st.active[host] = cloud
			case strings.HasPrefix(line, "orbit_router_cloud_healthy{"):
				st.healthy[host+"/"+cloud] = val == "1"
			}
		}
		resp.Body.Close()
		for _, p := range probes {
			if _, ok := st.active[p.host]; !ok {
				st.active[p.host] = "none"
			}
		}
		rec.mu.Lock()
		rec.states = append(rec.states, st)
		rec.mu.Unlock()
	}
}

// parse pulls host, cloud and value out of a line like
// orbit_router_active{cloud="aws",host="ledger.orbit.local"} 1
func parse(line string) (host, cloud, val string, ok bool) {
	i, j := strings.Index(line, "{"), strings.Index(line, "}")
	if i < 0 || j < i {
		return
	}
	for _, kv := range strings.Split(line[i+1:j], ",") {
		k, v, _ := strings.Cut(kv, "=")
		v = strings.Trim(v, `"`)
		switch k {
		case "host":
			host = v
		case "cloud":
			cloud = v
		}
	}
	val = strings.TrimSpace(line[j+1:])
	return host, cloud, val, host != "" && cloud != ""
}

func waitAllOnAWS(rec *recorder, max time.Duration) {
	deadline := time.Now().Add(max)
	for time.Now().Before(deadline) {
		rec.mu.Lock()
		ok := len(rec.states) > 0
		if ok {
			last := rec.states[len(rec.states)-1]
			for _, p := range probes {
				if last.active[p.host] != "aws" || !last.healthy[p.host+"/gcp"] {
					ok = false
				}
			}
		}
		rec.mu.Unlock()
		if ok {
			return
		}
		time.Sleep(time.Second)
	}
	log.Printf("   not everything is back on aws with gcp healthy after %v, going on anyway", max)
}

func tenantCheck(client *http.Client) string {
	if *ledgerKey == "" || *ledgerAcc == "" {
		return ""
	}
	req, _ := http.NewRequest("GET", *routerURL+"/accounts/"+*ledgerAcc, nil)
	req.Host = "ledger.orbit.local"
	req.Header.Set("Authorization", "Bearer "+*ledgerKey)
	resp, err := client.Do(req)
	if err != nil {
		return "error: " + err.Error()
	}
	resp.Body.Close()
	return fmt.Sprintf("%d from %s", resp.StatusCode, resp.Header.Get("X-Orbit-Cloud"))
}

func sh(cmds []string) {
	for _, c := range cmds {
		var stderr bytes.Buffer
		cmd := exec.Command("sh", "-c", c)
		cmd.Stderr = &stderr
		if err := cmd.Run(); err != nil {
			log.Printf("   %q failed: %v %s", c, err, stderr.String())
		}
	}
}

func table(rs []Result) string {
	var b strings.Builder
	b.WriteString("| scenario | host timed | detect | traffic moved | failed requests | back on aws | moves | other hosts |\n")
	b.WriteString("|---|---|---|---|---|---|---|---|\n")
	for _, r := range rs {
		fmt.Fprintf(&b, "| %s | %s | %s | %s | %d of %d | %s | %d | %s |\n",
			r.Scenario, strings.Split(r.Host, ".")[0], secs(r.Detect), secs(r.Failover), r.Failed, r.Sent,
			secs(r.Failback), r.Moves, r.OtherHosts)
	}
	return b.String()
}

func secs(d time.Duration) string {
	if d == 0 {
		return "n/a"
	}
	return fmt.Sprintf("%.1fs", d.Seconds())
}
