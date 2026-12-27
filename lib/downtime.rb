# frozen_string_literal: true

module Downtime
  # Brazil has no DST, so a fixed offset is enough and avoids a tzinfo dependency.
  UTC_OFFSET = ENV.fetch('UTC_OFFSET', '-03:00')
  PING_INTERVAL_S = 60
  POWER_GAP_S = 120
  # Daily Starlink reboots and short overnight blips aren't counted as outages.
  MAINTENANCE_HOURS = { 'internet' => (0...6), 'power' => (2...4) }.freeze
  MAINTENANCE_MAX_S = { 'internet' => 600, 'power' => 599 }.freeze
  STARLINK_IP = '192.168.100.1'
  # Starlink rebooting on an unstable phase looks like internet; boots take up to 30 min.
  STARLINK_BOOT_MAX_S = 1800
  POWER_CHAIN_GAP_S = 600
  ROUTER_SETTLE_S = 180
  ROUTER_GIVE_UP_S = 600
  WEATHER_COLUMNS = %w[
    weather_temperature_celsius weather_humidity_percentage weather_precipitation_mm
    weather_wind_speed_kmh weather_cloud_cover_percentage
  ].freeze

  module_function

  def parse_utc(str)
    y, mo, d, h, mi, s = str.scan(/\d+/).map(&:to_i)
    Time.utc(y, mo, d, h, mi, s)
  end

  def format_utc(time)
    time.utc.strftime('%Y-%m-%d %H:%M:%S')
  end

  def local(time)
    Time.at(time.to_i, in: UTC_OFFSET)
  end

  def local_date(time)
    local(time).strftime('%Y-%m-%d')
  end

  def local_midnight(date_str)
    Time.new(*date_str.split('-').map(&:to_i), 0, 0, 0, UTC_OFFSET).utc
  end

  def maintenance?(kind, started_at, ended_at)
    return false unless MAINTENANCE_HOURS.fetch(kind).cover?(local(started_at).hour)

    (ended_at - started_at) <= MAINTENANCE_MAX_S.fetch(kind)
  end

  # A gap is a power cut only if the Pi rebooted; otherwise the probe was just late.
  # Rows from before boot_id was recorded can't tell, so they still count.
  def rebooted?(before, after)
    before['boot_id'].nil? || after['boot_id'].nil? || before['boot_id'] != after['boot_id']
  end

  def failure_kind(row)
    row['starlink_reachable'] == 0 ? 'power' : 'internet'
  end

  # rows: ping hashes ordered by datetime ASC. Returns downtime hashes with Time spans.
  def detect(rows)
    downtimes = []
    open = nil
    prev = nil

    close = lambda do |ended_at|
      next unless open

      downtimes << finalize(open, ended_at)
      open = nil
    end

    rows.each do |row|
      t = parse_utc(row['datetime'])

      if prev
        prev_t = parse_utc(prev['datetime'])
        if t - prev_t > POWER_GAP_S && rebooted?(prev, row)
          close.call(prev_t + PING_INTERVAL_S)
          downtimes << finalize({ kind: 'power', cause: 'pi_rebooted', started_at: prev_t + PING_INTERVAL_S, rows: [], before: prev, after: row }, t)
        end
      end

      if row['success'] == 0
        kind = failure_kind(row)
        close.call(t) if open && open[:kind] != kind
        open ||= { kind:, started_at: t, rows: [], before: prev }
        open[:rows] << row
      else
        open[:after] = row if open
        close.call(t)
      end

      prev = row
    end

    close.call(parse_utc(prev['datetime']) + PING_INTERVAL_S) if open
    downtimes
  end

  def starlink_rebooted?(span)
    before = span[:before]&.[]('router_bootcount')
    after = span[:after]&.[]('router_bootcount')
    return false if before.nil? || after.nil? || before == after

    span[:after]['router_boot_reason'] != 'SOFTWARE_UPDATE'
  end

  def finalize(span, ended_at)
    if span[:kind] == 'internet' && starlink_rebooted?(span) &&
       ended_at - span[:started_at] <= STARLINK_BOOT_MAX_S &&
       !maintenance?('internet', span[:started_at], ended_at)
      span = span.merge(kind: 'power', cause: 'starlink_rebooted')
    end
    weather_row = [span[:before], span[:after]].compact.find { |r| r['weather_temperature_celsius'] } || {}
    {
      'kind' => span[:kind],
      'cause' => span[:cause] || (span[:kind] == 'power' ? 'dish_unreachable' : nil),
      'started_at' => span[:started_at],
      'ended_at' => ended_at,
      'duration_s' => (ended_at - span[:started_at]).to_i,
      'maintenance' => maintenance?(span[:kind], span[:started_at], ended_at) ? 1 : 0,
      'router_state' => span[:rows].map { |r| r['router_state'] }.compact.first,
      **WEATHER_COLUMNS.to_h { |c| [c, weather_row[c]] }
    }
  end

  OUTAGE_RANK = { 'maintenance' => 1, 'power' => 2, 'internet' => 3 }.freeze

  # 5-min (step) buckets ending at now: [start, status, avg_ms, max_ms]. Any outage wins over latency.
  def buckets(rows, downtimes, now:, count: 288, step: 300)
    ping_at = rows.to_h { |r| [parse_utc(r['datetime']).to_i / 60, r] }
    downtime_at = {}
    downtimes.each do |d|
      (d['started_at'].to_i / 60...(d['ended_at'].to_i + 59) / 60).each { |m| downtime_at[m] = d }
    end

    last = now.to_i / step * step
    (0...count).map do |i|
      start = last - ((count - 1 - i) * step)
      latencies = []
      worst = nil
      (start / 60...(start + step) / 60).each do |m|
        status = minute_status(ping_at[m], downtime_at[m])
        next unless status

        if status.is_a?(Integer) then latencies << status
        elsif !worst || OUTAGE_RANK[status] > OUTAGE_RANK[worst] then worst = status
        end
      end
      status = worst || (latencies.any? ? 'ok' : nil)
      [start, status, latencies.any? ? (latencies.sum.to_f / latencies.size).round : nil, latencies.max]
    end
  end

  def minute_status(ping, downtime)
    return ping['dns_latency'].to_i if ping && ping['success'] == 1
    return 'maintenance' if downtime && downtime['maintenance'] == 1
    return downtime['kind'] if downtime

    ping && failure_kind(ping)
  end

  # Returns downtimes sorted, with internet outages chained to a power outage turned into power.
  def attribute_to_power(downtimes)
    sorted = downtimes.sort_by { |d| d['started_at'] }
    linked = sorted.select { |d| d['kind'] == 'power' }
    candidates = sorted.select do |d|
      d['kind'] == 'internet' && d['maintenance'] == 0 && d['ended_at'] - d['started_at'] <= STARLINK_BOOT_MAX_S
    end
    loop do
      added = candidates.select { |c| linked.any? { |p| gap_s(c, p) <= POWER_CHAIN_GAP_S } }
      break if added.empty?

      linked.concat(added)
      candidates -= added
    end
    power = linked.to_h { |d| [d.object_id, true] }
    sorted.map { |d| d['kind'] == 'internet' && power[d.object_id] ? d.merge('kind' => 'power', 'cause' => 'chained') : d }
  end

  def gap_s(a, b)
    [a['started_at'] - b['ended_at'], b['started_at'] - a['ended_at'], 0].max
  end

  # What cut power, by phase, as { outages: [{ started_at:, ended_at:, cause: }], pending: }.
  # Unlike the dashboard it ignores the time of day: the router's own boot reason tells an
  # update from a power cut. pending: down now, or the router hasn't reported its boot yet.
  def power_outages(rows, now: Time.now.utc)
    pending = !rows.empty? && rows.last['success'] == 0
    outages = pi_reboots(rows)
    attribute_to_power(detect(rows)).each do |d|
      next if d['cause'] == 'pi_rebooted'

      cause = case router_boot(rows, d, now)
              when :pending then (pending = true) && nil
              when :power then 'starlink_rebooted'
              when :unknown then d['cause'] if d['kind'] == 'power' && d['maintenance'] == 0
              end
      outages << { started_at: d['started_at'].to_i, ended_at: d['ended_at'].to_i, cause: } if cause
    end
    { outages: outages.sort_by { |o| o[:started_at] }, pending: }
  end

  # Every Pi reboot, however short the gap in the pings.
  def pi_reboots(rows)
    rows.each_cons(2).filter_map do |a, b|
      next unless a['boot_id'] && b['boot_id'] && a['boot_id'] != b['boot_id']

      last, first = [a, b].map { |r| parse_utc(r['datetime']).to_i }
      { started_at: [last + PING_INTERVAL_S, first - 1].min, ended_at: first, cause: 'pi_rebooted' }
    end
  end

  # The probe may hold a bootcount up to 150 s old, so only trust one from ROUTER_SETTLE_S after the outage.
  def router_boot(rows, downtime, now)
    before = rows.reverse_each.find { |r| r['router_bootcount'] && parse_utc(r['datetime']) < downtime['started_at'] }
    after = rows.find { |r| r['router_bootcount'] && parse_utc(r['datetime']) >= downtime['ended_at'] + ROUTER_SETTLE_S }
    return now - downtime['ended_at'] < ROUTER_GIVE_UP_S ? :pending : :unknown unless after
    return :unknown unless before
    return :none if before['router_bootcount'] == after['router_bootcount']

    after['router_boot_reason'] == 'SOFTWARE_UPDATE' ? :update : :power
  end

  # Drops detected downtimes that start inside an already-known downtime.
  def reject_known(detected, known)
    detected.reject do |d|
      known.any? { |k| k['started_at'] <= d['started_at'] && d['started_at'] < k['ended_at'] }
    end
  end
end
