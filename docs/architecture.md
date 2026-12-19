# Architecture Details

This document explains the data flow, design decisions, and key architectural choices behind Syslog Relay for Splunk.

## Data Flow

1. **Network Devices** send Syslog messages over **UDP 514 (plaintext)** or **TCP 6514 (TLS)**.
2. **Rsyslog** receives messages on either transport and routes them through the same `ruleset` (`remote`) to device-specific directories based on `$fromhost-ip`.
3. **Rsyslog** writes raw logs to `/var/log/remote/<device_type>/<IP>/<YYYY-MM-DD-HH>.log`.
4. **Logrotate** rotates logs based on size (`maxsize 50M`) and time (`hourly`), keeping 4 versions (`rotate 4`).
5. **Splunk UF** monitors `/var/log/remote/` recursively, reading `.log` and `.log.1` files (thanks to `whitelist`).
6. **Splunk UF** forwards logs to the **Splunk Indexer** (TCP 9997).

## TLS Ingestion

In addition to plaintext UDP 514, the relay listens for Syslog over TLS on **TCP 6514** using the OpenSSL network stream driver (`rsyslog-openssl`).

- **Certificate storage**: `/etc/rsyslog.d/certs/` contains `ca.pem`, `server-cert.pem`, and `server-key.pem`.
- **Key permissions**: `server-key.pem` must be readable by the rsyslog runtime user (e.g. `root:syslog 0640`), because Rsyslog drops privileges to `syslog` after startup.
- **AuthMode**: The default configuration uses `AuthMode="anon"`, meaning client certificates are not verified. Change to `"x509/certvalid"` if devices present client certificates signed by the same CA.
- **Shared ruleset**: TLS and UDP inputs both use `ruleset="remote"`, so device-specific routing and log file paths are identical for both transports.
- **Configuration ordering**: The `global(... defaultNetstreamDriver="ossl")` block must appear **after** the `imudp` input and **before** the TLS `imtcp` input. Placing it before `imudp` can cause the UDP input to inherit the TLS driver and stop processing UDP packets.

## Directory Structure on Disk

```
/var/log/remote/
├── fortigate/
│   └── 192.0.2.1/
│       ├── 2026-10-25-13.log        # Active log file
│       ├── 2026-10-25-13.log.1      # Most recent rotated file (uncompressed)
│       └── 2026-10-25-13.log.2.gz   # Older rotated file (compressed)
├── sophos/
│   ├── 192.0.2.10/
│   ├── 192.0.2.11/
│   └── 192.0.2.12/
├── cisco/
│   └── 198.51.100.1/
└── others/
    └── <unknown_device_ip>/
```

## Key Design Decisions

### Why Rulesets?

Using `ruleset` in Rsyslog prevents remote logs from being written to `/var/log/syslog` (the local system log). This is critical for two reasons:

1. **Security**: Local system logs should only contain events from the server itself. Mixing network device logs with local logs makes auditing difficult.
2. **Performance**: Writing high-volume firewall logs to `/var/log/syslog` can cause disk I/O bottlenecks and fill the root partition.

### Why `initCrcLength = 2048`?

Network devices often have identical headers in their logs (e.g., `device_name="..."` for Sophos, `devname="..."` for FortiGate). Splunk UF uses the first 256 bytes (by default) to calculate a CRC for file identification.

If multiple `.gz` files have identical headers, UF will think they are the same file and skip them. This leads to **missing logs** in Splunk.

Setting `initCrcLength = 2048` forces UF to read more data, ensuring unique CRCs for each file.

### Why `whitelist` instead of `blacklist`?

- **`whitelist = \.log$|\.log\.1$`** explicitly tells UF to only read `.log` and `.log.1` files.
- This prevents UF from reading `.gz` files (which would cause duplicate ingestion).
- It also ensures UF reads the latest rotated file (`.log.1`), which may still contain unread data.

Using `blacklist` is less safe because it allows any file that doesn't match the pattern to be read, which could lead to unexpected behavior.

