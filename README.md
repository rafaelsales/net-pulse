# Probe

A daemon service that notifies on Twitter when your ISP is down.

### How we verify that the ISP is working?

We ping a few reliable public DNS (Cloudflare, Google and NIC.br) every
minute - if all of them are unreachable, the connection is down. We then ping
the Starlink dish (192.168.100.1): if it answers it's an internet outage,
otherwise it's a power outage. Internet outages of up to 30 min within 10 min of a power outage (chained), or
during which the Starlink router rebooted for anything but a software update
(its bootcount and last boot reason, polled every minute),
also count as power: Starlink is on another phase and reboots while the Pi
stays up. Gaps in the data count as power outages only
when the Pi rebooted in between (each ping stores the kernel's `boot_id`); a
gap without a reboot is the probe running late, not an outage. Maintenance (not counted as outages): internet
outages of up to 10min starting 00:00-06:00, and power outages under 10min
starting 02:00-04:00 (UTC_OFFSET, default -03:00).

`/api/power_outages` lists the power cuts of the last 3 days by what gave each
away: `pi_rebooted` (the Pi's phase, or a manual reboot) or `starlink_rebooted`
(Starlink's phase; a reboot for a software update never counts, whatever the
hour). `dish_unreachable` and `chained` are fallbacks for when the router's
bootcount is unknown. home-lab polls it to announce them on WhatsApp
(`power_outage_notify` role in computer-setup).

### Data retention

Raw per-minute pings are kept for 7 days. Older days are compacted by the
probe into `downtimes` (each outage, with weather) and `daily_stats` (latency
min/avg/p90/max per day). Run `ruby db/setup.rb` after pulling schema changes.

The DB is snapshotted daily on the Pi and pulled to home-lab (`sqlite_backup`
roles in computer-setup; restore steps in its `hosts/sentinel/README.md`).

## Recommended Setup

I use this app on Raspberry Pi 3 - even though it has Wi-Fi, I prefer to
use the ethernet port into my main ISP router to make sure that the app
isn't affected by a spotty WiFi connection.

## How to setup

My Pi is provisioned by an Ansible role in my (private) machine-setup repo: it
installs the gems, writes `app_probe/.env`, installs `grpcurl`, the
`probe`/`frontend` systemd units and an haproxy on :80. To set it up by hand:

1. `sudo apt-get install ruby ruby-dev bundler build-essential sqlite3`
1. Clone the repo and run `bundle install` in `app_probe/` and `app_frontend/`
1. Copy `app_probe/.env.sample` to `app_probe/.env` and set your coordinates
1. Run `bin/probe` and `bin/frontend` (or wrap them in systemd units)

Deploy code changes with `bin/deploy.sh` (git pull + restart on the Pi).

### Logging

You can use `journalctl -u probe.service` to open the log.
