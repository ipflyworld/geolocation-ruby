require 'net/http'
require 'json'

uri = URI('https://ipfly.world/api')
uri.query = URI.encode_www_form(
  token: ENV.fetch('IPFLY_TOKEN'), bulk: true, format: 'array',
  fields: 'ip,country_code2', meta: true
)
request = Net::HTTP::Post.new(uri)
request['Content-Type'] = 'application/json'
request.body = JSON.generate(ips: ['8.8.8.8', '2001:4860:4860::8888'])
response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                          open_timeout: 5, read_timeout: 15) do |http|
  http.request(request)
end
abort "IPFly HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

JSON.parse(response.body).fetch('results').each do |row|
  code = row.key?('error') ? 'Lookup failed' : row.fetch('country_code2', 'Unknown')
  puts "#{row['ip']} #{code}"
end
