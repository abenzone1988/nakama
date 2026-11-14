#!/usr/bin/env bash
# AWS EC2 生产环境更新脚本。
# 用法：cd /opt/nakama && bash update_nakama.sh [--backup]
#
# 流程：备份 local.yml -> 记录旧镜像 -> docker compose pull -> 重建容器
#       -> 等待健康检查；失败时自动回退到旧镜像和上一次的配置。
#
# 默认不备份数据库：RDS 自带 14 天自动备份，且大库 pg_dump 可能非常久。
# 确实需要时加 --backup。

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

WITH_DB_BACKUP=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --backup|--with-db-backup) WITH_DB_BACKUP=true ;;
    -h|--help)
      echo '用法: bash update_nakama.sh [--backup]'
      echo '  --backup  更新前用 pg_dump 备份 RDS 数据库（自定义格式）。'
      echo '            数据量大时耗时很长；默认跳过（RDS 有 14 天自动备份）。'
      exit 0
      ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

BACKUP_DIR="$SCRIPT_DIR/backups"
STAMP=$(date +%Y%m%d-%H%M%S)
CONFIG_BACKUP="$BACKUP_DIR/local-$STAMP.yml"
ROLLBACK_OVERRIDE="$SCRIPT_DIR/.rollback-override.yml"
ROLLBACK_TAG="nakama-rollback:$STAMP"

human_size() {
  awk -v b="${1:-0}" 'BEGIN{split("B KB MB GB TB",u);i=1;while(b>=1024&&i<5){b/=1024;i++}printf "%.1f%s",b,u[i]}'
}

