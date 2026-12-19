#!/bin/bash
# cleanup-empty-logs.sh
# Removes empty .log files older than 60 minutes under /var/log/remote

find /var/log/remote -type f -name "*.log" -size 0 -mmin +60 -delete