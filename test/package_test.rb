# frozen_string_literal: true

require 'ipfly'
require 'socket'
require 'timeout'

def check(ok, label)
  raise "Failed: #{label}" unless ok

  puts "PASS #{label}"
end

check(IPFly.valid_ip?('2001:db8::1') && !IPFly.valid_ip?('bad'), 'IP validation')
begin
  IPFly::Client.new('')
  raise 'Empty key accepted'
rescue IPFly::Error => e
  check(e.code == 'MISSING_TOKEN', 'missing token')
end

server = TCPServer.new('127.0.0.1', 0)
requests = []
worker = Thread.new do
  loop do
    conn = server.accept
    begin
      path = URI(conn.gets.split[1])
      while (line = conn.gets)
        break if line.strip.empty?
      end
      args = URI.decode_www_form(path.query).to_h
      requests << args
      status, body = case args['ip']
                     when '192.0.2.9' then ['429 Too Many Requests', '{"error":"Rate limit"}']
                     else ['200 OK', JSON.generate(ip: args['ip'], country_code2: 'US')]
                     end
      conn.write("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
    ensure
      conn.close
    end
  end
end

begin
  Timeout.timeout(12) do
    urls = []
    client = IPFly::Client.new('fixture+key', base_url: "http://127.0.0.1:#{server.addr[1]}/api",
                               on_request: ->(_ip, url) { urls << url })
    data = client.lookup('192.0.2.1')
    check(data['country_code2'] == 'US' && client.lookup('192.0.2.1') == data && requests.size == 1, 'cached lookup')
    check(requests.first['token'] == 'fixture+key' && urls.first.end_with?('?token=***&ip=192.0.2.1'), 'masked hook')
    results = client.batch_lookup(['2001:db8::1', 'bad', '192.0.2.9'])
    check(results[0].data['ip'] == '2001:db8::1' && results[1].error.code == 'INVALID_IP' &&
          results[2].error.status == 429 && requests.size == 3, 'ordered results and individual errors')

    # Hold a lookup until a second caller is waiting for that same request.
    %w[192.0.2.5 192.0.2.9].each do |ip|
      entered = Queue.new
      release = Queue.new
      shared = IPFly::Client.new('fixture', base_url: "http://127.0.0.1:#{server.addr[1]}/api",
                                 on_request: ->(*) { entered << true; release.pop })
      run = lambda do
        shared.lookup(ip)
      rescue IPFly::Error => e
        e.status
      end
      before = requests.size
      first = Thread.new(&run)
      entered.pop
      second = Thread.new(&run)
      Thread.pass until second.status == 'sleep'
      release << true
      expected = ip.end_with?('.9') ? 429 : { 'ip' => ip, 'country_code2' => 'US' }
      check(first.value == expected && second.value == expected && requests.size == before + 1, "shared result #{ip}")
    end
  end
ensure
  worker.kill.join
  server.close
end
