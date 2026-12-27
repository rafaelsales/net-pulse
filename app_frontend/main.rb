#!/usr/bin/env ruby
# frozen_string_literal: true

require 'sinatra'
require 'sqlite3'
require 'json'
require 'time'
require_relative '../lib/downtime'

DATABASE_PATH = ENV.fetch('DATABASE_PATH', File.join(__dir__, '..', 'db', 'pings.db'))
DNS_IPS = ['1.1.1.1', '1.0.0.1', '8.8.8.8', '8.8.4.4', '200.160.2.3', '200.160.0.5'].freeze

configure do
  set :bind, '0.0.0.0'
  set :port, ENV.fetch('PORT', 4001).to_i
  set :environment, :production
  set :permitted_hosts, []
end

helpers do
  def db
    @db ||= SQLite3::Database.new(DATABASE_PATH, readonly: true).tap do |d|
      d.results_as_hash = true
      d.busy_timeout = 5000
    end
  end

  def fetch_pings
    db.execute(<<-SQL)
      SELECT datetime, success, dns_ip, dns_latency, starlink_reachable, boot_id, router_bootcount, router_boot_reason,
             #{Downtime::WEATHER_COLUMNS.join(', ')}
      FROM pings
      ORDER BY datetime
    SQL
  end

  def fetch_downtimes
    db.execute('SELECT * FROM downtimes ORDER BY started_at').map do |d|
      started_at = Downtime.parse_utc(d['started_at'])
      ended_at = Downtime.parse_utc(d['ended_at'])
      maintenance = Downtime.maintenance?(d['kind'], started_at, ended_at) ? 1 : 0
      d.merge('started_at' => started_at, 'ended_at' => ended_at, 'maintenance' => maintenance)
    end
  end

  def fetch_daily_stats
    db.execute('SELECT * FROM daily_stats ORDER BY date')
  end

  def downtime_json(d)
    [
      d['started_at'].to_i, d['ended_at'].to_i, d['kind'], d['maintenance'],
      d['weather_temperature_celsius'], d['weather_precipitation_mm']
    ]
  end

  def ping_json(ping)
    t = Downtime.parse_utc(ping['datetime']).to_i
    return [t, ping['starlink_reachable'] == 0 ? -2 : -1] if ping['success'] == 0

    [t, ping['dns_latency'].to_i, DNS_IPS.index(ping['dns_ip']) || ping['dns_ip']]
  end

  # Weather only changes every ~15 min, so send it once per change.
  def weather_json(pings)
    last = nil
    pings.filter_map do |ping|
      values = Downtime::WEATHER_COLUMNS.map { |c| ping[c] }
      next if values.first.nil?
      next if values == last

      last = values
      [Downtime.parse_utc(ping['datetime']).to_i, *values]
    end
  end

  def days_json(daily_stats, downtimes)
    by_day = downtimes.group_by { |d| Downtime.local_date(d['started_at']) }
    dates = (daily_stats.map { |s| s['date'] } + by_day.keys).uniq.sort
    stats = daily_stats.to_h { |s| [s['date'], s] }
    dates.map do |date|
      s = stats[date] || {}
      {
        date:, pings: s['ping_count'], failed: s['failed_count'],
        latency: [s['latency_min'], s['latency_avg'], s['latency_p90'], s['latency_max']],
        internet_s: s['internet_downtime_s'], power_s: s['power_downtime_s'],
        downtimes: (by_day[date] || []).map { |d| downtime_json(d) }
      }
    end
  end

  def last_downtime(downtimes, kind: nil, maintenance: 0)
    downtimes.reverse.find do |d|
      next false unless d['maintenance'] == maintenance
      next false if kind && d['kind'] != kind

      true
    end&.fetch('ended_at')
  end

  def time_ago(time)
    return 'Never' unless time

    seconds = Time.now.utc - time
    return 'just now' if seconds < 60

    minutes = (seconds / 60).to_i
    return "#{minutes}m ago" if minutes < 60

    hours = minutes / 60
    return "#{hours}h ago" if hours < 24

    "#{hours / 24}d ago"
  end

  def current_weather(pings)
    latest = pings.last
    return unless latest
    return unless latest['weather_temperature_celsius']

    parts = ["#{latest['weather_temperature_celsius'].round}°C"]
    parts << "#{latest['weather_humidity_percentage']}% humidity" if latest['weather_humidity_percentage']
    parts << "#{latest['weather_wind_speed_kmh'].round}km/h wind" if latest['weather_wind_speed_kmh']
    parts << "#{latest['weather_cloud_cover_percentage']}% clouds" if latest['weather_cloud_cover_percentage']
    parts << "#{latest['weather_precipitation_mm']}mm precipitation" if latest['weather_precipitation_mm']
    parts.join(' • ')
  end
end

# Polled by home-lab to announce power outages; only covers days whose raw pings are still kept.
get '/api/power_outages' do
  now = Time.now.utc
  pings = db.execute(<<-SQL, [Downtime.format_utc(now - (3 * 86_400))])
    SELECT datetime, success, starlink_reachable, boot_id, router_bootcount, router_boot_reason FROM pings WHERE datetime >= ? ORDER BY datetime
  SQL

  content_type :json
  cache_control :no_store
  {
    now: now.to_i,
    last_ping: pings.last && Downtime.parse_utc(pings.last['datetime']).to_i,
    up: pings.last && pings.last['success'] == 1,
    pi_reboots: Downtime.pi_reboots(pings),
    outages: Downtime.power_outages(pings)
  }.to_json
end

get '/api/recent' do
  now = Time.now.utc
  from = now - 86_400 - 300
  pings = db.execute(<<-SQL, [Downtime.format_utc(from)])
    SELECT datetime, success, dns_latency, starlink_reachable, boot_id, router_bootcount, router_boot_reason FROM pings WHERE datetime >= ? ORDER BY datetime
  SQL
  stored = fetch_downtimes.select { |d| d['ended_at'] > from }
  downtimes = Downtime.attribute_to_power(stored + Downtime.reject_known(Downtime.detect(pings), stored))
  latest = pings.last

  content_type :json
  cache_control :no_store
  {
    now: now.to_i, step: 300,
    last_ping: latest && Downtime.parse_utc(latest['datetime']).to_i,
    up: latest && latest['success'] == 1,
    latency_ms: latest && latest['success'] == 1 ? latest['dns_latency'].to_i : nil,
    buckets: Downtime.buckets(pings, downtimes, now:)
  }.to_json
end

get '/' do
  pings = fetch_pings
  stored = fetch_downtimes
  recent = Downtime.reject_known(Downtime.detect(pings), stored)
  all_downtimes = Downtime.attribute_to_power(stored + recent)
  raw_from = pings.first && Downtime.parse_utc(pings.first['datetime'])

  @data = {
    offset_s: Time.now.getlocal(Downtime::UTC_OFFSET).utc_offset,
    dns_ips: DNS_IPS,
    pings: pings.map { |p| ping_json(p) },
    weather: weather_json(pings),
    downtimes: all_downtimes.select { |d| raw_from && d['ended_at'] > raw_from }.map { |d| downtime_json(d) },
    days: days_json(fetch_daily_stats, stored.select { |d| raw_from.nil? || d['started_at'] < raw_from })
  }.to_json

  @last_power_outage = last_downtime(all_downtimes, kind: 'power')
  @last_connectivity_loss = last_downtime(all_downtimes, kind: 'internet')
  @last_maintenance = last_downtime(all_downtimes, maintenance: 1)
  @current_weather = current_weather(pings)

  erb :index
end
