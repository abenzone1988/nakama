#!/usr/bin/env bash
# 用法：bash update_nakama.sh [--backup]
#   默认只备份 config.yml，不备份数据库：数据量大时 pg_dump 会非常耗时。
#   --backup 时才在更新前做数据库备份。
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

WITH_DB_BACKUP=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --backup|--with-db-backup) WITH_DB_BACKUP=true ;;
    -h|--help)
      echo '用法: bash update_nakama.sh [--backup]'
      echo '  --backup  更新前备份数据库（pg_dump 自定义格式）。数据量大时耗时很长，默认跳过。'
      exit 0
      ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

BACKUP_DIR=/data/fruit-ip/backups
STAMP=$(date +%Y%m%d-%H%M%S)
CONFIG_FILE="$SCRIPT_DIR/config.yml"
CONFIG_BACKUP="$BACKUP_DIR/config-$STAMP.yml"

human_size() {
  awk -v b="${1:-0}" 'BEGIN{split("B KB MB GB TB",u);i=1;while(b>=1024&&i<5){b/=1024;i++}printf "%.1f%s",b,u[i]}'
}

# 用更新前的镜像和上一次的配置重建容器，并等待健康检查。
rollback() {
  echo '开始回退到更新前的镜像……' >&2
  if [[ -n "$PREV_CONFIG" ]]; then
    cp -p "$PREV_CONFIG" "$CONFIG_FILE"
    echo "已恢复上一次的配置：$PREV_CONFIG（本次配置仍保留在 $CONFIG_BACKUP）" >&2
  else
    echo "没有更早的配置备份，继续使用当前配置 $CONFIG_FILE。" >&2
  fi
  compose stop nakama || true
  if NAKAMA_IMAGE="$OLD_IMAGE" compose up -d --no-deps --force-recreate nakama && wait_nakama; then
    echo "已回退到更新前的镜像（$OLD_IMAGE），服务恢复正常。" >&2
    echo '注意：本地镜像标签仍指向刚拉取的新镜像，修复镜像后重新执行 update_nakama.sh。' >&2
    return 0
  fi
  return 1
}

compose config --quiet
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

# 1. 备份配置。文件很小，每次都做。
[[ -f "$CONFIG_FILE" ]] || { echo "缺少配置文件：$CONFIG_FILE" >&2; exit 1; }
cp -p "$CONFIG_FILE" "$CONFIG_BACKUP"
echo "已备份配置：$CONFIG_BACKUP"

# 上一次更新留下的配置备份（本次备份之外最新的一份），回退时用它，而不是本次失败的新配置。
PREV_CONFIG=''
while IFS= read -r f; do
  if [[ "$f" != "$CONFIG_BACKUP" ]]; then
    PREV_CONFIG="$f"
    break
  fi
done < <(ls -1t "$BACKUP_DIR"/config-*.yml 2>/dev/null || true)

# 2. 记录更新前的镜像，启动失败时回退用。
OLD_ID=$(compose ps -q -a nakama 2>/dev/null | head -n1 || true)
OLD_IMAGE=''
if [[ -n "$OLD_ID" ]]; then
  OLD_IMAGE=$(docker inspect --format '{{.Image}}' "$OLD_ID" 2>/dev/null || true)
fi
if [[ -z "$OLD_IMAGE" ]]; then
  echo '警告：未找到更新前的 Nakama 镜像，本次失败将无法自动回退。' >&2
fi

# 3. 拉取新镜像。拉取失败时旧容器不受影响。
compose pull nakama

# 4. 数据库备份（可选）。
DB_BYTES=$(compose exec -T postgres psql -U fruit -d fruit -tAc 'select pg_database_size(current_database())' 2>/dev/null | tr -dc '0-9' || true)
echo "当前数据库大小约 $(human_size "${DB_BYTES:-0}")。"

if $WITH_DB_BACKUP; then
  DB_BACKUP="$BACKUP_DIR/fruit-$STAMP.dump"
  TMP_DUMP="$DB_BACKUP.part"
  trap 'rm -f "$TMP_DUMP"' EXIT
  FREE_KB=$(df -Pk "$BACKUP_DIR" | awk 'NR==2{print $4}')
  if [[ -n "$FREE_KB" && -n "$DB_BYTES" ]] && (( FREE_KB * 1024 < DB_BYTES )); then
    echo '备份目录可用空间小于数据库大小，请先清理磁盘后再备份。' >&2
    exit 1
  fi
  echo '开始备份数据库（pg_dump，耗时取决于数据量，请勿中断）……'
  START=$SECONDS
  compose exec -T postgres pg_dump -U fruit -d fruit --format=custom --no-owner > "$TMP_DUMP"
  mv "$TMP_DUMP" "$DB_BACKUP"
  trap - EXIT
  echo "数据库备份完成，耗时 $((SECONDS - START)) 秒：$DB_BACKUP"
  echo "恢复方式：docker compose exec -T postgres pg_restore -U fruit -d fruit --clean --if-exists < $DB_BACKUP"
else
  echo '已跳过数据库备份（默认行为，避免大数据量时长时间阻塞）。'
  echo '确实需要时执行：bash update_nakama.sh --backup'
fi

# 5. 用新镜像重建。先停掉旧进程，由新镜像启动时执行迁移。
compose stop nakama
if ! compose up -d --no-deps --force-recreate nakama; then
  echo '用新镜像重建容器失败。' >&2
  if [[ -z "$OLD_IMAGE" ]]; then
    echo '没有可回退的旧镜像，请人工处理。' >&2
    exit 2
  fi
  if rollback; then exit 1; else exit 3; fi
fi

# 6. 健康检查失败会自动回退；wait_nakama 失败时已打印状态和日志。
if wait_nakama; then
  echo '更新完成。'
  compose logs --tail=100 nakama
  exit 0
fi

echo '新版本启动失败，以上为失败容器的状态与日志。' >&2
if [[ -z "$OLD_IMAGE" ]]; then
  echo '没有可回退的旧镜像，请人工处理。' >&2
  exit 2
fi
if rollback; then
  exit 1
fi
echo '回退后仍无法通过健康检查，请人工介入；数据库备份（如有）在 /data/fruit-ip/backups。' >&2
exit 3