# 从 local.yml 的 database.address 解析 RDS 连接信息。
# 注意：只写入变量，绝不打印口令。
read_db_conn() {
  local line hostport
  line=$(awk '
    /^database:/ {db=1; next}
    db && /^[^[:space:]#]/ {db=0}
    db && /^[[:space:]]+address:/ {a=1; next}
    a && /^[[:space:]]*-[[:space:]]*"/ {
      sub(/^[^"]*"/, ""); sub(/"[[:space:]]*$/, ""); print; exit
    }
  ' "$CONFIG_FILE")
  if [[ -z "$line" ]]; then
    echo "无法从 $CONFIG_FILE 解析 database.address" >&2
    return 1
  fi
  DB_USER=${line%%:*}
  line=${line#*:}
  DB_PASS=${line%%@*}
  hostport=${line#*@}
  DB_HOST=${hostport%%:*}
  hostport=${hostport#*:}
  DB_PORT=${hostport%%/*}
  DB_NAME=${hostport#*/}
  if [[ -z "$DB_USER" || -z "$DB_PASS" || -z "$DB_HOST" || -z "$DB_PORT" || -z "$DB_NAME" ]]; then
    echo "database.address 不是 user:password@host:port/db 形式，无法解析" >&2
    return 1
  fi
}

# 用更新前的镜像 ID 和上一次的配置重建容器，并等待健康检查。
rollback() {
  echo '开始回退到更新前的镜像……' >&2
  if [[ -n "$PREV_CONFIG" ]]; then
    cp -p "$PREV_CONFIG" "$CONFIG_FILE"
    echo "已恢复上一次的配置：$PREV_CONFIG（本次配置仍保留在 $CONFIG_BACKUP）" >&2
  else
    echo "没有更早的配置备份，继续使用当前配置 $CONFIG_FILE。" >&2
  fi
  if [[ -z "$OLD_IMAGE" ]]; then
    rm -f "$ROLLBACK_OVERRIDE"
    echo '没有可回退的旧镜像，请人工处理。' >&2
    return 1
  fi
  docker tag "$OLD_IMAGE" "$ROLLBACK_TAG" || return 1
  printf 'services:\n  nakama:\n    image: %s\n' "$ROLLBACK_TAG" > "$ROLLBACK_OVERRIDE"
  if compose -f "$ROLLBACK_OVERRIDE" up -d --no-deps --force-recreate nakama && wait_nakama; then
    rm -f "$ROLLBACK_OVERRIDE"
    echo "[OK] 已回退到更新前的镜像（$OLD_IMAGE），服务恢复正常。" >&2
    echo '注意：:latest 标签仍指向刚拉取的新镜像，修复镜像后重新执行 update_nakama.sh。' >&2
    return 0
  fi
  rm -f "$ROLLBACK_OVERRIDE"
  return 1
}

compose config --quiet
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

# 1. 备份配置。文件很小，每次都做。
cp -p "$CONFIG_FILE" "$CONFIG_BACKUP"
chmod 600 "$CONFIG_BACKUP"
echo "已备份配置：$CONFIG_BACKUP"

# 上一次更新留下的配置备份（本次备份之外最新的一份），回退时用它。
PREV_CONFIG=''
while IFS= read -r f; do
  if [[ "$f" != "$CONFIG_BACKUP" ]]; then
    PREV_CONFIG="$f"
    break
  fi
done < <(ls -1t "$BACKUP_DIR"/local-*.yml 2>/dev/null || true)

# 2. 记录更新前的镜像，启动失败时回退用。
OLD_ID=$(compose ps -q -a nakama 2>/dev/null | head -n1 || true)
OLD_IMAGE=''
if [[ -n "$OLD_ID" ]]; then
  OLD_IMAGE=$(docker inspect --format '{{.Image}}' "$OLD_ID" 2>/dev/null || true)
fi
if [[ -z "$OLD_IMAGE" ]]; then
  echo '警告：未找到更新前的 Nakama 镜像，本次失败将无法自动回退。' >&2
fi

# 3. 拉取新镜像。拉取失败时旧容器不受影响，脚本直接退出。
echo '拉取镜像……'
if ! compose pull nakama; then
  echo '镜像拉取失败，线上容器未改动。' >&2
  exit 1
fi

# 4. 数据库备份（可选）。
if $WITH_DB_BACKUP; then
  read_db_conn || exit 1
  export PGPASSWORD="$DB_PASS"
  DB_BYTES=$(psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" \
    -tAc 'select pg_database_size(current_database())' 2>/dev/null | tr -dc '0-9' || true)
  echo "当前数据库大小约 $(human_size "${DB_BYTES:-0}")。"
  DB_BACKUP="$BACKUP_DIR/gamedb-$STAMP.dump"
  TMP_DUMP="$DB_BACKUP.part"
  trap 'rm -f "$TMP_DUMP"; unset PGPASSWORD' EXIT
  FREE_KB=$(df -Pk "$BACKUP_DIR" | awk 'NR==2{print $4}')
  if [[ -n "$FREE_KB" && -n "$DB_BYTES" ]] && (( FREE_KB * 1024 < DB_BYTES )); then
    echo '备份目录可用空间小于数据库大小，请先清理磁盘后再备份。' >&2
    exit 1
  fi
  echo '开始备份数据库（pg_dump，耗时取决于数据量，请勿中断）……'
  START=$SECONDS
  if ! pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" \
       --format=custom --no-owner -f "$TMP_DUMP"; then
    echo '数据库备份失败，已中止更新（线上容器未改动）。' >&2
    exit 1
  fi
  mv "$TMP_DUMP" "$DB_BACKUP"
  trap - EXIT
  unset PGPASSWORD
  echo "数据库备份完成，耗时 $((SECONDS - START)) 秒：$DB_BACKUP"
  echo "恢复方式：PGPASSWORD=<口令> pg_restore -h $DB_HOST -U $DB_USER -d $DB_NAME --clean --if-exists < $DB_BACKUP"
else
  echo '已跳过数据库备份（默认行为；RDS 有 14 天自动备份）。'
  echo '确实需要时执行：bash update_nakama.sh --backup'
fi

# 5. 用新镜像重建。先停旧进程，由新镜像启动时执行迁移。
compose stop nakama
if ! compose up -d --no-deps --force-recreate nakama; then
  echo '用新镜像重建容器失败。' >&2
  if rollback; then exit 1; fi
  echo '回退后仍无法恢复，请人工介入。' >&2
  exit 3
fi

# 6. 健康检查失败会自动回退。
if wait_nakama; then
  echo '更新完成。'
  compose logs --tail=100 nakama
  exit 0
fi

echo '新版本启动失败，以上为失败容器的状态与日志。' >&2
if rollback; then
  exit 1
fi
echo '回退后仍无法通过健康检查，请人工介入；配置与数据库备份在 '"$BACKUP_DIR" >&2
exit 3