### Why `delaycompress`?

`delaycompress` tells Logrotate to keep the most recent rotated file uncompressed (`.log.1`). This gives UF time to read it before it's compressed to `.gz`.

Without `delaycompress`, the file would be immediately compressed to `.gz`, and UF would never read it (since `.gz` files are excluded by `whitelist`).

### Why `maxsize 50M`?

Firewall logs can grow very quickly (e.g., 200+ MB per hour). Relying only on `hourly` rotation would create huge files that are slow for UF to read and may cause disk space issues.

Setting `maxsize 50M` ensures files are rotated as soon as they reach 50 MB, even before the hour is up. This keeps file sizes manageable and prevents disk exhaustion.

### Why `rotate 4`?

`rotate 4` keeps the last 4 rotated files. Since Logrotate runs every 5 minutes and files are rotated at 50 MB, 4 versions provide enough history for UF to catch up if it falls behind temporarily.

For high-volume environments, this can be reduced to `rotate 2` to save disk space.

### Why Cgroups Limits?

Universal Forwarder does not natively limit CPU or RAM usage. During log spikes or misconfigurations (e.g., debug mode), UF can consume all server resources and cause the entire system to become unresponsive.

Cgroups limits prevent this:

```ini
[Service]
CPUQuota=20%
MemoryMax=1G
```

This ensures UF never uses more than 20% of one CPU core and 1 GB of RAM, leaving resources for Rsyslog, Logrotate, and the OS itself.
```

---

## 2. `docs/tuning.md` (بازنویسی کامل)

```markdown
# Tuning Guide

This guide explains the key tuning parameters used in this project to handle high-volume log ingestion and ensure stable operation.

## Rsyslog

### High Volume Ingestion

```conf
module(load="imudp" threads="4" batchSize="256")
input(type="imudp" port="514" address="0.0.0.0" rcvbufSize="4m" ruleset="remote")
```

- **`threads`**: Increase if the CPU has multiple cores. More threads allow Rsyslog to process incoming UDP packets in parallel.
- **`batchSize`**: Increase for higher throughput. This is a memory trade-off: larger batches use more RAM but reduce processing overhead.
- **`rcvbufSize`**: Increase the UDP receive buffer to prevent packet drops during traffic spikes.

### TLS Ingestion (TCP 6514)

```conf
global(
    defaultNetstreamDriverCAFile="/etc/rsyslog.d/certs/ca.pem"
    defaultNetstreamDriverCertFile="/etc/rsyslog.d/certs/server-cert.pem"
    defaultNetstreamDriverKeyFile="/etc/rsyslog.d/certs/server-key.pem"
    defaultNetstreamDriver="ossl"
)

module(
    load="imtcp"
    StreamDriver.Name="ossl"
    StreamDriver.Mode="1"
    StreamDriver.AuthMode="anon"
)

input(type="imtcp" port="6514" ruleset="remote")
```

- **`defaultNetstreamDriver="ossl"`**: Uses the OpenSSL stream driver from the `rsyslog-openssl` package.
- **`StreamDriver.Mode="1"`**: Only TLS connections are accepted on port 6514; plaintext is rejected.
- **`AuthMode="anon"`**: Client certificates are not verified. Use `"x509/certvalid"` if devices present client certificates.
- **Shared ruleset**: The TLS input uses `ruleset="remote"`, so routing and file paths are the same as UDP.

> **Important**: `global(... defaultNetstreamDriver="ossl")` must appear **after** the `imudp` input and **before** the TLS `imtcp` input. Placing it before `imudp` can cause the UDP input to inherit the TLS driver and stop processing UDP packets.

### Kernel Tuning

```conf
net.core.rmem_max = 8388608
net.core.rmem_default = 8388608
net.core.netdev_max_backlog = 5000
```

- **`rmem_max` / `rmem_default`**: Set the maximum and default UDP receive buffer size to 8 MB. This is critical for high-volume Syslog.
- **`netdev_max_backlog`**: Increase the number of packets queued at the network device layer to handle bursts.

