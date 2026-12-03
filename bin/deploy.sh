#!/bin/bash
SERVICE="${1:-}"
ssh sentinel "cd /opt/net-pulse && git pull && bin/service_restart $SERVICE"
