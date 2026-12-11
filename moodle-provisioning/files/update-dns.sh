#!/bin/bash
# Point learn.basilicabio.org at this instance's public IP.
# Installed by bake.sh, enabled only by `moodle-restore.sh promote`.
set -euo pipefail
AWS=/snap/bin/aws
RECORD_NAME="learn.basilicabio.org"

TOKEN=$(curl -sf -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60")
md() { curl -sf -H "X-aws-ec2-metadata-token: $TOKEN" "http://169.254.169.254/latest/meta-data/$1"; }
REGION=$(md placement/region)
PUBLIC_IP=$(md public-ipv4)
ZONE_ID=$($AWS ssm get-parameter --region "$REGION" --name /moodle/route53-zone-id \
  --query Parameter.Value --output text)

$AWS route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "{
  \"Changes\": [{\"Action\": \"UPSERT\", \"ResourceRecordSet\": {
    \"Name\": \"$RECORD_NAME\", \"Type\": \"A\", \"TTL\": 60,
    \"ResourceRecords\": [{\"Value\": \"$PUBLIC_IP\"}]}}]
}"