## Splunk Universal Forwarder

### Remove Throughput Limit

```ini
[thruput]
maxKBps = 0
```

By default, UF limits its throughput to **256 Kbps**. Setting `maxKBps = 0` removes this limit, allowing UF to use the full available bandwidth.

> ⚠️ **Warning**: Removing this limit can cause UF to consume significant CPU and network resources. Always pair this with Cgroups limits (see below).

### Enable Parallel Pipelines

```ini
[general]
parallelIngestionPipelines = 2
```

This allows UF to process multiple files in parallel. It is especially useful when you have a mix of large files (e.g., Firewall logs) and small files (e.g., Switch logs).

### Cgroups Limits

```ini
[Service]
CPUQuota=20%
MemoryMax=1G
```

This prevents UF from consuming all server resources during log spikes or misconfigurations (e.g., debug mode).

- **`CPUQuota=20%`**: UF can use at most 20% of one CPU core.
- **`MemoryMax=1G`**: UF can use at most 1 GB of RAM.

## Logrotate

### Remote Logs

```conf
/var/log/remote/*/*/*.log {
    hourly
    maxsize 50M
    rotate 4
    maxage 1
    compress
    delaycompress
    missingok
    notifempty
    create 0640 syslog adm
    sharedscripts
    postrotate
        /usr/lib/rsyslog/rsyslog-rotate
    endscript
}
```

- **`hourly`**: Rotate logs every hour.
- **`maxsize 50M`**: Rotate immediately if a file reaches 50 MB, even before the hour is up.
- **`rotate 4`**: Keep the last 4 rotated files.
- **`maxage 1`**: Delete rotated files older than 1 day.
- **`delaycompress`**: Keep the most recent rotated file uncompressed (`.log.1`) so UF can read it before it's compressed.
- **`sharedscripts`**: Run the `postrotate` script only once for all files.

### Local System Logs

```conf
/var/log/syslog
/var/log/mail.log
/var/log/kern.log
/var/log/auth.log
/var/log/user.log
/var/log/cron.log
{
    su root adm
    daily
    maxsize 100M
    rotate 7
    missingok
    notifempty
    compress
    delaycompress
    sharedscripts
    postrotate
        /usr/lib/rsyslog/rsyslog-rotate
    endscript
}
```

- **`su root adm`**: Required on Ubuntu 24.04 to avoid `insecure permissions` errors.
- **`daily` + `maxsize 100M`**: Rotate daily, or immediately if the file exceeds 100 MB.
- **`rotate 7`**: Keep the last 7 rotated files (one week of history).

## Cron Jobs

```cron
# Rotate remote logs every 5 minutes
*/5 * * * * /usr/sbin/logrotate /etc/logrotate.d/rsyslog-remote

# Cleanup old .gz and .log.1 files daily at 3 AM
0 3 * * * /usr/local/bin/cleanup-old-logs.sh
```

- **`*/5 * * * *`**: Run Logrotate every 5 minutes. This ensures files are rotated as soon as they reach `maxsize`.
- **`0 3 * * *`**: Run the cleanup script every day at 3 AM to remove old compressed files and keep disk usage stable.
```

---

## 3. `docs/tls-setup.md` (جدید)

```markdown
# TLS Setup Guide

This guide explains how to enable Syslog over TLS on the relay using the OpenSSL network stream driver (`rsyslog-openssl`).

## Overview

The relay listens on two ports:

- **UDP 514** — plaintext Syslog (always enabled).
- **TCP 6514** — Syslog over TLS (enabled by the configuration in `configs/rsyslog/rsyslog.conf`).

Both inputs share the same ruleset (`remote`), so logs from TLS devices are written to the same `/var/log/remote/<device_type>/<IP>/` paths as UDP devices.

## Prerequisites

- Ubuntu 24.04 (or similar with systemd).
- The `rsyslog-openssl` package installed:

