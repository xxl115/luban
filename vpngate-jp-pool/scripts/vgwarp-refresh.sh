#!/bin/sh
# vgwarp-refresh.sh — luban 侧「拉取最新节点池 → 合并 → 校验 → 重启」的自动刷新脚本（cron 用）。
#
# 链路：GitHub Actions 每 3h 产出 vpngate-jp.yaml → 本脚本拉取 → vgwarp-merge.sh 合并进
#       /etc/vgwarp/config.yaml（保留 WARP 骨架）→ mihomo -t → restart vgwarp。
#
# 设计要点（fail-closed）：
#   1. 下载 HTML 错误页/空文件/节点数过少 → 放弃本轮（保留旧配置）
#   2. 合并前自动备份；mihomo -t 失败 → 回滚备份 + 不重启
#   3. 合并结果与原配置完全一致（无节点变化）→ 不重启，省事
#   4. 节流：两次成功刷新至少间隔 MIN_INTERVAL（默认 3600s，避免 cron 每 10 分钟重复拉）
#   5. 单实例防重入（pidfile）
#   6. 日志自动轮转（>200KB 留尾 100 行）
#
# 用法：
#   sh vgwarp-refresh.sh            # 正常一轮
#   sh vgwarp-refresh.sh --force    # 忽略节流
#   sh vgwarp-refresh.sh --dry-run  # 只拉取+校验，不合并/不重启
#
# 退出码：0 成功或跳过（无变化/节流）；1 下载/解析失败；2 校验失败已回滚

set -eu

POOL_URL="${VGPOOL_URL:-https://raw.githubusercontent.com/xxl115/luban/main/vpngate-jp.yaml}"
# 备用：jsDelivr（国内可达性更好）
POOL_URL_CDN="${VGPOOL_URL_CDN:-https://cdn.jsdelivr.net/gh/xxl115/luban@main/vpngate-jp.yaml}"
# 代理回退链（luban 实测：直连 raw/jsDelivr 都被 RST；cflocal 30000 有看门狗保护，最稳）
PROXY_CHAIN="${VGPOOL_PROXY_CHAIN:-socks5h://127.0.0.1:30000 http://127.0.0.1:7895 }"
WORK="/tmp/vgwarp-refresh"
POOL="$WORK/pool.yaml"
CFG="/etc/vgwarp/config.yaml"
MH="/opt/mihomo/mihomo"
MERGE="/opt/vgwarp/vgwarp-merge.sh"
LOG="/root/vgwarp-refresh.log"
STATE="/tmp/vgwarp-refresh.last"
LOCK="/tmp/vgwarp-refresh.pid"
MIN_INTERVAL="${VGPOOL_MIN_INTERVAL:-3600}"
MIN_NODES="${VGPOOL_MIN_NODES:-3}"

log() {
	printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"
	# 日志轮转：>200KB 留尾 100 行
	if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 204800 ]; then
		tail -n 100 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
	fi
}

# ---- 单实例 ----
if [ -f "$LOCK" ]; then
	old="$(cat "$LOCK" 2>/dev/null || echo)"
	if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
		exit 0
	fi
fi
echo "$$" > "$LOCK"
trap 'rm -f "$LOCK"' EXIT

FORCE=0; DRY=0
for a in "$@"; do
	case "$a" in
		--force) FORCE=1;;
		--dry-run) DRY=1;;
	esac
done
[ "$DRY" = "1" ] && FORCE=0

# ---- 节流（成功刷新间隔） ----
now="$(date +%s)"
if [ "$FORCE" != "1" ] && [ -f "$STATE" ]; then
	last="$(cat "$STATE" 2>/dev/null || echo 0)"
	case "$last" in ''|*[!0-9]*) last=0;; esac
	if [ $((now - last)) -lt "$MIN_INTERVAL" ]; then
		exit 0
	fi
fi

mkdir -p "$WORK"

# ---- 下载（代理链 × 源 的多级回退，全部失败才放弃） ----
fetch() {
	# $1=url $2=proxy（空=直连）
	if [ -n "$2" ]; then
		curl -fsSL --max-time 30 -x "$2" -o "$POOL.tmp" "$1" 2>/dev/null && [ -s "$POOL.tmp" ]
	else
		curl -fsSL --max-time 30 -o "$POOL.tmp" "$1" 2>/dev/null && [ -s "$POOL.tmp" ]
	fi
}
FETCHED=""
for px in $PROXY_CHAIN; do
	fetch "$POOL_URL" "$px" && { FETCHED="raw via $px"; break; }
	fetch "$POOL_URL_CDN" "$px" && { FETCHED="jsdelivr via $px"; break; }
done
# 最后试直连（拿得到算捡漏）
if [ -z "$FETCHED" ]; then
	fetch "$POOL_URL" "" && FETCHED="raw direct"
fi
if [ -n "$FETCHED" ]; then
	mv "$POOL.tmp" "$POOL"
	log "FETCH OK: $FETCHED"
else
	log "FETCH FAIL: 代理链与直连均拿不到节点池"
	exit 1
fi

# ---- 基本校验：节点数、非 HTML ----
if head -c 200 "$POOL" | grep -qiE '<html|<!doctype'; then
	log "PARSE FAIL: 拿到的是 HTML（拿到错误页）"
	exit 1
fi
n="$(grep -cE '^- name: JP-' "$POOL" 2>/dev/null || true)"
if [ "$n" -lt "$MIN_NODES" ]; then
	log "PARSE FAIL: 节点数 $n < $MIN_NODES，放弃本轮"
	exit 1
fi

if [ "$DRY" = "1" ]; then
	log "DRY-RUN: 节点池 $n 个节点 OK"
	exit 0
fi

# ---- 合并（备份 + mihomo -t 校验 + 原子替换由 vgwarp-merge.sh 完成） ----
if ! sh "$MERGE" --pool "$POOL" --target "$CFG" --mihomo "$MH" >> "$LOG" 2>&1; then
	rc=$?
	log "MERGE FAIL (rc=$rc): 已回滚，目标未改"
	exit 2
fi

# ---- 无变化检测：合并是否改变了 config（比较备份内容） ----
bak="$(ls -t "$CFG".bak-* 2>/dev/null | head -1 || true)"
if [ -n "$bak" ] && [ -f "$bak" ] && cmp -s "$bak" "$CFG"; then
	log "NO CHANGE: 节点池与当前配置一致，不重启"
	echo "$now" > "$STATE"
	exit 0
fi

# ---- 重启 + 出口验证 ----
/etc/init.d/vgwarp restart >> "$LOG" 2>&1 || true
sleep 8
ip="$(curl -s -m 20 -x http://127.0.0.1:7895 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' | head -1 || true)"
if [ -n "$ip" ]; then
	log "REFRESH OK: $n 个节点，出口 $ip"
	echo "$now" > "$STATE"
	exit 0
fi
# 节点换了但出口暂时不通：看门狗会处理，记日志并更新时间（避免刷屏）
log "REFRESH DONE（出口暂时未通，待看门狗/重试）：$n 个节点"
echo "$now" > "$STATE"
exit 0
