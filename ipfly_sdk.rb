# frozen_string_literal: true

#
# IPFly SDK for Ruby
# ===================
#
# A dependency-free Ruby client for the IPFly IP Geolocation API
# (https://ipfly.world).
#
# Features
# --------
# - Zero gems required -- net/http, json, ipaddr, monitor, thread from
#   the standard library only
# - TTL + LRU response caching, backed by memory or an on-disk JSON file
# - Automatic retry with exponential backoff + jitter (network errors
#   and 5xx responses only; 4xx is never retried)
# - Thread-safe in-flight request de-duplication (two threads looking
#   up the same IP at the same time share one HTTP request)
# - Client-side rate limiting (token bucket)
# - Batch lookups via a bounded worker-thread pool
# - A typed IPFly::Error with #status and #code
#
# Security note
# -------------
# Keep your API token server-side. This SDK is meant to run in a
# backend process (a Rails/Sinatra app, a Rake task, a worker, a
# script) -- never embed a raw token in code that ships to end users.
# If you need to call IPFly from an untrusted client, proxy the
# request through your own backend, or restrict the token's allowed
# origins/IPs in your IPFly dashboard.
#
# (c) IPFly SDK contributors -- MIT License
#

require 'net/http'
require 'uri'
require 'json'
require 'ipaddr'
require 'monitor'
require 'thread'

