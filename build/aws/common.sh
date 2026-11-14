#!/usr/bin/env bash
# AWS EC2 生产环境公共函数（/opt/nakama）。
# 由 update_nakama.sh / restart_nakama.sh source，不单独执行。

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"
CONFIG_FILE="$SCRIPT_DIR/local.yml"

if [[ ! -f "$COMPOSE_FILE" ]]; then
  echo "缺少 compose 文件：$COMPOSE_FILE" >&2
  exit 1
fi
if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "缺少配置文件：$CONFIG_FILE（注意它不能是个目录）。" >&2
  echo "Docker 在挂载源文件缺失时会把挂载目标创建成目录，先修好再执行。" >&2
  exit 1
fi

# 固定 compose 项目目录，避免从其他目录执行时项目名/相对路径漂移。
compose() {
  docker compose -f "$COMPOSE_FILE" --project-directory "$SCRIPT_DIR" "$@"
}

# 等待 nakama 容器通过健康检查。
# 参数：$1 = 重启前的 RestartCount 基线（可选，默认 0）。
# 返回 0 表示健康；1 表示 unhealthy / 自动重启 / 超时，此时已打印状态与日志。
wait_nakama() {
  local baseline="${1:-0}"
  local i=0 status restarts
  # 健康检查 start_period 为 90 秒、interval 15 秒，这里给到 200 秒。
  while (( i < 40 )); do
    status=$(docker inspect -f '{{.State.Health.Status}}' nakama 2>/dev/null || echo none)
    restarts=$(docker inspect -f '{{.RestartCount}}' nakama 2>/dev/null || echo 0)
    case "$status" in
      healthy)
        echo
        echo "[OK] 容器健康检查通过（RestartCount=$restarts）"
        return 0
        ;;
      unhealthy)
        echo
        echo "[错误] 容器进入 unhealthy 状态，最近日志：" >&2
        compose ps >&2 || true
        compose logs --tail=200 nakama >&2 || true
        return 1
        ;;
    esac
    if [[ "$restarts" =~ ^[0-9]+$ ]] && (( restarts > baseline )); then
      echo
      echo "[错误] 容器发生自动重启（RestartCount $baseline -> $restarts），视为启动失败，最近日志：" >&2
      compose ps >&2 || true
      compose logs --tail=200 nakama >&2 || true
      return 1
    fi
    i=$((i + 1))
    printf '.'
    sleep 5
  done
  echo
  echo "[错误] 等待健康检查超时（200 秒），最近日志：" >&2
  compose ps >&2 || true
  compose logs --tail=200 nakama >&2 || true
  return 1
}
