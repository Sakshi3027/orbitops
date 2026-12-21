package main

import (
	"fmt"
	"net/url"
	"os"
	"time"

	"gopkg.in/yaml.v3"
)

// Config is router.yaml: the clouds in order of preference and, per host,
// the path that says whether that app is ready in a cloud.
type Config struct {
	Listen        string        `yaml:"listen"`
	Admin         string        `yaml:"admin"`
	Interval      time.Duration `yaml:"interval"`
	Timeout       time.Duration `yaml:"timeout"`
	Fall          int           `yaml:"fall"`           // failed checks before a cloud is down
	Rise          int           `yaml:"rise"`           // good checks before it's up again
	FailbackAfter time.Duration `yaml:"failback_after"` // how long the primary must stay up before traffic goes back
	// how long to wait for an upstream's response headers. a frozen cloud
	// accepts connections and then says nothing, this is what notices
	UpstreamTimeout time.Duration   `yaml:"upstream_timeout"`
	Clouds          []Cloud         `yaml:"clouds"`
	Hosts           map[string]Host `yaml:"hosts"`
}

// Host is what the router knows about one app. a bare string in the yaml is
// just the health path.
type Host struct {
	Health string `yaml:"health"`
	// run when the primary cloud goes down for this host, e.g. promote the
	// standby database in the other cloud. the cloud names are passed as
	// $FROM and $TO
	OnPrimaryDown string `yaml:"on_primary_down"`
	// false pins the host to wherever it failed over to until someone calls
	// /release: right for anything whose data moved with it
	Failback *bool `yaml:"failback"`
}

func (h *Host) UnmarshalYAML(n *yaml.Node) error {
	if n.Kind == yaml.ScalarNode {
		h.Health = n.Value
		return nil
	}
	type plain Host
	return n.Decode((*plain)(h))
}

func (h Host) failback() bool { return h.Failback == nil || *h.Failback }

type Cloud struct {
	Name string `yaml:"name"`
	URL  string `yaml:"url"`
	url  *url.URL
}

func LoadConfig(path string) (*Config, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	c := &Config{Listen: ":8080", Admin: ":9101", Interval: 2 * time.Second, Timeout: time.Second,
		Fall: 3, Rise: 2, FailbackAfter: 10 * time.Second, UpstreamTimeout: 5 * time.Second}
	if err := yaml.Unmarshal(b, c); err != nil {
		return nil, err
	}
	return c, c.validate()
}

func (c *Config) validate() error {
	if len(c.Clouds) == 0 {
		return fmt.Errorf("no clouds")
	}
	if len(c.Hosts) == 0 {
		return fmt.Errorf("no hosts")
	}
	if c.Fall < 1 || c.Rise < 1 {
		return fmt.Errorf("fall and rise must be at least 1")
	}
	for i := range c.Clouds {
		u, err := url.Parse(c.Clouds[i].URL)
		if err != nil || u.Scheme == "" || u.Host == "" {
			return fmt.Errorf("cloud %q: bad url %q", c.Clouds[i].Name, c.Clouds[i].URL)
		}
		c.Clouds[i].url = u
	}
	return nil
}
