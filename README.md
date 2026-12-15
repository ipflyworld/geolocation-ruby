# IPFly Ruby SDK · IP geolocation API

The [IPFly](https://ipfly.world/) Ruby client turns an IPv4 or IPv6 address into country, city, currency and time zone data. Suggest an IANA time zone such as `America/Toronto` at onboarding. Store the user's confirmed choice so Rails can schedule reports through daylight saving changes. The example falls back to UTC.

**Ruby 2.7+ · Standard library · Rails and background jobs**

[SDK guide](https://ipfly.world/sdk/ruby) · [Ruby source](ipfly_sdk.rb) · [Download](https://ipfly.world/libs/ruby-sdk/ipfly_sdk.rb) · [API reference](https://ipfly.world/documentation) · [All five SDKs](https://github.com/ipflyworld/geolocation-api#choose-your-integration)

[Quick example](#suggest-a-workspace-time-zone) · [Batch and bulk](#batch-and-bulk-lookups) · [API methods](#api) · [Errors](#error-handling)

## Install from RubyGems

Install [ipfly](https://rubygems.org/gems/ipfly) in your Ruby environment.

```bash
gem install ipfly
```

For Rails or another Bundler application, run `bundle add ipfly`. Load the gem with `require 'ipfly'`.

### Build from source

To use the RubyGems layout from a checkout, run these commands in the repository root. The installed gem exposes `require 'ipfly'`.

```bash
gem build ipfly.gemspec
gem install --local ipfly-1.0.0.gem
ruby -ripfly -e 'puts IPFly::VERSION'
```

### Standalone download

```bash
curl -fsSL https://ipfly.world/libs/ruby-sdk/ipfly_sdk.rb -o ipfly_sdk.rb
```

For the standalone file, save the example as `lookup.rb` next to [ipfly_sdk.rb](ipfly_sdk.rb) and replace `require 'ipfly'` with `require_relative 'ipfly_sdk'`. Results are hashes with string keys.

[Create a key](https://ipfly.world/billing/) and set `IPFLY_TOKEN` in the server environment. Never put the key in a browser bundle, mobile app or committed file. The API uses a query parameter for authentication. Keep request URLs, callback arguments and raw exceptions out of logs.

## Suggest a workspace time zone

```ruby
require 'ipfly'

client = IPFly::Client.new(ENV.fetch('IPFLY_TOKEN'))
begin
  data = client.lookup(ARGV.first || '8.8.8.8')
  puts data.dig('time_zone', 'name') || 'UTC'
rescue IPFly::Error => e
  abort "IPFly lookup failed (#{e.status || e.code})"
end
```

Replace `8.8.8.8` with a public IPv4 address or try `2001:4860:4860::8888` for IPv6. Without an IP, the API looks up the caller's outbound address. For visitor geolocation, pass the IP your application obtains through its trusted proxy configuration.

> [!TIP]
> **SaaS integration**
>
> In Rails, set up one client in an initializer and read `request.remote_ip` after configuring trusted proxies. Only suggest a zone for new profiles. A user connecting from a hotel should keep their saved schedule.

## Batch and bulk lookups

| Task | Approach |
| --- | --- |
| Reuse the SDK cache and handle results in input order | `client.batch_lookup(ips, concurrency: 4)` runs individual lookups with bounded concurrency. |
| Enrich up to 100 distinct IPs per HTTP request | [Bulk example](examples/bulk.rb) sends JSON to `POST /api?bulk=true` and handles errors per row. |
| Add network risk signals | `client.lookup(ip, include: 'security')` requests optional data on eligible plans. Check for a missing `security` object before reading VPN or proxy flags. |

### Run from a clone

From a clone, run `ruby -c ipfly_sdk.rb` to check the source syntax. The examples load the client from the repository. The bulk example uses `Net::HTTP` and `JSON` directly.

```bash
ruby examples/lookup.rb
ruby examples/bulk.rb
```

[Single IP example](examples/lookup.rb) · [Bulk POST example](examples/bulk.rb) · [Configuration](#configuration-reference) · [Error handling](#error-handling)

Both examples use your IPFly quota. A batch of 20 successful addresses uses 20 lookups even if a filter returns only five rows. Check `successful` and `matched` separately. Pause on HTTP 429 and review your usage before resuming.

### Customize the REST response

The [bulk example](examples/bulk.rb) uses `fields=ip,country_code2`, `format=array` and `meta=true`. Edit its **HTTP query** to try the following options. The SDK's client methods have their own documented option sets.

| Goal | REST query parameters |
| --- | --- |
| Get a local time zone and currency | `fields=time_zone.name,currency.code` |
| Omit a hostname and keep empty coordinate keys | `exclude=hostname&mask=latitude,longitude` |
| Export a flat report | `fields=ip,city,currency.code&flat=true&compact=true` |
| Keep US rows in a batch | `fields=ip,country_code2&match=country_code2:US` |

With `flat=true`, read `currency.code` as one literal key. Without it, read `code` inside `currency`. Field selection depends on the plan. Treat IP location as approximate and let users override inferred defaults.

[Bulk API](https://ipfly.world/documentation#bulk) · [IP to location fields](https://ipfly.world/documentation#response-filtering) · [ASN and company data](https://ipfly.world/documentation#field-groups) · [Status codes](https://ipfly.world/documentation#errors)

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
| `debug` | `Boolean` | `false` | Print internal lifecycle events to `$stderr` in development only. |
| `on_request` | `#call` | `nil` | `->(ip, url) { }` receives the IP and a URL with the token masked. |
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
  ENV.fetch('IPFLY_TOKEN'),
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

Successful lookups return the same JSON structure the IPFly API returns, unchanged, as a Ruby `Hash` with **string keys** (not symbols) — see the [IPFly API docs](https://ipfly.world/documentation) for the full field reference. ASN and company data depend on your plan. Security requires an eligible key and `include=security`.

```ruby
{
  "ip" => "8.8.8.8",
  "hostname" => "dns.google",
  "country_name" => "United States",
  "city" => "Mountain View",
  "latitude" => "37.4056",
  "longitude" => "-122.0775",
  "time_zone" => { "name" => "America/Los_Angeles", "..." => "..." },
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
| `HTTP_ERROR` / server-provided code | The API responded with a non-2xx status. Check `#status` (403 indicates an access problem, 429 indicates a usage limit). |
| `BAD_RESPONSE` | The server responded but the body wasn't valid JSON. |

```ruby
client = IPFly::Client.new(ENV.fetch('IPFLY_TOKEN'))

begin
  client.lookup('8.8.8.8')
rescue IPFly::Error => e
  if e.code == 'TIMEOUT'
    # retry later, log, fall back to a default
  elsif e.status == 403
    # check token and access restrictions — surface a config error, don't retry
  end
  puts e.code
end
```

---

## Performance notes

- **Caching** avoids re-querying the same IP within the TTL window — handy for a request handler looking up the same visitor repeatedly, or a batch job re-processing overlapping log files.
- **De-duplication**: if two threads call `lookup('1.2.3.4')` at the same moment, only one HTTP request goes out; both get the same result.
- **Rate limiting** is a courtesy limiter on the *client* side — it smooths bursts (e.g. a bulk-enrichment script) so you don't blow through your plan's requests/second in a tight loop.
- **Retries** only apply to transient failures (network errors, timeouts, `5xx`). A 4xx response fails fast since retrying won't fix a bad token or a private IP.
- **Concurrency**: `batch_lookup` uses plain `Thread` objects in a worker pool, which is fine for I/O-bound HTTP calls even under MRI's GIL (the GIL releases during blocking I/O). No extra concurrency library required.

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

For public routes, configure trusted proxies, rate limits and access controls before deployment. Keep cache files outside the web root. Return only the fields needed by your UI.

### Enriching a CSV of visitor IPs

```ruby
# Install the csv gem if your Ruby distribution omits it.
require 'csv'
require 'ipfly'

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
require 'ipfly'

client = IPFly::Client.new(ENV.fetch('IPFLY_TOKEN'))

get '/api/geo' do
  content_type :json
  ip = request.ip
  begin
    { country: client.lookup(ip)['country_code2'] }.to_json
  rescue IPFly::Error => e
    status e.status || 502
    { error: e.code }.to_json
  end
end
```

### A Rails controller

```ruby
class GeoController < ApplicationController
  def show
    client = Rails.application.config.x.ipfly_client # memoize this in an initializer
    data = client.lookup(request.remote_ip)
    render json: { country: data['country_code2'] }
  rescue IPFly::Error => e
    render json: { error: e.code }, status: e.status || 502
  end
end
```

Your frontend (browser JS, mobile app, etc.) calls `/api/geo` on your own server — the IPFly token stays in this process and is never sent to the client.

---

## License

[MIT](LICENSE)
