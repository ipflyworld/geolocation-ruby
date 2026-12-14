require_relative '../ipfly_sdk'

client = IPFly::Client.new(ENV.fetch('IPFLY_TOKEN'))
begin
  data = client.lookup(ARGV.first || '8.8.8.8')
  puts data.dig('time_zone', 'name') || 'UTC'
rescue IPFly::Error => e
  abort "IPFly lookup failed (#{e.status || e.code})"
end
