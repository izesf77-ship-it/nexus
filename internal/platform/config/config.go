package config

import (
	"bufio"
	"fmt"
	"os"
	"strconv"
	"strings"
)

// Config is the process configuration. Values are read from the environment;
// a config file is a simple KEY=VALUE list loaded first and overridden by the
// real environment (12-factor style, secrets never live in the repository).
type Config struct {
	Env              string
	HTTPAddr         string
	DatabaseURL      string
	DatabaseMaxConns int
	Debug            bool
}

func Load(path string) (Config, error) {
	if path != "" {
		fileEnv, err := readEnvFile(path)
		if err != nil {
			return Config{}, err
		}
		for k, v := range fileEnv {
			if _, exists := os.LookupEnv(k); !exists {
				if err := os.Setenv(k, v); err != nil {
					return Config{}, fmt.Errorf("set %s: %w", k, err)
				}
			}
		}
	}

	cfg := Config{
		Env:              getenv("NEXUS_ENV", "development"),
		HTTPAddr:         getenv("NEXUS_HTTP_ADDR", ":8080"),
		DatabaseURL:      getenv("NEXUS_DATABASE_URL", ""),
		DatabaseMaxConns: getenvInt("NEXUS_DATABASE_MAX_CONNS", 25),
		Debug:            getenvBool("NEXUS_DEBUG", false),
	}
	if cfg.DatabaseMaxConns < 1 {
		return Config{}, fmt.Errorf("NEXUS_DATABASE_MAX_CONNS must be >= 1")
	}
	return cfg, nil
}

func readEnvFile(path string) (map[string]string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", path, err)
	}
	defer f.Close()

	out := make(map[string]string)
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("%s: invalid line %q", path, line)
		}
		out[strings.TrimSpace(key)] = strings.TrimSpace(value)
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

func getenv(key, fallback string) string {
	if v, ok := os.LookupEnv(key); ok && v != "" {
		return v
	}
	return fallback
}

func getenvInt(key string, fallback int) int {
	v, ok := os.LookupEnv(key)
	if !ok || v == "" {
		return fallback
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return fallback
	}
	return n
}

func getenvBool(key string, fallback bool) bool {
	v, ok := os.LookupEnv(key)
	if !ok || v == "" {
		return fallback
	}
	b, err := strconv.ParseBool(v)
	if err != nil {
		return fallback
	}
	return b
}
