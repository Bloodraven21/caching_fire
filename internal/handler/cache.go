package handler

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"github.com/gin-gonic/gin"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/metric"
	"go.opentelemetry.io/otel/trace"

	"github.com/your-org/caching-fire-go/internal/cache"
)

// payloadBytes is sized so the base64 encoding is exactly 2048 chars (2 KB).
const payloadBytes = 1536

type Cache struct {
	cache *cache.Client
	ttl   time.Duration

	hits    metric.Int64Counter
	misses  metric.Int64Counter
	stores  metric.Int64Counter
	latency metric.Float64Histogram
}

func NewCache(c *cache.Client, ttl time.Duration) *Cache {
	meter := otel.Meter("caching-fire-go")

	hits, _ := meter.Int64Counter("cache_hits_total",
		metric.WithDescription("Number of /fetch requests served from cache"),
	)
	misses, _ := meter.Int64Counter("cache_misses_total",
		metric.WithDescription("Number of /fetch requests where the key had expired or never existed"),
	)
	stores, _ := meter.Int64Counter("cache_stores_total",
		metric.WithDescription("Number of values written by /hit"),
	)
	latency, _ := meter.Float64Histogram("cache_operation_latency_seconds",
		metric.WithDescription("Duration of a single Valkey round trip"),
		metric.WithUnit("s"),
	)
	return &Cache{
		cache:   c,
		ttl:     ttl,
		hits:    hits,
		misses:  misses,
		stores:  stores,
		latency: latency,
	}
}

// Hit generates a 2 KB random payload, stores it under a fresh key, and
// returns the key so the caller can come back for it via /fetch.
func (h *Cache) Hit(c *gin.Context) {
	ctx := c.Request.Context()

	tracer := otel.Tracer("caching-fire-go")
	ctx, span := tracer.Start(ctx, "cache.hit",
		trace.WithAttributes(attribute.String("http.method", c.Request.Method)),
	)
	defer span.End()

	key, err := randomKey()
	if err != nil {
		slog.ErrorContext(ctx, "failed to generate cache key", "error", err)
		span.RecordError(err)
		c.JSON(http.StatusInternalServerError, gin.H{"error": "failed to generate key"})
		return
	}
	value, err := randomPayload()
	if err != nil {
		slog.ErrorContext(ctx, "failed to generate payload", "error", err)
		span.RecordError(err)
		c.JSON(http.StatusInternalServerError, gin.H{"error": "failed to generate payload"})
		return
	}

	storedAt := time.Now().UTC()
	start := time.Now()
	err = h.cache.Set(ctx, key, value, h.ttl)
	elapsed := time.Since(start).Seconds()
	h.latency.Record(ctx, elapsed, metric.WithAttributes(attribute.String("operation", "set")))

	if err != nil {
		slog.ErrorContext(ctx, "failed to store value", "error", err, "key", key)
		span.RecordError(err)
		c.JSON(http.StatusInternalServerError, gin.H{"error": "cache write failed"})
		return
	}

	h.stores.Add(ctx, 1)
	span.SetAttributes(
		attribute.String("cache.key", key),
		attribute.Int("cache.value_bytes", len(value)),
	)
	slog.InfoContext(ctx, "value cached",
		"key", key,
		"bytes", len(value),
		"ttl_seconds", h.ttl.Seconds(),
	)

	c.JSON(http.StatusOK, gin.H{
		"key":         key,
		"bytes":       len(value),
		"ttl_seconds": h.ttl.Seconds(),
		"stored_at":   storedAt,
		"expires_at":  storedAt.Add(h.ttl),
	})
}

// Fetch returns the cached value for ?key=. A key whose TTL has elapsed is a
// miss, reported as 404 so load tests can tell the two apart by status code.
func (h *Cache) Fetch(c *gin.Context) {
	ctx := c.Request.Context()

	tracer := otel.Tracer("caching-fire-go")
	ctx, span := tracer.Start(ctx, "cache.fetch",
		trace.WithAttributes(attribute.String("http.method", c.Request.Method)),
	)
	defer span.End()

	key := c.Query("key")
	if key == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": "query parameter 'key' is required"})
		return
	}
	span.SetAttributes(attribute.String("cache.key", key))

	start := time.Now()
	value, err := h.cache.Get(ctx, key)
	elapsed := time.Since(start).Seconds()
	h.latency.Record(ctx, elapsed, metric.WithAttributes(attribute.String("operation", "get")))

	switch {
	case errors.Is(err, cache.ErrMiss):
		h.misses.Add(ctx, 1)
		span.SetAttributes(attribute.Bool("cache.hit", false))
		slog.InfoContext(ctx, "cache miss", "key", key)
		c.JSON(http.StatusNotFound, gin.H{"key": key, "hit": false})
		return

	case err != nil:
		slog.ErrorContext(ctx, "failed to read value", "error", err, "key", key)
		span.RecordError(err)
		c.JSON(http.StatusInternalServerError, gin.H{"error": "cache read failed"})
		return
	}

	h.hits.Add(ctx, 1)
	span.SetAttributes(
		attribute.Bool("cache.hit", true),
		attribute.Int("cache.value_bytes", len(value)),
	)
	slog.InfoContext(ctx, "cache hit", "key", key, "bytes", len(value))

	c.JSON(http.StatusOK, gin.H{
		"key":   key,
		"hit":   true,
		"bytes": len(value),
		"value": value,
	})
}

func randomKey() (string, error) {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return "payload:" + hex.EncodeToString(b), nil
}

func randomPayload() (string, error) {
	b := make([]byte, payloadBytes)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(b), nil
}
