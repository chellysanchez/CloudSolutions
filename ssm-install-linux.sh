#!/bin/bash
set -e

################################################################################
# SentinelOne Linux Agent Install (Ubuntu Only)
# AWS SSM Run Command Compatible
################################################################################

AWS_REGION="eu-west-2"

API_ENDPOINT="/web/api/v2.1/update/agent/packages"
FILE_EXTENSION=".deb"
TMP_DIR="/tmp/s1-install"

mkdir -p "$TMP_DIR"

log() {
  echo "[S1-SSM] $1"
}

# ------------------------------------------------------------------------------
# Root check (SSM runs as root)
# ------------------------------------------------------------------------------
if [[ $(id -u) -ne 0 ]]; then
  log "ERROR: Script must be run as root"
  exit 1
fi

# ------------------------------------------------------------------------------
# Idempotency check
# ------------------------------------------------------------------------------
if [[ -x "/opt/sentinelone/bin/sentinelctl" ]]; then
  log "SentinelOne agent already installed. Skipping."
  exit 0
fi

# ------------------------------------------------------------------------------
# Install base dependencies
# ------------------------------------------------------------------------------
log "Installing base dependencies..."
apt-get update -y
apt-get install -y curl jq unzip ca-certificates

# ------------------------------------------------------------------------------
# Install AWS CLI v2 (apt-safe, snap-free)
# ------------------------------------------------------------------------------
if ! command -v aws >/dev/null 2>&1; then
  log "Installing AWS CLI v2..."

  if [[ "$(uname -m)" == "aarch64" ]]; then
    AWSCLI_URL="https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip"
  else
    AWSCLI_URL="https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip"
  fi

  curl -s "$AWSCLI_URL" -o /tmp/awscliv2.zip
  unzip -q /tmp/awscliv2.zip -d /tmp
  /tmp/aws/install \
    --bin-dir /usr/local/bin \
    --install-dir /usr/local/aws-cli \
    --update
fi

# ------------------------------------------------------------------------------
# Retrieve parameters from SSM Parameter Store
# ------------------------------------------------------------------------------
log "Retrieving SentinelOne parameters from SSM..."

S1_MGMT_URL=$(aws ssm get-parameters \
  --names S1_MGMT_URL \
  --with-decryption \
  --region "$AWS_REGION" \
  --query "Parameters[0].Value" \
  --output text)

API_TOKEN=$(aws ssm get-parameters \
  --names S1_API_KEY \
  --with-decryption \
  --region "$AWS_REGION" \
  --query "Parameters[0].Value" \
  --output text)

SITE_TOKEN=$(aws ssm get-parameters \
  --names S1_SITE_TOKEN \
  --with-decryption \
  --region "$AWS_REGION" \
  --query "Parameters[0].Value" \
  --output text)

VERSION_STATUS=$(aws ssm get-parameters \
  --names S1_VERSION_STATUS \
  --with-decryption \
  --region "$AWS_REGION" \
  --query "Parameters[0].Value" \
  --output text | tr '[:upper:]' '[:lower:]')

# ------------------------------------------------------------------------------
# Validate parameters
# ------------------------------------------------------------------------------
if [[ ${#SITE_TOKEN} -lt 90 || ${#API_TOKEN} -lt 80 ]]; then
  log "ERROR: Invalid SITE_TOKEN or API_TOKEN"
  exit 1
fi

if [[ "$VERSION_STATUS" != *"ga"* && "$VERSION_STATUS" != *"ea"* ]]; then
  log "ERROR: VERSION_STATUS must be GA or EA"
  exit 1
fi

# ------------------------------------------------------------------------------
# Detect architecture
# ------------------------------------------------------------------------------
if [[ "$(uname -m)" == "aarch64" ]]; then
  ARCH_FILTER="aarch64"
else
  ARCH_FILTER="x86_64"
fi

# ------------------------------------------------------------------------------
# Query SentinelOne API for latest agent
# ------------------------------------------------------------------------------
log "Querying SentinelOne API for $VERSION_STATUS agent..."

curl -s \
  -H "Accept: application/json" \
  -H "Authorization: ApiToken $API_TOKEN" \
  "$S1_MGMT_URL$API_ENDPOINT?fileExtension=$FILE_EXTENSION&platformTypes=linux&status=$VERSION_STATUS&limit=20&sortBy=version&sortOrder=desc" \
  > "$TMP_DIR/response.json"

if jq -e '.errors' "$TMP_DIR/response.json" >/dev/null; then
  log "ERROR: SentinelOne API authentication failed"
  exit 1
fi

AGENT_FILE=$(jq -r ".data[] | select(.fileName | contains(\"$ARCH_FILTER\")) | .fileName" "$TMP_DIR/response.json" | head -n1)
AGENT_URL=$(jq -r ".data[] | select(.fileName | contains(\"$ARCH_FILTER\")) | .link" "$TMP_DIR/response.json" | head -n1)

if [[ -z "$AGENT_FILE" || -z "$AGENT_URL" ]]; then
  log "ERROR: Unable to determine SentinelOne agent package"
  exit 1
fi

# ------------------------------------------------------------------------------
# Download and install agent
# ------------------------------------------------------------------------------
log "Downloading agent: $AGENT_FILE"
curl -s -H "Authorization: ApiToken $API_TOKEN" "$AGENT_URL" -o "$TMP_DIR/$AGENT_FILE"

log "Installing SentinelOne agent..."
dpkg -i "$TMP_DIR/$AGENT_FILE" || apt-get -f install -y

# ------------------------------------------------------------------------------
# Configure and start agent
# ------------------------------------------------------------------------------
log "Setting site token..."
/opt/sentinelone/bin/sentinelctl management token set "$SITE_TOKEN"

/opt/sentinelone/bin/sentinelctl control start

# ------------------------------------------------------------------------------
# Cleanup
# ------------------------------------------------------------------------------
rm -rf "$TMP_DIR" /tmp/awscliv2.zip /tmp/aws

log "SUCCESS: SentinelOne agent installed and running"
exit 0
