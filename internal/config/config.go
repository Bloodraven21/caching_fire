package config

import (
	"os"
	"strconv"
	"time"
)

type Config struct {
	HTTPAddr     string
	OTLPEndpoint string
	ServiceName  string
	LogLevel     string
	ValkeyAddr   string
	CacheTTL     time.Duration
}

func Load() Config {
	return Config{
		HTTPAddr:     getEnv("HTTP_ADDR", ":8080"),
		OTLPEndpoint: getEnv("OTEL_EXPORTER_OTLP_ENDPOINT", "localhost:4317"),
		ServiceName:  getEnv("OTEL_SERVICE_NAME", "caching-fire-go"),
		LogLevel:     getEnv("LOG_LEVEL", "info"),
		ValkeyAddr:   getEnv("VALKEY_ADDR", "localhost:6379"),
		CacheTTL:     time.Duration(getEnvInt("CACHE_TTL_SECONDS", 10)) * time.Second,
	}
}

func getEnv(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func getEnvInt(key string, def int) int {
	if v := os.Getenv(key); v != "" {
		if i, err := strconv.Atoi(v); err == nil {
			return i
		}
	}
	return def
}
