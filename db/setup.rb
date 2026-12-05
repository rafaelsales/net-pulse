#!/usr/bin/env ruby
# frozen_string_literal: true

# Requires: gem install sqlite3 --user-install
require 'sqlite3'

DATABASE_DIR = File.expand_path(__dir__)
DATABASE_PATH = ENV.fetch('DATABASE_PATH', File.join(DATABASE_DIR, 'pings.db'))

db = SQLite3::Database.new(DATABASE_PATH)
db.busy_timeout = 5000

db.execute <<-SQL
  CREATE TABLE IF NOT EXISTS pings (
    id INTEGER PRIMARY KEY,
    datetime DATETIME NOT NULL,
    success INTEGER NOT NULL,
    dns_ip TEXT,
    dns_latency INTEGER,
    router_state BLOB,  -- Use jsonb() when inserting for binary JSON storage
    weather_temperature_celsius REAL,
    weather_humidity_percentage INTEGER,
    weather_precipitation_mm REAL,
    weather_wind_speed_kmh REAL,
    weather_cloud_cover_percentage INTEGER,
    starlink_reachable INTEGER,
    boot_id TEXT,
    router_bootcount INTEGER,
    router_boot_reason TEXT
  );
SQL

columns = db.execute('PRAGMA table_info(pings)').map { |c| c[1] }
db.execute('ALTER TABLE pings ADD COLUMN starlink_reachable INTEGER') unless columns.include?('starlink_reachable')
db.execute('ALTER TABLE pings ADD COLUMN boot_id TEXT') unless columns.include?('boot_id')
db.execute('ALTER TABLE pings ADD COLUMN router_bootcount INTEGER') unless columns.include?('router_bootcount')
db.execute('ALTER TABLE pings ADD COLUMN router_boot_reason TEXT') unless columns.include?('router_boot_reason')

db.execute 'CREATE INDEX IF NOT EXISTS idx_pings_datetime ON pings(datetime)'
db.execute 'DROP INDEX IF EXISTS idx_pings_success'

db.execute <<-SQL
  CREATE TABLE IF NOT EXISTS downtimes (
    id INTEGER PRIMARY KEY,
    kind TEXT NOT NULL,  -- 'internet' | 'power'
    started_at DATETIME NOT NULL,
    ended_at DATETIME NOT NULL,
    duration_s INTEGER NOT NULL,
    maintenance INTEGER NOT NULL DEFAULT 0,
    router_state BLOB,
    weather_temperature_celsius REAL,
    weather_humidity_percentage INTEGER,
    weather_precipitation_mm REAL,
    weather_wind_speed_kmh REAL,
    weather_cloud_cover_percentage INTEGER
  );
SQL
db.execute 'CREATE INDEX IF NOT EXISTS idx_downtimes_started_at ON downtimes(started_at)'

db.execute <<-SQL
  CREATE TABLE IF NOT EXISTS daily_stats (
    date TEXT PRIMARY KEY,  -- local date (UTC_OFFSET)
    ping_count INTEGER NOT NULL,
    failed_count INTEGER NOT NULL,
    latency_min INTEGER,
    latency_avg REAL,
    latency_p90 INTEGER,
    latency_max INTEGER,
    internet_downtime_s INTEGER NOT NULL,
    power_downtime_s INTEGER NOT NULL
  );
SQL

puts "Database setup complete: #{DATABASE_PATH}"
