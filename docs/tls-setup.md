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

> **Why `rsyslog-openssl`?** The project uses the OpenSSL network stream driver (`ossl`). If you prefer GnuTLS, install `rsyslog-gnutls` and replace `ossl` with `gtls` in `rsyslog.conf`. The rest of this guide assumes `ossl`.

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

Also confirm that UDP 514 is still listening:

```bash
sudo ss -ulnp | grep 514
```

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

## Firewall

Open TCP 6514 for the sources that need TLS:

```bash
sudo ufw allow 6514/tcp
sudo ufw reload
```

To restrict to specific sources (recommended):

```bash
sudo ufw allow from 192.0.2.0/24 to any port 6514 proto tcp
```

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

### `GnuTLS error -110` in logs

If you see GnuTLS-style errors, check which driver is actually active in `rsyslog.conf`. This project uses `ossl`, so TLS errors should be reported by OpenSSL. A `-110` error often means the client closed the connection without a clean TLS shutdown (e.g., during manual testing with `openssl s_client`).