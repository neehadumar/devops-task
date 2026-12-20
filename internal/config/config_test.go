package config

import (
	"log/slog"
	"testing"
	"time"
)

func env(m map[string]string) func(string) string {
	return func(k string) string { return m[k] }
}

func TestDefaults(t *testing.T) {
	c, err := load(env(nil))
	if err != nil {
		t.Fatal(err)
	}
	if c.Port != 8080 || c.LogLevel != slog.LevelInfo || c.Environment != "development" ||
		c.ShutdownTimeout != 10*time.Second || c.EnableFaultEndpoint {
		t.Fatalf("unexpected defaults: %+v", c)
	}
}

func TestOverrides(t *testing.T) {
	c, err := load(env(map[string]string{
		"PORT": "9090", "LOG_LEVEL": "debug", "APP_ENV": "staging",
		"SHUTDOWN_TIMEOUT": "3s", "ENABLE_FAULT_ENDPOINT": "true",
	}))
	if err != nil {
		t.Fatal(err)
	}
	if c.Port != 9090 || c.LogLevel != slog.LevelDebug || c.Environment != "staging" ||
		c.ShutdownTimeout != 3*time.Second || !c.EnableFaultEndpoint {
		t.Fatalf("overrides not applied: %+v", c)
	}
}

func TestInvalidValues(t *testing.T) {
	cases := map[string]map[string]string{
		"port not a number": {"PORT": "abc"},
		"port out of range": {"PORT": "70000"},
		"bad log level":     {"LOG_LEVEL": "loud"},
		"bad duration":      {"SHUTDOWN_TIMEOUT": "soon"},
		"negative duration": {"SHUTDOWN_TIMEOUT": "-1s"},
		"bad fault flag":    {"ENABLE_FAULT_ENDPOINT": "maybe"},
	}
	for name, e := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := load(env(e)); err == nil {
				t.Fatal("expected an error")
			}
		})
	}
}
