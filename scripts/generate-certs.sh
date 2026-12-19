#!/bin/bash
# generate-certs.sh
# Generates a local CA and a server certificate for Syslog over TLS.
#
# Usage:
#   sudo ./scripts/generate-certs.sh [SERVER_CN] [SERVER_IP]
#
# Example:
#   sudo ./scripts/generate-certs.sh syslog-relay.local 192.0.2.50
#
# Certificates are written to /etc/rsyslog.d/certs/ and are
# readable by the rsyslog runtime user (root:syslog 0640 for the key).

set -e

SERVER_CN="${1:-syslog-relay.local}"
SERVER_IP="${2:-10.10.200.227}"
CERT_DIR="/etc/rsyslog.d/certs"

echo "🔐 Generating TLS certificates in ${CERT_DIR}..."
mkdir -p "${CERT_DIR}"
cd "${CERT_DIR}"

# 1. CA private key and self-signed CA certificate (10 years)
echo "  → Creating CA..."
openssl genrsa -out ca-key.pem 4096
openssl req -x509 -new -nodes -key ca-key.pem -sha256 -days 3650 \
  -subj "/C=IR/ST=Tehran/L=Tehran/O=Syslog-Relay/CN=Syslog-Relay-CA" \
  -out ca.pem

# 2. Server private key and CSR
echo "  → Creating server key and CSR..."
openssl genrsa -out server-key.pem 4096
openssl req -new -key server-key.pem \
  -subj "/C=IR/ST=Tehran/L=Tehran/O=Syslog-Relay/CN=${SERVER_CN}" \
  -out server.csr

# 3. Subject Alternative Name extension
echo "  → Signing server certificate (SAN: DNS:${SERVER_CN}, IP:${SERVER_IP})..."
cat > server-ext.cnf <<EOF
subjectAltName = DNS:${SERVER_CN}, IP:${SERVER_IP}
EOF

openssl x509 -req -in server.csr -CA ca.pem -CAkey ca-key.pem \
  -CAcreateserial -out server-cert.pem -days 3650 -sha256 \
  -extfile server-ext.cnf

# 4. Permissions
echo "  → Setting permissions..."
chown -R root:syslog "${CERT_DIR}"
chmod 600 ca-key.pem server-key.pem
chmod 640 server-key.pem
chmod 644 ca.pem server-cert.pem

# 5. Cleanup temporary files
rm -f server.csr server-ext.cnf

# 6. Verify
echo "  → Verifying certificate chain..."
openssl verify -CAfile ca.pem server-cert.pem

echo "✅ Certificates generated in ${CERT_DIR}"
echo "   CA cert:     ${CERT_DIR}/ca.pem"
echo "   Server cert: ${CERT_DIR}/server-cert.pem"
echo "   Server key:  ${CERT_DIR}/server-key.pem (root:syslog 0640)"