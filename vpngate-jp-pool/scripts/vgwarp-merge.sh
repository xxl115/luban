#!/bin/sh
# vgwarp-merge.sh — 在 luban（OpenWrt，无 python）上把 vpngate 节点池套回 vgwarp 骨架。
#
# 与 vgwarp_merge.py 等价的 awk 实现：
#   1. 保留骨架（WARP 出站 / dns / rules）不动
#   2. 旧 VPN Gate 节点全量替换为来源池，每个新节点注入 dialer-proxy
#   3. 自动切换-JP/KR、节点选择 的节点清单重建；组内无节点则整组移除并清悬空引用
#   4. 先 mihomo -t 校验，通过才原子替换并备份
#
# 用法：
#   sh vgwarp-merge.sh --pool /tmp/vpngate-jp.yaml --target /etc/vgwarp/config.yaml \
#       [--front WARP-500] [--max-nodes 16] [--mihomo /opt/mihomo/mihomo] [--dry-run]
#
# 退出码：0 成功；1 参数/输入错误；2 mihomo 校验失败（目标未动）

set -eu

POOL=""; TARGET=""; FRONT="WARP-500"; MAXN=16; MIHOMO=""; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --pool) POOL="$2"; shift 2;;
    --target) TARGET="$2"; shift 2;;
    --front) FRONT="$2"; shift 2;;
    --max-nodes) MAXN="$2"; shift 2;;
    --mihomo) MIHOMO="$2"; shift 2;;
    --dry-run) DRY=1; shift;;
    *) echo "未知参数: $1" >&2; exit 1;;
  esac
done
[ -n "$POOL" ] && [ -n "$TARGET" ] || { echo "需要 --pool 和 --target" >&2; exit 1; }
[ -f "$POOL" ] || { echo "来源池不存在: $POOL" >&2; exit 1; }
[ -f "$TARGET" ] || { echo "目标配置不存在: $TARGET" >&2; exit 1; }

TMPDIR_M=$(mktemp -d /tmp/vgwarp-merge.XXXXXX)
trap 'rm -rf "$TMPDIR_M"' EXIT
TMP_CFG="$TMPDIR_M/config.yaml"
TMP_KEEP="$TMPDIR_M/keep.txt"
TMP_NODES="$TMPDIR_M/nodes.txt"

# ---------------- 第一步：从来源池挑节点、生成新节点块 ----------------
awk -v POOL="$POOL" -v MAXN="$MAXN" -v FRONT="$FRONT" \
    -v LIST="$TMP_KEEP" -v NODES="$TMP_NODES" '
function isnode(nm) { return nm ~ /^(JP|KR|US|HK|SG|TW|TH|VN|ID|MY|PH|IN|DE|GB|FR|NL|CA|AU|BR|RU)-[0-9]+-(pubvpn|vpn)[0-9]+-[A-Za-z0-9]+$/ }
BEGIN {
    n = 0; inb = 0; lines = 0
    while ((getline line < POOL) > 0) {
        lines++
        if (line ~ /^- name: /) {
            nm = line; sub(/^- name: */, "", nm); gsub(/^"|"$/, "", nm)
            if (isnode(nm)) { n++; names[n] = nm; blocks[n] = line; inb = 1 }
            else { inb = 0 }
        } else if (inb) {
            blocks[n] = blocks[n] "\n" line
        }
    }
    close(POOL)
    printf "[step1] 读入 %d 行，命中合法节点 %d 个\n", lines, n > "/dev/stderr"
    if (n == 0) { print "ERROR: 来源池没有合法节点" > "/dev/stderr"; exit 1 }
    printf "[step1] 前 3 个：%s, %s, %s\n", names[1], names[2], names[3] > "/dev/stderr"

    # 纯净家宽优先（名字含 pubvpn 的排后），其余按名字
    for (i = 1; i <= n; i++) {
        tier = (names[i] ~ /pubvpn/) ? 1 : 0
        order[i] = tier "|" names[i] "|" i
    }
    for (i = 1; i <= n; i++)
        for (j = i + 1; j <= n; j++)
            if (order[j] < order[i]) { t = order[i]; order[i] = order[j]; order[j] = t }

    keep = 0
    for (i = 1; i <= n && keep < MAXN; i++) {
        split(order[i], a, "|"); idx = a[3]
        keep++; kname[keep] = names[idx]; kblock[keep] = blocks[idx]
    }

    printf "" > LIST
    for (i = 1; i <= keep; i++) print kname[i] >> LIST
    close(LIST)

    print "[step1] 排序后保留 " keep " 个（前置=" FRONT "）" > "/dev/stderr"
    print "[step1] 保留清单: " > "/dev/stderr"
    for (i = 1; i <= keep; i++) printf "  %2d. %s (块 %d 行)\n", i, kname[i], split(kblock[i], _x, "\n") > "/dev/stderr"

    printf "" > NODES
    for (i = 1; i <= keep; i++) {
        nb = kblock[i]
        q = split(nb, nl, "\n")
        acc = ""; first = 1
        for (j = 1; j <= q; j++) {
            if (nl[j] ~ /^[ \t]*dialer-proxy:/) continue
            if (first) {
                # 首行统一写成带引号的 `  - name: "..."`，与骨架/看门狗正则一致
                nm = nl[j]; sub(/^[ ]*- name: */, "", nm); gsub(/^"|"$/, "", nm)
                acc = "  - name: \"" nm "\"\n    dialer-proxy: \"" FRONT "\""
                first = 0
            } else {
                acc = acc "\n  " nl[j]
            }
        }
        print acc >> NODES
    }
    close(NODES)
    print "[pool] " n " 个节点，保留 " keep " 个（前置=" FRONT "）" > "/dev/stderr"
}
' || exit 1

