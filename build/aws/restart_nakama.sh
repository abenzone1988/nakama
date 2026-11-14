#!/usr/bin/env bash
# AWS EC2 生产环境重启脚本：只重启现有容器，不改镜像和配置。
# 用法：cd /opt/nakama && bash restart_nakama.sh

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      echo '用法: bash restart_nakama.sh'
      echo '  只重启现有 nakama 容器，不拉镜像、不改配置。'
      exit 0
      ;;
    *)
      # 本脚本不接受参数。历史上误传参数会导致直接重启，这里显式拒绝。
      echo "未知参数：$1（本脚本不需要参数，直接执行即可）" >&2
      exit 2
      ;;
  esac
done

compose config --quiet

# 记录重启前的重启次数，避免历史崩溃次数造成误判。
baseline=0
id=$(compose ps -q nakama 2>/dev/null | head -n1 || true)
if [[ -n "$id" ]]; then
  baseline=$(docker inspect --format '{{.RestartCount}}' "$id" 2>/dev/null || echo 0)
fi

echo "重启 nakama（RestartCount 基线=$baseline）……"
compose restart nakama

if wait_nakama "$baseline"; then
  compose logs --tail=100 nakama
  exit 0
fi

echo '重启后 Nakama 未能通过健康检查，请根据上面的日志排查（例如 local.yml 格式或端口冲突）。' >&2
echo '本次只重启容器，镜像和配置未改动；修正问题后可直接再次执行本脚本。' >&2
exit 1
