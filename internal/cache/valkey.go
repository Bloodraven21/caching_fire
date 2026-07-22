package cache

import (
	"context"
	"errors"
	"time"

	"github.com/valkey-io/valkey-go"
)

// ErrMiss is returned by Get when the key is absent or its TTL has expired.
var ErrMiss = errors.New("cache miss")

type Client struct {
	valkey valkey.Client
}

func New(addr string) (*Client, error) {
	c, err := valkey.NewClient(valkey.ClientOption{
		InitAddress: []string{addr},
	})
	if err != nil {
		return nil, err
	}
	return &Client{valkey: c}, nil
}

// Set stores value under key and expires it after ttl.
func (c *Client) Set(ctx context.Context, key, value string, ttl time.Duration) error {
	cmd := c.valkey.B().Set().Key(key).Value(value).ExSeconds(int64(ttl.Seconds())).Build()
	return c.valkey.Do(ctx, cmd).Error()
}

// Get returns the value for key, or ErrMiss if it is not cached.
func (c *Client) Get(ctx context.Context, key string) (string, error) {
	v, err := c.valkey.Do(ctx, c.valkey.B().Get().Key(key).Build()).ToString()
	if valkey.IsValkeyNil(err) {
		return "", ErrMiss
	}
	if err != nil {
		return "", err
	}
	return v, nil
}

// Ping checks connectivity, used by the readiness path at startup.
func (c *Client) Ping(ctx context.Context) error {
	return c.valkey.Do(ctx, c.valkey.B().Ping().Build()).Error()
}

func (c *Client) Close() {
	c.valkey.Close()
}