# ---------------- 第二步：重建目标配置 ----------------
awk -v TARGET="$TARGET" -v OUT="$TMP_CFG" -v LIST="$TMP_KEEP" -v NODES="$TMP_NODES" \
    -v FRONT="$FRONT" '
function isnode(nm) { return nm ~ /^(JP|KR|US|HK|SG|TW|TH|VN|ID|MY|PH|IN|DE|GB|FR|NL|CA|AU|BR|RU)-[0-9]+-(pubvpn|vpn)[0-9]+-[A-Za-z0-9]+$/ }
function trim(s) { sub(/[ \t]+$/, "", s); return s }
function group_render(name, text,    q, arr, l, j, inlist, head, list, indent, extras, subs, nlist, v, i, out) {
    # 非管理组原样返回
    if (name != "自动切换-JP" && name != "自动切换-KR" && name != "节点选择") return text
    q = split(text, arr, "\n")
    inlist = 0; head = ""; list = ""; indent = "      "
    for (j = 1; j <= q; j++) {
        l = arr[j]
        if (!inlist && l ~ /^    proxies:[ \t]*$/) { inlist = 1; head = head (head == "" ? "" : "\n") l; continue }
        if (inlist) {
            if (l ~ /^[ ]+- /) {
                k = index(l, "- ")
                indent = substr(l, 1, k - 1)
            }
            list = list (list == "" ? "" : "\n") l
        } else {
            head = head (head == "" ? "" : "\n") l
        }
    }
    extras = ""; subs = ""
    if (name == "节点选择") {
        q = split(list, al, "\n")
        for (j = 1; j <= q; j++) {
            if (al[j] ~ /^[ ]+- /) {
                v = al[j]; sub(/^[ ]+- */, "", v); gsub(/^"|"$/, "", v)
                if (isnode(v)) continue
                if (v ~ /^自动切换/) subs = subs "\n" indent "- \"" v "\""
                else extras = extras "\n" indent "- \"" v "\""
            }
        }
    }
    nlist = ""
    if (name == "自动切换-JP") {
        for (i = 1; i <= keep; i++) if (kname[i] ~ /^JP-/) nlist = nlist "\n" indent "- \"" kname[i] "\""
    } else if (name == "自动切换-KR") {
        for (i = 1; i <= keep; i++) if (kname[i] ~ /^KR-/) nlist = nlist "\n" indent "- \"" kname[i] "\""
    } else {
        for (i = 1; i <= keep; i++) nlist = nlist "\n" indent "- \"" kname[i] "\""
    }
    if (nlist == "" && subs == "" && extras == "") {
        print "[warn] 组 " name " 无节点，已移除" > "/dev/stderr"
        removed[++removed_cnt] = name
        return ""
    }
    return head nlist subs extras
}
BEGIN {
    keep = 0
    while ((getline l < LIST) > 0) { keep++; kname[keep] = l }
    close(LIST)
    nodes_txt = ""
    while ((getline l < NODES) > 0) { nodes_txt = nodes_txt (nodes_txt == "" ? "" : "\n") l }
    close(NODES)

    sec = ""; ns = 0; nh = 0
    while ((getline line < TARGET) > 0) {
        if (line ~ /^[A-Za-z][A-Za-z0-9_-]*:[ \t]*$/) {
            sec = line; sub(/:.*/, "", sec)
            secs[++ns] = sec
            body[sec] = line
            continue
        }
        if (sec == "") head[++nh] = line
        else body[sec] = body[sec] "\n" line
    }
    close(TARGET)

    # 确认 FRONT 在骨架里
    if (index(body["proxies"], "- name: " FRONT) == 0 && index(body["proxies"], "- name: \"" FRONT "\"") == 0) {
        print "ERROR: --front " FRONT " 不在目标节点里" > "/dev/stderr"; exit 1
    }

    # ---- 重建 proxies ----
    newp = "proxies:"
    q = split(body["proxies"], pl, "\n")
    blk = ""; bname = ""
    for (i = 2; i <= q; i++) {
        l = pl[i]
        if (l ~ /^  - name: /) {
            if (blk != "" && !isnode(bname)) newp = newp "\n" blk
            bname = l; sub(/^  - name: */, "", bname); gsub(/^"|"$/, "", bname)
            blk = l
        } else if (blk != "") blk = blk "\n" l
    }
    if (blk != "" && !isnode(bname)) newp = newp "\n" blk

    newp = newp "\n  # >>> vpngate-pool managed nodes >>> 共 " keep " 个（来源 vpngate-jp-pool，前置=" FRONT "）"
    if (nodes_txt != "") newp = newp "\n" nodes_txt
    newp = newp "\n  # <<< vpngate-pool managed nodes <<<"

    # ---- 重建 proxy-groups ----
    newg = "proxy-groups:"
    q = split(body["proxy-groups"], gl, "\n")
    gblk = ""; gname = ""
    for (i = 2; i <= q; i++) {
        l = gl[i]
        if (l ~ /^  - name: /) {
            if (gblk != "") {
                r = group_render(gname, gblk)
                if (r != "") newg = newg "\n" r
            }
            gname = l; sub(/^  - name: */, "", gname); gsub(/^"|"$/, "", gname)
            gblk = l
        } else if (gblk != "") gblk = gblk "\n" l
    }
    if (gblk != "") {
        r = group_render(gname, gblk)
        if (r != "") newg = newg "\n" r
    }

    # 清理悬空引用
    if (removed_cnt > 0) {
        q = split(newg, ga, "\n")
        cleaned = ""
        for (i = 1; i <= q; i++) {
            skip = 0
            for (rr = 1; rr <= removed_cnt; rr++) {
                if (ga[i] == "      - \"" removed[rr] "\"" || ga[i] == "      - " removed[rr]) { skip = 1; break }
            }
            if (!skip) cleaned = cleaned (cleaned == "" ? "" : "\n") ga[i]
        }
        newg = cleaned
    }

    # ---- 输出 ----
    full = ""
    for (i = 1; i <= nh; i++) full = full head[i] "\n"
    for (i = 1; i <= ns; i++) {
        s = secs[i]
        if (s == "proxies") full = full newp "\n"
        else if (s == "proxy-groups") full = full newg "\n"
        else full = full body[s] "\n"
    }
    printf "%s", full > OUT
    close(OUT)
}
' || exit 1

