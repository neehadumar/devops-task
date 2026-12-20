// Package config loads runtime configuration from environment variables.
package config

import (
	"fmt"
	"log/slog"
	"os"
	"strconv"
	"strings"
	"time"
)

// Config is the complete runtime configuration of the service.
type Config struct {
	Port                int
	LogLevel            slog.Level
	Environment         string
	ShutdownTimeout     time.Duration
	EnableFaultEndpoint bool
}

// Load reads configuration from the environment, applying defaults and
// validating values. It fails fast on bad input rather than silently falling
// back, so a typo in a manifest surfaces at startup, not in production traffic.
func Load() (Config, error) {
	return load(os.Getenv)
}

func load(getenv func(string) string) (Config, error) {
	c := Config{
		Port:            8080,
		LogLevel:        slog.LevelInfo,
		Environment:     "development",
		ShutdownTimeout: 10 * time.Second,
	}

	if v := getenv("PORT"); v != "" {
		p, err := strconv.Atoi(v)
		if err != nil || p < 1 || p > 65535 {
			return c, fmt.Errorf("invalid PORT %q: must be 1-65535", v)
		}
		c.Port = p
	}

	if v := getenv("LOG_LEVEL"); v != "" {
		var lvl slog.Level
		if err := lvl.UnmarshalText([]byte(strings.ToUpper(v))); err != nil {
			return c, fmt.Errorf("invalid LOG_LEVEL %q: use debug|info|warn|error", v)
		}
		c.LogLevel = lvl
	}

	if v := getenv("APP_ENV"); v != "" {
		c.Environment = v
	}

	if v := getenv("SHUTDOWN_TIMEOUT"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d <= 0 {
			return c, fmt.Errorf("invalid SHUTDOWN_TIMEOUT %q: use a Go duration like 10s", v)
		}
		c.ShutdownTimeout = d
	}

	if v := getenv("ENABLE_FAULT_ENDPOINT"); v != "" {
		b, err := strconv.ParseBool(v)
		if err != nil {
			return c, fmt.Errorf("invalid ENABLE_FAULT_ENDPOINT %q: use true|false", v)
		}
		c.EnableFaultEndpoint = b
	}

	return c, nil
}
