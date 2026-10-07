# IPFly Ruby SDK

A dependency-free Ruby client for the [IPFly](https://ipfly.world) IP geolocation API. One file, standard library only — it handles caching, retries, rate limiting, thread-safe request de-duplication, and batch lookups for you.

- **Zero gems required** — only `net/http`, `json`, `ipaddr`, `monitor`, and `thread` from the standard library
- **TTL + LRU caching** — in memory, or persisted to a JSON file across process runs
- **Resilient** — automatic retry with exponential backoff + jitter on network/5xx failures
- **Thread-safe de-duplication** — two threads looking up the same IP at the same time share one HTTP request
- **Efficient batching** — a bounded worker-thread pool for looking up many IPs at once
- **Typed errors** — a single `IPFly::Error` with `#status` and `#code`
- Works with **MRI, JRuby, and TruffleRuby** — no native extensions

---

## Where this SDK belongs

This client is meant to run **server-side** — a Rails/Sinatra app, a Rake task, a Sidekiq/background worker, a plain script. It is not meant to be shipped inside a distributed application where your API token could be extracted. If you need geolocation results in a browser-facing app, put this SDK behind your own backend endpoint and call that endpoint from the client (see the [Sinatra/Rails proxy example](#examples) below), or use the IPFly JavaScript SDK with a domain-restricted token for prototyping.

---

## Installation

No gem is published — copy `ipfly_sdk.rb` into your project.

```bash
# from your project root
curl -O https://ipfly.world/libs/ruby-sdk/ipfly_sdk.rb
```

```ruby
require_relative 'ipfly_sdk'

client = IPFly::Client.new('YOUR_TOKEN')
```

### Requirements

- Ruby 2.7+ (uses keyword arguments and `Struct` with a block; no newer syntax required)
- No gems — just the Ruby standard library

---

## Quick start

```ruby
require_relative 'ipfly_sdk'

client = IPFly::Client.new(
  'YOUR_TOKEN',
  include: 'security' # optional: request the security/ASN field set on every call
)

# Look up a specific IP
data = client.lookup('8.8.8.8')
puts "#{data['city']} #{data['country_name']} VPN: #{data['security']['is_vpn']}"

# Look up the caller's own IP (omit the ip argument)
me = client.lookup_self
puts "You appear to be in #{me['city']}"

# Handle errors explicitly
begin
  client.lookup('not-an-ip')
rescue IPFly::Error => e
  puts "#{e.code}: #{e.message}"
end
```

---

## Configuration reference

All options are keyword arguments to `IPFly::Client.new(token, **options)`.

| Option | Type | Default | Description |
|---|---|---|---|
| `token` (positional) | `String` | **required** | Your IPFly API token. |
| `base_url` | `String` | `https://ipfly.world/api` | Override to point at your own backend proxy. |
| `include` | `String` | `nil` | Default `include` value sent with every request (e.g. `"security"`). Overridable per call. |
| `timeout` | `Numeric` | `8.0` | Per-request timeout in seconds. |
| `retries` | `Integer` | `2` | Retry attempts for network errors and `5xx` responses. `4xx` is never retried. |
| `retry_delay` | `Numeric` | `0.3` | Base delay (seconds) for exponential backoff; jitter is added automatically. |
| `rate_limit` | `Numeric` | `0` (unlimited) | Max requests/second this client will issue. |
| `concurrency` | `Integer` | `6` | Default max worker threads for `batch_lookup`. |
| `cache` | `Hash` | see below | Response cache settings (see next table). |
| `debug` | `Boolean` | `false` | Print internal lifecycle events to `$stderr` (tokens are redacted). |
| `on_request` | `#call` | `nil` | `->(ip, url) { }` — fired right before a network request is sent. |
| `on_response` | `#call` | `nil` | `->(ip, data, from_cache) { }` — fired after a successful lookup. |
| `on_error` | `#call` | `nil` | `->(ip, error) { }` — fired when a lookup ultimately fails (after retries). |
| `on_cache_hit` | `#call` | `nil` | `->(ip, data) { }` — fired when a cached response is served instead of a network call. |

### `cache` hash keys

| Key | Type | Default | Description |
|---|---|---|---|
| `:enabled` | `Boolean` | `true` | Set `false` to disable caching entirely. |
| `:ttl` | `Numeric` | `300` | How long a cached response stays valid, in **seconds**. |
| `:max_size` | `Integer` | `500` | Max cached entries before least-recently-used entries are evicted. |
| `:storage` | `:memory \| :file` | `:memory` | `:file` persists the cache to a JSON file across process runs (good for scripts and Rake tasks; not built for high write concurrency). |
| `:path` | `String` | `.ipfly_cache.json` | File path used when `storage: :file`. |

```ruby
client = IPFly::Client.new(
  'YOUR_TOKEN',
  cache: { storage: :file, path: '/tmp/ipfly_cache.json', ttl: 3600 }
)
```

> **Rails note:** if you're running Puma/Unicorn with multiple worker *processes*, `:memory` caching is per-process, same as PHP-FPM — it won't be shared across workers. Use `:file` storage, or wrap `Rails.cache` (backed by Redis/Memcached) behind your own adapter if you need a cache shared across all workers (see [Extending the cache](#extending-the-cache)).

---

## API

### `#lookup(ip = nil, include: nil, skip_cache: false, timeout: nil)`
Look up a single IP. Pass `nil` (or omit) to geolocate the caller.

```ruby
client.lookup(
  '1.1.1.1',
  include: 'security', # overrides the client-level `include` for this call only
  skip_cache: true,     # force a fresh network request, bypassing the cache
  timeout: 3.0            # override the client's default timeout for this call
)
```
Returns the parsed JSON response as a `Hash`. Raises `IPFly::Error` on failure.

### `#lookup_self(**kwargs)`
Shorthand for `lookup(nil, **kwargs)` — geolocates the caller's own IP.

### `#batch_lookup(ips, concurrency: nil, **kwargs)`
Looks up an array of IPs using a bounded pool of worker threads (`concurrency` overrides the client default). This call **never raises** for an individual IP failure — it returns an array of `IPFly::BatchResult` in the same order as `ips`:

```ruby
results = client.batch_lookup(['8.8.8.8', '1.1.1.1', 'not-an-ip'])
results.each do |r|
  if r.ok?
    puts "#{r.ip} -> #{r.data['city']}"
  else
    puts "#{r.ip} failed: #{r.error.code}"
  end
end
```

`BatchResult` is a `Struct`: `ip`, `ok` (also available as `#ok?`), `data`, `error`.

### `#clear_cache`
Empties the response cache immediately.

### `#cache_stats`
Returns `{ enabled:, size:, ttl:, max_size: }` — useful for logging or a health-check endpoint.

### `IPFly.valid_ip?(ip)`
Module-level helper — validates an IPv4 or IPv6 string without making a request.

```ruby
IPFly.valid_ip?('8.8.8.8')               # true
IPFly.valid_ip?('2001:4860:4860::8888')  # true
IPFly.valid_ip?('not-an-ip')             # false
```

---

## Response shape

Successful lookups return the same JSON structure the IPFly API returns, unchanged, as a Ruby `Hash` with **string keys** (not symbols) — see the [IPFly API docs](https://ipfly.world) for the full field reference. Shape depends on your plan and the `include` value requested (`security` and ASN/company fields require Pro or higher).

```ruby
{
  "ip" => "8.8.8.8",
  "hostname" => "dns.google",
  "country_name" => "United States",
  "city" => "Mountain View",
  "latitude" => "37.4056",
  "longitude" => "-122.0775",
  "time_zone" => { "name" => "America/New_York", "..." => "..." },
  "asn" => { "asn" => "AS15169", "name" => "Google LLC", "..." => "..." },
  "security" => { "is_vpn" => false, "is_tor" => false, "..." => "..." }
}
```

---

## Error handling

All failures raise `IPFly::Error`, a `StandardError` subclass with:

| Attribute | Description |
|---|---|
| `#message` | Human-readable description. |
| `#status` | HTTP status code, if the request reached the server (`nil` for network/timeout errors). |
| `#code` | Machine-readable code — see table below. |
| `#cause` | The underlying exception or decoded response body, when available. |

| `code` | Meaning |
|---|---|
| `MISSING_TOKEN` | No token was supplied when creating the client. |
| `INVALID_IP` | The IP string failed local validation before any request was sent. |
| `TIMEOUT` | The request exceeded `timeout`. |
| `NETWORK_ERROR` | The request failed before a response was received (offline, DNS, connection refused, etc). |
| `HTTP_ERROR` / server-provided code | The API responded with a non-2xx status. Check `#status` (401 = bad token, 403 = plan/permission issue, 404 = private/bogon IP, 429/5xx = retry-worthy). |
| `BAD_RESPONSE` | The server responded but the body wasn't valid JSON. |

```ruby
client = IPFly::Client.new('YOUR_TOKEN')

begin
  client.lookup('8.8.8.8')
rescue IPFly::Error => e
  if e.code == 'TIMEOUT'
    # retry later, log, fall back to a default
  elsif e.status == 401
    # token is invalid — surface a config error, don't retry
  end
  puts e.message
end
```

---

## Performance notes

- **Caching** avoids re-querying the same IP within the TTL window — handy for a request handler looking up the same visitor repeatedly, or a batch job re-processing overlapping log files.
- **De-duplication**: if two threads call `lookup('1.2.3.4')` at the same moment, only one HTTP request goes out; both get the same result.
- **Rate limiting** is a courtesy limiter on the *client* side — it smooths bursts (e.g. a bulk-enrichment script) so you don't blow through your plan's requests/second in a tight loop.
- **Retries** only apply to transient failures (network errors, timeouts, `5xx`). A `401`/`403`/`404` fails fast since retrying won't fix a bad token or a private IP.
- **Threads, not `Ractor` or `Fiber`**: `batch_lookup` uses plain `Thread` objects in a worker pool, which is fine for I/O-bound HTTP calls even under MRI's GIL (the GIL releases during blocking I/O). No extra concurrency library required.

### Extending the cache

For a multi-process deployment (Puma/Unicorn workers, multiple dynos), implement the same four-method interface as `MemoryStore`/`FileStore` (`get`, `set`, `delete`, `keys`, `size`, `clear`) over whatever shared store you already use, and pass an instance where `CacheManager` is constructed — or simplest, wrap `Rails.cache`:

```ruby
class RailsCacheStore
  def initialize(prefix: 'ipfly:')
    @prefix = prefix
  end

  def get(key)
    Rails.cache.read("#{@prefix}#{key}")
  end

  def set(key, value)
    Rails.cache.write("#{@prefix}#{key}", value)
  end

  def delete(key)
    Rails.cache.delete("#{@prefix}#{key}")
  end

  # Rails.cache doesn't support key enumeration by default, so LRU
  # eviction and #size are left to your cache store's own expiry policy.
  def keys
    []
  end

  def size
    0
  end

  def clear
    nil
  end
end
```

---

## Examples

### Enriching a CSV of visitor IPs

```ruby
require 'csv'
require_relative 'ipfly_sdk'

client = IPFly::Client.new(ENV.fetch('IPFLY_TOKEN'), cache: { storage: :file, path: 'geo_cache.json' })

ips = CSV.read('visitors.csv', headers: true).map { |row| row['ip'] }

client.batch_lookup(ips, concurrency: 8).each do |result|
  if result.ok?
    puts "#{result.ip} -> #{result.data['country_name']}"
  else
    puts "#{result.ip} -> error: #{result.error.code}"
  end
end
```

### A minimal Sinatra proxy (keep the token server-side)

```ruby
require 'sinatra'
require_relative 'ipfly_sdk'

client = IPFly::Client.new(ENV.fetch('IPFLY_TOKEN'))

get '/api/geo' do
  content_type :json
  ip = params['ip'] || request.ip
  begin
    client.lookup(ip, include: 'security').to_json
  rescue IPFly::Error => e
    status e.status || 502
    { error: e.code, message: e.message }.to_json
  end
end
```

### A Rails controller

```ruby
class GeoController < ApplicationController
  def show
    client = Rails.application.config.x.ipfly_client # memoize this in an initializer
    data = client.lookup(params[:ip] || request.remote_ip, include: 'security')
    render json: data
  rescue IPFly::Error => e
    render json: { error: e.code, message: e.message }, status: e.status || 502
  end
end
```

Your frontend (browser JS, mobile app, etc.) calls `/api/geo` on your own server — the IPFly token stays in this process and is never sent to the client.

---

## License

MIT — use it, fork it, ship it.
