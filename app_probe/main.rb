require 'time'
require 'pry'
require 'sqlite3'
require 'dotenv/load'
require 'net/http'
require 'json'
require_relative 'compactor'

DATABASE_PATH = ENV.fetch('DATABASE_PATH', File.join(__dir__, '..', 'db', 'pings.db'))

LATITUDE = ENV.fetch('LATITUDE', '-24.00').to_f
LONGITUDE = ENV.fetch('LONGITUDE', '-47.00').to_f
TIMEZONE = ENV.fetch('TIMEZONE', 'America/Sao_Paulo')

class PingTracker
  def initialize
    @db = SQLite3::Database.new(DATABASE_PATH)
    @db.busy_timeout = 5000  # Wait up to 5 seconds if database is locked
    @db.execute('PRAGMA journal_mode=WAL') # Enable WAL mode for better concurrent access
    @compactor = Compactor.new(SQLite3::Database.new(DATABASE_PATH).tap { |d| d.busy_timeout = 5000 })
  end

  def run_forever
    weather = Weather.new.tap(&:start)
    router = StarlinkRouter.new.tap(&:start)
    loop do
      tick = Time.at(Time.now.to_i / 60 * 60)
      compact
      unless recorded?(tick)
        ping = Internet.new.check
        current = weather.current
        record_ping(tick, ping, current, *router.boot)
        puts({ ping:, weather: current }.to_json)
      end

      # Sleep until second 00 of the minute after this tick, so a slow tick doesn't skip one.
      sleep [tick + 60 - Time.now, 0].max
    end
  end

  private

  def compact
    cutoff = @compactor.cutoff
    return if cutoff == @last_cutoff

    days = @compactor.run
    warn "Compacted #{days} day(s) of pings older than #{cutoff}" if days.positive?
    @last_cutoff = cutoff
  rescue => e
    warn "Compaction failed: #{e.class}: #{e.message}"
  end

  # A restart mid-minute would otherwise record that minute twice.
  def recorded?(tick)
    !@db.get_first_value('SELECT 1 FROM pings WHERE datetime = ?', [tick.utc.strftime('%Y-%m-%d %H:%M:%S')]).nil?
  end

  BOOT_ID_PATH = '/proc/sys/kernel/random/boot_id'

  def boot_id
    @boot_id ||= File.exist?(BOOT_ID_PATH) ? File.read(BOOT_ID_PATH).strip : nil
  end

  def record_ping(tick, ping, weather, router_bootcount, router_boot_reason)
    @db.execute(
      <<-SQL,
        INSERT INTO pings
          (datetime, success, dns_ip, dns_latency, router_state, starlink_reachable, boot_id, router_bootcount, router_boot_reason,
           weather_temperature_celsius, weather_humidity_percentage,
           weather_precipitation_mm, weather_wind_speed_kmh, weather_cloud_cover_percentage)
          VALUES (?, ?, ?, ?, JSONB(?), ?, ?, ?, ?, ?, ?, ?, ?, ?)
      SQL
      [
        tick.utc.strftime('%Y-%m-%d %H:%M:%S'),
        ping.fetch(:success) ? 1 : 0,
        ping.fetch(:dns_ip),
        ping.fetch(:dns_latency),
        ping.fetch(:router_state),
        ping.fetch(:starlink_reachable),
        boot_id,
        router_bootcount,
        router_boot_reason,
        weather.fetch(:temperature_celsius),
        weather.fetch(:humidity_percentage),
        weather.fetch(:precipitation_mm),
        weather.fetch(:wind_speed_kmh),
        weather.fetch(:cloud_cover_percentage)
      ]
    )
  end
end