```bash
sudo apt-get update
sudo apt-get install -y rsyslog-openssl
```

## Step 1: Generate Certificates

Run the helper script as root. By default it creates a local CA and a server certificate with `CN=syslog-relay.local` and `IP=192.0.2.10`.

```bash
sudo chmod +x scripts/generate-certs.sh
sudo ./scripts/generate-certs.sh syslog-relay.local 192.0.2.10
```

You can override the CN and IP:

```bash
sudo ./scripts/generate-certs.sh relay.example.com 192.0.2.50
```

The script writes the following files to `/etc/rsyslog.d/certs/`:

| File | Purpose | Permissions |
|------|---------|-------------|
| `ca.pem` | CA certificate (public) | `644` |
| `ca-key.pem` | CA private key | `600` |
| `server-cert.pem` | Server certificate (public) | `644` |
| `server-key.pem` | Server private key | `640` (`root:syslog`) |

> **Why `root:syslog 0640`?** Rsyslog drops privileges to the `syslog` user after startup. The private key must be readable by that user.

## Step 2: Verify the Configuration

```bash
sudo rsyslogd -N1
```

Then restart Rsyslog:

```bash
sudo systemctl restart rsyslog
```

Confirm that the TLS port is listening:

```bash
sudo ss -tlnp | grep 6514
```

You should see `rsyslogd` listening on `0.0.0.0:6514` and `[::]:6514`.

## Step 3: Test the TLS Connection

On the relay itself:

```bash
openssl s_client -connect 127.0.0.1:6514 -CAfile /etc/rsyslog.d/certs/ca.pem
```

A successful handshake prints:

```
Verify return code: 0 (ok)
```

To test from another host, copy `ca.pem` to that host first:

```bash
scp root@<relay-ip>:/etc/rsyslog.d/certs/ca.pem .
openssl s_client -connect <relay-ip>:6514 -CAfile ca.pem
```

## Step 4: Configure Network Devices

Configure your devices to send Syslog over TLS to `<relay-ip>:6514`.

- **FortiGate**: `config log syslogd setting` → set `server`, `port 6514`, `enc-algorithm high`, `certificate`.
- **Sophos**: Syslog over TLS may require a certificate import; check the device documentation.
- **Cisco IOS**: `logging host <relay-ip> transport tcp port 6514` plus `logging origin-id` / TLS profile as supported.

Devices that do not support TLS can continue sending plaintext to UDP 514.

## Authentication Mode

The default configuration uses:

```rsyslog
StreamDriver.AuthMode="anon"
```

This means the server does **not** verify client certificates. If your devices present client certificates signed by the same CA, change it to:

```rsyslog
StreamDriver.AuthMode="x509/certvalid"
```

Then restart Rsyslog. Devices without a valid client certificate will be rejected.

## Troubleshooting

### `Connection refused` on port 6514

- The `rsyslog-openssl` package may not be installed.
- Check `journalctl -u rsyslog -n 50` for errors such as `could not load module 'lmnsd_ossl'`.
- Ensure `rsyslog.conf` contains the `global(...)` block **after** the `imudp` input and **before** the TLS `imtcp` input.

### `Permission denied` reading `server-key.pem`

- The key must be readable by the `syslog` user:

```bash
sudo chown root:syslog /etc/rsyslog.d/certs/server-key.pem
sudo chmod 640 /etc/rsyslog.d/certs/server-key.pem
```

### TLS handshake errors

- With `rsyslog-openssl`, errors are reported by OpenSSL. Check `journalctl -u rsyslog`.
- Verify the certificate chain:

```bash
openssl verify -CAfile /etc/rsyslog.d/certs/ca.pem /etc/rsyslog.d/certs/server-cert.pem
```

### UDP 514 stops working after enabling TLS

- Ensure the `global(... defaultNetstreamDriver="ossl")` block appears **after** the `imudp` input.
- Confirm the UDP input has `address="0.0.0.0"` explicitly set.