module IPFly
  VERSION = '1.0.0'

  DEFAULT_BASE_URL = 'https://ipfly.world/api'
  DEFAULT_CACHE_TTL = 300 # seconds
  DEFAULT_CACHE_MAX_SIZE = 500

  # Raised for any failed IPFly lookup.
  class Error < StandardError
    attr_reader :status, :code, :cause

    def initialize(message, status: nil, code: 'UNKNOWN', cause: nil)
      super(message)
      @status = status
      @code = code
      @cause = cause
    end
  end

  # One entry of a BatchResult list returned by Client#batch_lookup.
  BatchResult = Struct.new(:ip, :ok, :data, :error) do
    def ok?
      ok
    end
  end

  # Validate an IPv4 or IPv6 address string without making a request.
  def self.valid_ip?(ip)
    return false if ip.nil? || ip.empty?

    IPAddr.new(ip)
    true
  rescue IPAddr::Error, ArgumentError
    false
  end

  def self.jittered_backoff(attempt, base_delay)
    exp = base_delay * (2**attempt)
    jitter = rand * base_delay
    [exp + jitter, 30.0].min # cap at 30s
  end

  def self.cache_key(ip, include)
    "#{ip || '__self__'}|#{include || ''}"
  end

  # ---------------------------------------------------------------------
  # Cache backends
  # ---------------------------------------------------------------------

  # In-process cache backed by a plain Hash (insertion-ordered in Ruby).
  class MemoryStore
    def initialize
      @data = {}
      @lock = Mutex.new
    end

    def get(key)
      @lock.synchronize { @data[key] }
    end

    def set(key, value)
      @lock.synchronize do
        @data.delete(key) # re-insert at the end (LRU touch)
        @data[key] = value
      end
    end

    def delete(key)
      @lock.synchronize { @data.delete(key) }
    end

    def keys
      @lock.synchronize { @data.keys.dup }
    end

    def size
      @lock.synchronize { @data.size }
    end

    def clear
      @lock.synchronize { @data.clear }
    end
  end

  # A JSON-file-backed cache for persistence across process runs. Not
  # suited to high write concurrency (it rewrites the whole file on
  # every #set) -- fine for CLI scripts, Rake tasks, and low/medium
  # traffic services.
  class FileStore
    def initialize(path)
      @path = path
      @lock = Mutex.new
      write({}) unless File.exist?(@path)
    end

    def get(key)
      @lock.synchronize { read[key] }
    end

    def set(key, value)
      @lock.synchronize do
        data = read
        data.delete(key)
        data[key] = value
        write(data)
      end
    end

    def delete(key)
      @lock.synchronize do
        data = read
        data.delete(key)
        write(data)
      end
    end

    def keys
      @lock.synchronize { read.keys }
    end

    def size
      @lock.synchronize { read.size }
    end

    def clear
      @lock.synchronize { write({}) }
    end

    private

    def read
      JSON.parse(File.read(@path))
    rescue Errno::ENOENT, JSON::ParserError
      {}
    end

    def write(data)
      tmp = "#{@path}.tmp.#{Process.pid}"
      File.write(tmp, JSON.generate(data))
      File.rename(tmp, @path)
    end
  end

  # TTL + size-bounded LRU cache on top of a pluggable store.
  class CacheManager
    def initialize(enabled: true, ttl: DEFAULT_CACHE_TTL, max_size: DEFAULT_CACHE_MAX_SIZE,
                    storage: :memory, path: nil)
      @enabled = enabled
      @ttl = ttl
      @max_size = max_size
      @store = storage == :file ? FileStore.new(path || '.ipfly_cache.json') : MemoryStore.new
    end

    def get(key)
      return nil unless @enabled

      entry = @store.get(key)
      return nil unless entry

      if Time.now.to_f - entry['stored_at'] > @ttl
        @store.delete(key)
        return nil
      end
      entry['value']
    end

    def set(key, value)
      return unless @enabled

      evict_if_needed
      @store.set(key, { 'value' => value, 'stored_at' => Time.now.to_f })
    end

    def clear
      @store.clear
    end

    def stats
      { enabled: @enabled, size: @store.size, ttl: @ttl, max_size: @max_size }
    end

    private

    def evict_if_needed
      return if @store.size < @max_size

      keys = @store.keys
      to_evict = keys[0, [1, keys.size - @max_size + 1].max]
      to_evict.each { |k| @store.delete(k) }
    end
  end

  # Simple token-bucket rate limiter.
  class RateLimiter
    def initialize(max_per_second = 0)
      @capacity = max_per_second.positive? ? max_per_second.to_f : nil
      @tokens = @capacity || 0
      @last_refill = Time.now
      @lock = Mutex.new
    end

    def acquire
      return unless @capacity

      loop do
        acquired = @lock.synchronize do
          now = Time.now
          elapsed = now - @last_refill
          @tokens = [@capacity, @tokens + (elapsed * @capacity)].min
          @last_refill = now
          if @tokens >= 1
            @tokens -= 1
            true
          else
            false
          end
        end
        return if acquired

        sleep 0.05
      end
    end
  end

  # ---------------------------------------------------------------------
  # Main client
  # ---------------------------------------------------------------------

  class Client
    # @param token [String] your IPFly API token (required)
    # @param base_url [String] override to point at your own backend proxy
    # @param include [String, nil] default `include` value sent with every request
    # @param timeout [Numeric] per-request timeout in seconds
    # @param retries [Integer] retry attempts on network errors / 5xx responses
    # @param retry_delay [Numeric] base delay (seconds) for exponential backoff
    # @param rate_limit [Numeric] max requests/second this client will issue (0 = unlimited)
    # @param concurrency [Integer] default max worker threads for #batch_lookup
    # @param cache [Hash] cache options -- :enabled, :ttl, :max_size, :storage (:memory/:file), :path
    # @param debug [Boolean] print internal lifecycle events to $stderr
    # @param on_request [#call, nil] ->(ip, url) { }
    # @param on_response [#call, nil] ->(ip, data, from_cache) { }
    # @param on_error [#call, nil] ->(ip, error) { }
    # @param on_cache_hit [#call, nil] ->(ip, data) { }
    def initialize(token, base_url: DEFAULT_BASE_URL, include: nil, timeout: 8.0, retries: 2,
                    retry_delay: 0.3, rate_limit: 0, concurrency: 6, cache: {}, debug: false,
                    on_request: nil, on_response: nil, on_error: nil, on_cache_hit: nil)
      raise Error.new('IPFly: a token is required to create a client.', code: 'MISSING_TOKEN') if token.nil? || token.empty?

      @token = token
      @base_url = base_url
      @include = include
      @timeout = timeout
      @retries = retries
      @retry_delay = retry_delay
      @concurrency = concurrency
      @debug = debug

      cache ||= {}
      @cache = CacheManager.new(
        enabled: cache.fetch(:enabled, true),
        ttl: cache.fetch(:ttl, DEFAULT_CACHE_TTL),
        max_size: cache.fetch(:max_size, DEFAULT_CACHE_MAX_SIZE),
        storage: cache.fetch(:storage, :memory),
        path: cache[:path]
      )
      @limiter = RateLimiter.new(rate_limit)

      @pending_lock = Mutex.new
      @pending_cond = ConditionVariable.new
      @pending = {}          # key => true while a leader thread is working on it
      @pending_results = {}  # key => [true, data] or [false, error]

      @on_request = on_request
      @on_response = on_response
      @on_error = on_error
      @on_cache_hit = on_cache_hit
    end

    # Look up a single IP. Pass nil (or omit) to geolocate the caller.
    #
    # @raise [IPFly::Error] on validation failure, network failure, or a
    #   non-2xx API response (after retries are exhausted)
    def lookup(ip = nil, include: nil, skip_cache: false, timeout: nil)
      if ip && !IPFly.valid_ip?(ip)
        raise Error.new(%(IPFly: "#{ip}" is not a valid IPv4/IPv6 address.), code: 'INVALID_IP')
      end

      effective_include = include.nil? ? @include : include
      key = IPFly.cache_key(ip, effective_include)

      unless skip_cache
        cached = @cache.get(key)
        if cached
          log("cache hit #{key}")
          @on_cache_hit&.call(ip, cached)
          return cached
        end
      end

      is_leader = false
      @pending_lock.synchronize do
        if @pending[key]
          # Someone else is already fetching this key -- wait for them.
          @pending_cond.wait(@pending_lock) while @pending[key]
        else
          @pending[key] = true
          is_leader = true
        end
      end

      unless is_leader
        ok, payload = @pending_lock.synchronize { @pending_results[key] }
        return payload if ok

        raise payload
      end

      begin
        data = perform(ip, effective_include, key, timeout)
        @pending_lock.synchronize { @pending_results[key] = [true, data] }
        data
      rescue Error => e
        @pending_lock.synchronize { @pending_results[key] = [false, e] }
        raise
      ensure
        @pending_lock.synchronize do
          @pending.delete(key)
          @pending_results.delete(key)
          @pending_cond.broadcast
        end
      end
    end

    # Shorthand for #lookup(nil, **kwargs) -- geolocates the caller's own IP.
    def lookup_self(**kwargs)
      lookup(nil, **kwargs)
    end

    # Look up many IPs using a bounded pool of worker threads.
    # Never raises for an individual failure -- each item in the
    # returned array is a BatchResult, in the same order as +ips+.
    def batch_lookup(ips, concurrency: nil, **kwargs)
      return [] if ips.empty?

      pool_size = [concurrency || @concurrency, ips.size].min
      pool_size = 1 if pool_size < 1

      queue = Queue.new
      ips.each_with_index { |ip, i| queue << [i, ip] }
      results = Array.new(ips.size)
      results_lock = Mutex.new

      workers = Array.new(pool_size) do
        Thread.new do
          loop do
            index, ip = begin
              queue.pop(true)
            rescue ThreadError
              nil
            end
            break unless index

            begin
              data = lookup(ip, **kwargs)
              results_lock.synchronize { results[index] = BatchResult.new(ip, true, data, nil) }
            rescue Error => e
              results_lock.synchronize { results[index] = BatchResult.new(ip, false, nil, e) }
            end
          end
        end
      end
      workers.each(&:join)

      results
    end

    # Empty the response cache immediately.
    def clear_cache
      @cache.clear
    end

    # Returns { enabled:, size:, ttl:, max_size: } for debugging/monitoring.
    def cache_stats
      @cache.stats
    end

    private

    def log(msg)
      warn("[IPFly] #{msg}") if @debug
    end

    def perform(ip, include, key, timeout)
      @limiter.acquire
      begin
        data = request_with_retry(ip, include, timeout, 0)
      rescue Error => e
        @on_error&.call(ip, e)
        raise
      end
      @cache.set(key, data)
      @on_response&.call(ip, data, false)
      data
    end

    def request_with_retry(ip, include, timeout, attempt)
      do_request(ip, include, timeout)
    rescue Error => e
      retriable = e.code == 'NETWORK_ERROR' || e.code == 'TIMEOUT' || (e.status && e.status >= 500)
      if retriable && attempt < @retries
        delay = IPFly.jittered_backoff(attempt, @retry_delay)
        log("retrying #{ip.inspect} attempt #{attempt + 1} after #{delay.round(2)}s")
        sleep delay
        request_with_retry(ip, include, timeout, attempt + 1)
      else
        raise
      end
    end

    def build_uri(ip, include)
      params = { token: @token }
      params[:ip] = ip if ip
      params[:include] = include if include
      uri = URI.parse(@base_url)
      uri.query = URI.encode_www_form(params)
      uri
    end

    def do_request(ip, include, timeout)
      uri = build_uri(ip, include)
      log("request #{uri.to_s.sub(@token, '***')}")
      @on_request&.call(ip, uri.to_s)

      effective_timeout = timeout || @timeout

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == 'https')
      http.open_timeout = effective_timeout
      http.read_timeout = effective_timeout

      request = Net::HTTP::Get.new(uri)
      request['Accept'] = 'application/json'

      begin
        response = http.request(request)
      rescue Timeout::Error, Net::OpenTimeout, Net::ReadTimeout => e
        raise Error.new('IPFly: request timed out.', code: 'TIMEOUT', cause: e)
      rescue StandardError => e
        raise Error.new("IPFly: network error -- #{e.message}", code: 'NETWORK_ERROR', cause: e)
      end

      status = response.code.to_i

      begin
        body = JSON.parse(response.body || '')
      rescue JSON::ParserError => e
        raise Error.new('IPFly: response was not valid JSON.', status: status, code: 'BAD_RESPONSE', cause: e)
      end

      if status >= 400
        err_field = body.is_a?(Hash) ? body['error'] : nil
        message = nil
        code = nil
        if err_field.is_a?(String)
          message = err_field
        elsif err_field.is_a?(Hash)
          message = err_field['message']
          code = err_field['code']
        end
        message ||= (body.is_a?(Hash) && body['message']) || "IPFly request failed with status #{status}"
        code ||= (body.is_a?(Hash) && body['code']) || 'HTTP_ERROR'
        raise Error.new(message, status: status, code: code, cause: body)
      end

      body
    end
  end
end

# ---------------------------------------------------------------------
# Minimal CLI: ruby ipfly_sdk.rb 8.8.8.8
# ---------------------------------------------------------------------
if __FILE__ == $PROGRAM_NAME
  token = ENV['IPFLY_TOKEN']
  ip = ARGV[0]
  include_param = ARGV[1] == '--include' ? ARGV[2] : nil

  unless token
    warn 'Error: set IPFLY_TOKEN, e.g. IPFLY_TOKEN=xxx ruby ipfly_sdk.rb 8.8.8.8'
    exit 1
  end

  client = IPFly::Client.new(token)
  begin
    data = client.lookup(ip, include: include_param)
    puts JSON.pretty_generate(data)
  rescue IPFly::Error => e
    warn "Error [#{e.code}]: #{e.message}"
    exit 1
  end
end
