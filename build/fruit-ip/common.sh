#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
compose() { docker compose --project-directory "$SCRIPT_DIR" --env-file "$SCRIPT_DIR/.env" -f "$SCRIPT_DIR/docker-compose.yml" "$@"; }
[[ -f .env ]] || { echo '请先运行 bash prepare.sh 并填写 .env。' >&2; exit 1; }
docker compose version >/dev/null
# Prevent concurrent init, restart, update and certificate renewal operations.
exec 9>"$SCRIPT_DIR/.deploy.lock"
flock -n 9 || { echo '另一个部署或续期操作正在进行。' >&2; exit 1; }

# 打印容器状态和最近的日志，启动失败时调用。
show_logs() {
  echo '--- 容器状态 ---' >&2
  compose ps >&2 || true
  echo '--- Nakama 最近 200 行日志 ---' >&2
  compose logs --tail=200 --timestamps nakama >&2 || true
}

# 等待 Nakama 健康检查。容器退出、反复重启或检查变为 unhealthy 时立即失败并打印日志，
# 不再干等到超时。可选参数是重启前的 RestartCount 基线，用于区分历史重启。
wait_nakama() {
  local baseline=${1:-0} deadline=$((SECONDS + ${HEALTH_TIMEOUT_SEC:-240}))
  local id status health restarts missing=0
  while (( SECONDS < deadline )); do
    id=$(compose ps -q -a nakama 2>/dev/null | head -n1 || true)
    if [[ -z "$id" ]]; then
      # up -d 之后容器可能有短暂的创建窗口，最多容忍约 15 秒。
      if (( missing >= 5 )); then
        echo 'Nakama 容器未创建，启动失败。' >&2
        show_logs
        return 1
      fi
      missing=$((missing + 1))
      sleep 3
      continue
    fi
    status=$(docker inspect --format '{{.State.Status}}' "$id" 2>/dev/null || echo unknown)
    case "$status" in
      exited|dead|restarting|paused)
        echo "Nakama 容器状态为 $status，进程未能保持运行，判定启动失败。" >&2
        show_logs
        return 1
        ;;
    esac
    restarts=$(docker inspect --format '{{.RestartCount}}' "$id" 2>/dev/null || echo 0)
    if [[ "$restarts" =~ ^[0-9]+$ ]] && (( restarts > baseline )); then
      echo "Nakama 已异常退出并重启 $restarts 次，判定启动失败。" >&2
      show_logs
      return 1
    fi
    health=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id" 2>/dev/null || echo none)
    case "$health" in
      healthy)
        echo 'Nakama 健康检查通过。'
        return 0
        ;;
      unhealthy)
        echo 'Nakama 健康检查失败（unhealthy），判定启动失败。' >&2
        show_logs
        return 1
        ;;
    esac
    sleep 3
  done
  echo "等待 Nakama 健康检查超时（${HEALTH_TIMEOUT_SEC:-240} 秒）。" >&2
  show_logs
  return 1
}
