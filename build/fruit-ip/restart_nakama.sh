#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

compose config --quiet

# 记录重启前的重启次数，避免历史崩溃次数造成误判。
baseline=0
id=$(compose ps -q nakama 2>/dev/null | head -n1 || true)
if [[ -n "$id" ]]; then
  baseline=$(docker inspect --format '{{.RestartCount}}' "$id" 2>/dev/null || echo 0)
fi

compose restart nakama

if wait_nakama "$baseline"; then
  compose logs --tail=100 nakama
  exit 0
fi

echo '重启后 Nakama 未能通过健康检查，请根据上面的日志排查（例如 config.yml 格式或端口冲突）。' >&2
echo '本次只重启容器，镜像和配置未改动；修正问题后可直接再次执行本脚本。' >&2
exit 1
