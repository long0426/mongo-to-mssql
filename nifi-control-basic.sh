#!/bin/bash
# 用法：
#   ./nifi-control-basic.sh <nifi_url> <processor_id> <state> <username> <password>
# 範例：
#   ./nifi-control-basic.sh https://nifi.example.com:8443 2f1acae2-019a-1000-c29e-d35260d719d4 RUNNING admin myPassword

set -e

NIFI_URL="$1"
PROCESSOR_ID="$2"
STATE="$3"
USERNAME="$4"
PASSWORD="$5"

if [ -z "$NIFI_URL" ] || [ -z "$PROCESSOR_ID" ] || [ -z "$STATE" ] || [ -z "$USERNAME" ] || [ -z "$PASSWORD" ]; then
  echo "❌ 用法：$0 <nifi_url> <processor_id> <RUNNING|STOPPED> <username> <password>"
  exit 1
fi

# 取得 Access Token
echo "🔐 登入 NiFi..."
TOKEN=$(curl -sk -X POST "$NIFI_URL/nifi-api/access/token" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "username=$USERNAME&password=$PASSWORD")

if [ -z "$TOKEN" ]; then
  echo "❌ 登入失敗，請檢查帳密或 URL。"
  exit 1
fi

# 取得 Processor 目前 revision
echo "🔍 查詢 Processor 狀態..."
REVISION=$(curl -sk -H "Accept: application/json" \
  -H "Authorization: Bearer $TOKEN" \
  "$NIFI_URL/nifi-api/processors/$PROCESSOR_ID" | jq -r '.revision.version')

if [ "$REVISION" == "null" ] || [ -z "$REVISION" ]; then
  echo "❌ 無法取得 revision，請確認 Processor ID 是否正確。"
  exit 1
fi

# 執行啟動或停止
echo "⚙️  將 Processor 狀態改為 $STATE (revision=$REVISION)..."
curl -sk -X PUT "$NIFI_URL/nifi-api/processors/$PROCESSOR_ID/run-status" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $TOKEN" \
  -d "{
        \"revision\": {\"version\": $REVISION},
        \"state\": \"$STATE\"
      }" | jq '.'

echo "✅ 完成：Processor $PROCESSOR_ID 已設定為 $STATE"
