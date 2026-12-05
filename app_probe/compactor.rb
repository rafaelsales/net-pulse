# frozen_string_literal: true

require_relative '../lib/downtime'

# Rolls raw pings older than RAW_DAYS into downtimes + daily_stats, then deletes them.
class Compactor
  RAW_DAYS = 7
  INSERT_COLUMNS = %w[
    kind started_at ended_at duration_s maintenance router_state
  ].concat(Downtime::WEATHER_COLUMNS).freeze

  def initialize(db)
    @db = db
    @db.results_as_hash = true
  end

  def cutoff
    today = Downtime.local_date(Time.now)
    Downtime.local_midnight(today) - (RAW_DAYS * 86_400)
  end

  def run
    days = 0
    while (date = next_day_to_compact)
      @db.transaction { compact_day(date) }
      days += 1
    end
    reclaim_space if days.positive?
    days
  end

  private

  def next_day_to_compact
    first = @db.get_first_value('SELECT MIN(datetime) FROM pings')
    return unless first

    first_time = Downtime.parse_utc(first)
    return unless first_time < cutoff

    Downtime.local_date(first_time)
  end

  def compact_day(date)
    day_start = Downtime.local_midnight(date)
    day_end = day_start + 86_400
    rows = fetch_rows(day_start, day_end + 86_400)
    day_rows = rows.select { |r| r['datetime'] < Downtime.format_utc(day_end) }

    # A Pi gap that starts right at midnight is only visible from the previous day's last row.
    detected = Downtime.detect(rows).select { |d| d['started_at'] <= day_end + Downtime::PING_INTERVAL_S }
    Downtime.reject_known(detected, known_downtimes(day_start - 86_400)).each { |d| insert_downtime(d) }

    insert_daily_stats(date, day_rows, day_start, day_end)
    @db.execute('DELETE FROM pings WHERE datetime < ?', [Downtime.format_utc(day_end)])
  end

  def fetch_rows(from, to)
    @db.execute(<<-SQL, [Downtime.format_utc(from), Downtime.format_utc(to)])
      SELECT datetime, success, dns_latency, starlink_reachable, boot_id, router_bootcount, router_boot_reason, json(router_state) AS router_state,
             #{Downtime::WEATHER_COLUMNS.join(', ')}
      FROM pings WHERE datetime >= ? AND datetime < ? ORDER BY datetime
    SQL
  end

  def known_downtimes(since)
    @db.execute('SELECT started_at, ended_at FROM downtimes WHERE ended_at >= ?', [Downtime.format_utc(since)]).map do |r|
      { 'started_at' => Downtime.parse_utc(r['started_at']), 'ended_at' => Downtime.parse_utc(r['ended_at']) }
    end
  end

  def insert_downtime(downtime)
    values = INSERT_COLUMNS.map do |c|
      v = downtime[c]
      v.is_a?(Time) ? Downtime.format_utc(v) : v
    end
    placeholders = INSERT_COLUMNS.map { |c| c == 'router_state' ? 'JSONB(?)' : '?' }.join(', ')
    @db.execute("INSERT INTO downtimes (#{INSERT_COLUMNS.join(', ')}) VALUES (#{placeholders})", values)
  end

  def insert_daily_stats(date, rows, day_start, day_end)
    latencies = rows.filter_map { |r| r['dns_latency'] if r['success'] == 1 }.sort
    downtime = downtime_seconds(day_start, day_end)

    @db.execute(<<-SQL, [
      INSERT OR REPLACE INTO daily_stats
        (date, ping_count, failed_count, latency_min, latency_avg, latency_p90, latency_max,
         internet_downtime_s, power_downtime_s)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    SQL
      date, rows.size, rows.count { |r| r['success'] == 0 },
      latencies.first, latencies.empty? ? nil : (latencies.sum.to_f / latencies.size).round(1),
      percentile(latencies, 0.9), latencies.last,
      downtime.fetch('internet', 0), downtime.fetch('power', 0)
    ])
  end

  def downtime_seconds(day_start, day_end)
    @db.execute(<<-SQL, [Downtime.format_utc(day_start), Downtime.format_utc(day_end)]).to_h { |r| [r['kind'], r['total']] }
      SELECT kind, SUM(duration_s) AS total FROM downtimes
      WHERE maintenance = 0 AND started_at >= ? AND started_at < ?
      GROUP BY kind
    SQL
  end

  def percentile(sorted, pct)
    return if sorted.empty?

    sorted[((sorted.size - 1) * pct).round]
  end

  def reclaim_space
    if @db.get_first_value('PRAGMA auto_vacuum').zero?
      @db.execute('PRAGMA auto_vacuum = INCREMENTAL')
      @db.execute('VACUUM')
    else
      @db.execute('PRAGMA incremental_vacuum')
    end
  end
end