if [ "$DRY" = "1" ]; then
  echo "=== dry-run 完成，未写入（结果在 /tmp/vgwarp-merge.dryrun.yaml） ==="
  cp "$TMP_CFG" /tmp/vgwarp-merge.dryrun.yaml
  exit 0
fi

# ---------------- mihomo 校验 ----------------
if [ -n "$MIHOMO" ] && [ -x "$MIHOMO" ]; then
  TGT_DIR=$(dirname "$TARGET")
  for f in geoip.metadb ASN.mmdb GeoSite.dat geoip.dat geosite.dat Country.mmdb cache.db; do
    [ -f "$TGT_DIR/$f" ] && ln -sf "$TGT_DIR/$f" "$TMPDIR_M/$f"
  done
  echo "=== mihomo -t 校验 ==="
  "$MIHOMO" -t -d "$TMPDIR_M" -f "$TMP_CFG" 2>&1 | tail -3
  rc=$?
  if [ "$rc" != "0" ]; then
    echo "ERROR: 校验失败，目标未改动" >&2
    exit 2
  fi
fi

# ---------------- 备份 + 原子替换 ----------------
BAK="$TARGET.bak-$(date +%Y%m%d-%H%M%S)"
cp "$TARGET" "$BAK"
cp "$TMP_CFG" "$TARGET.new"
mv "$TARGET.new" "$TARGET"
echo "[done] 已写入 $TARGET（备份 $BAK）"
