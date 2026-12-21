package main

import "testing"

// the service is a few lines of stdlib; this only keeps `go vet` and the
// build honest in ci
func TestCounterRegistered(t *testing.T) {
	served.WithLabelValues("/").Inc()
}
