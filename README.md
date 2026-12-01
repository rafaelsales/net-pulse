# Probe

A daemon service that notifies on Twitter when your ISP is down.

### How we verify that the ISP is working?

We ping a few reliable public DNS (Cloudflare and Google Primary and Secondary)
every 30s - if all those public DNS services are unreachable, that means
your connection is down.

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