class Internet
  PUBLIC_DNS = {
    '1.1.1.1' => 'Cloudflare Primary',
    '1.0.0.1' => 'Cloudflare Secondary',
    '8.8.8.8' => 'Google Primary',
    '8.8.4.4' => 'Google Secondary',
    '200.160.2.3' => 'NIC.br Primary',
    '200.160.0.5' => 'NIC.br Secondary',
  }
  TIMEOUT = 3
  ATTEMPTS = 1

  def check
    timestamp = Time.now.utc
    result = nil

    PUBLIC_DNS.keys.each do |dns_ip|
      result = ping(dns_ip)
      break if result.fetch(:success)
    end

    success = result.fetch(:success)
    if success
      return {
        timestamp:, success:, dns_ip: result.fetch(:ip), dns_latency: result.fetch(:latency),
        router_state: nil, starlink_reachable: nil
      }
    end

    starlink_reachable = ping(Downtime::STARLINK_IP, timeout: 1).fetch(:success)
    {
      timestamp:,
      success:,
      dns_ip: nil,
      dns_latency: nil,
      router_state: starlink_reachable ? fetch_router_state : nil,
      starlink_reachable: starlink_reachable ? 1 : 0,
    }
  end

  def fetch_router_state
    output = `grpcurl -plaintext -d '{"get_status":{}}' 192.168.100.1:9200 SpaceX.API.Device.Device/Handle 2>&1`
    data = JSON.parse(output)
    data['dishGetStatus']['deviceInfo']['id'] = '[REDACTED]' if data.dig('dishGetStatus', 'deviceInfo', 'id')
    JSON.generate(data)
  rescue => e
    warn "Failed to fetch the router state: #{e.message}"
    warn "Output: #{output}"
    nil
  end

  private

  def ping(ip, timeout: TIMEOUT)
    os_timeout = RbConfig::CONFIG['host_os'] =~ /linux/i ? timeout : timeout * 1000

    output = `ping -c #{ATTEMPTS} -W #{os_timeout} #{ip} 2>&1`
    success = !(output =~ /100(\.0)?% packet loss/)

    latency = nil

    if success
      # Extract latency from any line like: time=21.7 ms (works for both Linux and macOS)
      latency = output[/time=(\d+\.?\d*) ms/, 1]&.to_f&.round

      unless latency
        warn "ERROR: Could not parse ping latency from output:"
        warn output
        warn "\nNo known ping format matched. Exiting."
        exit 1
      end
    end

    { ip:, success:, latency: }
  end
end

# The Starlink router powers the dish, so its bootcount going up means Starlink lost power.
class StarlinkRouter
  ADDRESS = ENV.fetch('STARLINK_ROUTER', '192.168.1.1:9000')
  REFRESH_S = 60
  STALE_S = 150

  def start
    @mutex = Mutex.new
    @latest = nil
    Thread.new do
      loop do
        boot = fetch_boot
        @mutex.synchronize { @latest = [Time.now, boot] } if boot
        sleep REFRESH_S
      end
    end
  end

  # [bootcount, last boot reason], or [nil, nil] when stale.
  def boot
    at, boot = @mutex.synchronize { @latest }
    at && Time.now - at <= STALE_S ? boot : [nil, nil]
  end

  private

  def fetch_boot
    output = `grpcurl -plaintext -max-time 5 -d '{"get_status":{}}' #{ADDRESS} SpaceX.API.Device.Device/Handle 2>/dev/null`
    info = JSON.parse(output).dig('wifiGetStatus', 'deviceInfo')
    info && info['bootcount'] ? [info['bootcount'], info.dig('boot', 'lastReason')] : nil
  rescue JSON::ParserError
    nil
  end
end

class Weather
  API_URL = 'https://api.open-meteo.com/v1/forecast?' \
            "latitude=#{LATITUDE}&longitude=#{LONGITUDE}" \
            '&current=temperature_2m,relative_humidity_2m,precipitation,wind_speed_10m,cloud_cover' \
            "&timezone=#{TIMEZONE}&forecast_days=1"
  TIMEOUT = 2
  MAX_RETRIES = 2
  REFRESH_S = 60
  STALE_S = 600
  EMPTY = {
    temperature_celsius: nil, humidity_percentage: nil, precipitation_mm: nil,
    wind_speed_kmh: nil, cloud_cover_percentage: nil
  }.freeze

  # Refreshes in its own thread so a hung request never delays a ping.
  def start
    @mutex = Mutex.new
    @latest = nil
    Thread.new do
      loop do
        data = fetch
        @mutex.synchronize { @latest = [Time.now, data] } if data[:temperature_celsius]
        sleep REFRESH_S
      end
    end
  end

  def current
    at, data = @mutex.synchronize { @latest }
    at && Time.now - at <= STALE_S ? data : EMPTY
  end

  def fetch
    data =
      begin
        response = fetch_with_retry
        JSON.parse(response)
      rescue => e
        warn "Weather fetch failed after #{MAX_RETRIES + 1} attempts: #{e.message}"
        {}
      end

    {
      temperature_celsius: data.dig('current', 'temperature_2m'),
      humidity_percentage: data.dig('current', 'relative_humidity_2m'),
      precipitation_mm: data.dig('current', 'precipitation'),
      wind_speed_kmh: data.dig('current', 'wind_speed_10m'),
      cloud_cover_percentage: data.dig('current', 'cloud_cover')
    }
  end

  private

  def fetch_with_retry
    retries = 0
    uri = URI(API_URL)

    begin
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = TIMEOUT
      http.read_timeout = TIMEOUT

      request = Net::HTTP::Get.new(uri.request_uri)
      response = http.request(request)

      raise "HTTP #{response.code}: #{response.message}" unless response.is_a?(Net::HTTPSuccess)

      response.body
    rescue => e
      if retries < MAX_RETRIES
        retries += 1
        warn "Weather fetch attempt #{retries} failed: #{e.message}, retrying..."
        retry
      else
        raise
      end
    end
  end
end
