#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""vgwarp_merge.py — 把 vpngate-jp-pool 产出的节点池合并进 luban vgwarp 的 WARP 骨架。

设计要点（对应 vault 6.3「套回 WARP 定制层」）：
1. **骨架不动**：WARP 出站、dns、rules 原样保留；
2. **只替换 VPN Gate 节点**：目标 proxies 里既有的 VPN Gate 节点
   （默认名形如 JP-01-vpn... / KR-03-vpn... / JP-09-pubvpn...）全量换成新池；
3. **注入 dialer-proxy**：每个新节点强制 `dialer-proxy: "<WARP-xxx>"`
   （VPN Gate 国内直连必被干扰，只能经 WARP 前置发起握手）；
4. **组清单重建**：`--jgroup`/`--kgroup` 指定的组只重建节点清单行，
   组的 type/url/interval 等人工属性原样保留；`--all-group` 里的节点名列同步；
5. **原子写入 + 校验**：默认先跑 `mihomo -t`，通过才替换并备份；
   `--dry-run` 只统计不落盘。

用法（在 luban 上）：
    python3 vgwarp_merge.py --pool /tmp/vpngate-jp.yaml \
        --target /etc/vgwarp/config.yaml --mihomo /opt/mihomo/mihomo \
        --front WARP-500 --max-nodes 16 --dry-run
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

BEGIN_MARK = "# >>> vpngate-pool managed nodes >>>"
END_MARK = "# <<< vpngate-pool managed nodes <<<"
GROUPS_BEGIN = "# >>> vpngate-pool managed groups >>>"
GROUPS_END = "# <<< vpngate-pool managed groups <<<"

# VPN Gate 节点名形如 JP-01-vpn<id>-<hex> / JP-09-pubvpn<id>-<hex> / KR-03-vpn...
NODE_NAME_RE = re.compile(
    r"^(?:JP|KR|US|HK|SG|TW|TH|VN|ID|MY|PH|IN|DE|GB|FR|NL|CA|AU|BR|RU)-\d+-"
    r"(?:pubvpn|vpn)\d+-[A-Za-z0-9]+$"
)
TOP_KEY_RE = re.compile(r"^([A-Za-z][\w-]*):\s*$")
ITEM_NAME_RE = re.compile(r"^(\s*)- name:\s*(.+?)\s*$")


def log(msg):
    print(msg, file=sys.stderr)


# ---------------------------------------------------------------- 段落切分

def split_top_sections(text):
    """切成 [(key, [lines])]；key=None 表示文件头的注释/空行。"""
    sections, cur_key, cur = [], None, []
    for line in text.splitlines():
        m = TOP_KEY_RE.match(line)
        if m:
            if cur:
                sections.append((cur_key, cur))
            cur_key, cur = m.group(1), [line]
        else:
            cur.append(line)
    if cur:
        sections.append((cur_key, cur))
    return sections


def find_section(sections, key):
    for i, (k, _) in enumerate(sections):
        if k == key:
            return i
    return None


# ---------------------------------------------------------------- 列表切分

def split_items(block_lines, require_indent=None):
    """把 `- name: xxx` 起始的块切成 [(name, lines)]。

    require_indent=None 时接受任意缩进的 `- name:`（用于来源池）；
    给定时只接受该缩进（用于目标骨架，过滤 dns 子列表等不同层级列表）。
    注释/空行遇到新块首时归属下一个块，保证注释不拆散块。
    """
    items, cur_name, cur, pending = [], None, [], []

    def flush():
        if cur:
            items.append((cur_name, _trim(pending + cur)))

    for line in block_lines:
        m = ITEM_NAME_RE.match(line)
        if m and (require_indent is None or m.group(1) == " " * require_indent):
            flush()
            cur_name = m.group(2).strip().strip("\"'")
            cur, pending = [line], []
        elif re.match(r"^\s*(#|$)", line):
            pending.append(line)
        elif cur:
            cur.extend(pending)
            pending = []
            cur.append(line)
        else:
            pending.append(line)
    flush()
    return items


def _trim(lines):
    out = list(lines)
    while out and not out[-1].strip():
        out.pop()
    return out


def set_dialer(lines, front):
    """在节点块里确保有 dialer-proxy；已有则原地替换值。"""
    out, done = [], False
    for ln in lines:
        m = re.match(r"^(\s+)dialer-proxy:", ln)
        if m:
            out.append('%sdialer-proxy: "%s"' % (m.group(1), front))
            done = True
        else:
            out.append(ln)
    if done:
        return out
    # 插入到 name 行之后
    out = []
    for i, ln in enumerate(lines):
        out.append(ln)
        if i == 0:
            indent = re.match(r"^(\s*)- name:", ln).group(1)
            out.append('%sdialer-proxy: "%s"' % (indent + "  ", front))
    return out


def node_port(name, lines):
    for ln in lines:
        m = re.match(r"^\s+port:\s*(\d+)", ln)
        if m:
            return int(m.group(1))
    return 99999


# ---------------------------------------------------------------- 主流程

def main(argv=None):
    ap = argparse.ArgumentParser(description="合并 vpngate 节点池进 luban vgwarp 配置")
    ap.add_argument("--pool", required=True, help="来源 YAML（Actions 产出的 vpngate-jp.yaml）")
    ap.add_argument("--target", required=True, help="目标配置（luban: /etc/vgwarp/config.yaml）")
    ap.add_argument("--out", default=None, help="输出文件；省略则就地替换 target（先备份）")
    ap.add_argument("--mihomo", default=None, help="mihomo 可执行文件，用于 -t 校验")
    ap.add_argument("--front", default="WARP-500", help="前置 dialer-proxy 节点名")
    ap.add_argument("--max-nodes", type=int, default=16, help="保留节点上限（默认 16）")
    ap.add_argument("--per-country", action="store_true", help="按国家分别截断")
    ap.add_argument("--jgroup", default="自动切换-JP", help="JP 节点组名")
    ap.add_argument("--kgroup", default="自动切换-KR", help="KR 节点组名")
    ap.add_argument("--all-group", default="节点选择", help="汇总所有节点的组名")
    ap.add_argument("--dry-run", action="store_true", help="只统计，不写文件")
    ap.add_argument("--json", default=None, help="把结果摘要写到该文件")
    args = ap.parse_args(argv)

    # ---- 1. 来源池 ----
    try:
        pool_text = open(args.pool, "r", encoding="utf-8").read()
    except OSError as e:
        log("ERROR: 读取来源池失败: %s" % e)
        return 1
    psecs = split_top_sections(pool_text)
    pi = find_section(psecs, "proxies")
    if pi is None:
        log("ERROR: 来源池无 proxies 段")
        return 1
    pool_items = [(n, ls) for n, ls in split_items(psecs[pi][1][1:])
                  if n and NODE_NAME_RE.match(n)]
    if not pool_items:
        log("ERROR: 来源池没有合法 VPN Gate 节点名")
        return 1
    log("[pool] %d 个节点；前 3：%s" % (len(pool_items), ", ".join(n for n, _ in pool_items[:3])))

    # 排序：纯净家宽优先，其次按端口（低端口一般更稳）
    pool_items.sort(key=lambda x: (1 if "pubvpn" in x[0] else 0, node_port(*x), x[0]))
    if args.per_country:
        kept, cnt = [], {}
        for item in pool_items:
            cc = item[0].split("-")[0]
            if cnt.get(cc, 0) < args.max_nodes:
                kept.append(item)
                cnt[cc] = cnt.get(cc, 0) + 1
        pool_items = kept
    else:
        pool_items = pool_items[:args.max_nodes]
    keep = [n for n, _ in pool_items]
    log("[plan] 保留 %d 个：%s" % (len(keep), ", ".join(keep)))

    # ---- 2. 目标骨架 ----
    try:
        target_text = open(args.target, "r", encoding="utf-8").read()
    except OSError as e:
        log("ERROR: 读取目标配置失败: %s" % e)
        return 1
    secs = split_top_sections(target_text)

    ti = find_section(secs, "proxies")
    if ti is None:
        log("ERROR: 目标配置无 proxies 段")
        return 1
    tgt_items = split_items(secs[ti][1][1:], require_indent=2)
    manual = [(n, ls) for n, ls in tgt_items if not (n and NODE_NAME_RE.match(n))]
    dropped = [n for n, ls in tgt_items if n and NODE_NAME_RE.match(n)]
    manual_names = [n for n, _ in manual if n]
    if args.front not in manual_names:
        log("ERROR: --front %s 不在目标节点里（现有：%s）" % (args.front, ", ".join(manual_names)))
        return 1
    log("[target] 保留人工节点 %d 个，移除旧 VPN Gate 节点 %d 个" % (len(manual), len(dropped)))

    # ---- 3. 新 proxies 段 ----
    out_p = ["proxies:"]
    for n, ls in manual:
        out_p.extend(ls)
    out_p.append("  " + BEGIN_MARK + " 共 %d 个（来源 vpngate-jp-pool，前置=%s）" % (len(keep), args.front))
    for n, ls in pool_items:
        # 池项首行是 0 缩进的 `- name:`；首行抬到 2 空格、其余字段整体 +2 对齐骨架
        body = ["  " + ln if ln else ln for ln in ls]
        body = [ln for ln in body if not re.match(r"^\s+dialer-proxy:", ln)]
        body.insert(1, '    dialer-proxy: "%s"' % args.front)
        out_p.extend(body)
    out_p.append("  " + END_MARK)
    secs[ti] = ("proxies", out_p)

    # ---- 4. proxy-groups：只改指定组的节点清单 ----
    gi = find_section(secs, "proxy-groups")
    if gi is None:
        log("ERROR: 目标配置无 proxy-groups 段")
        return 1
    groups = split_items(secs[gi][1][1:], require_indent=2)
    jp = [n for n in keep if n.startswith("JP-")]
    kr = [n for n in keep if n.startswith("KR-")]
    group_map = {args.jgroup: jp, args.kgroup: kr, args.all_group: keep}
    out_g = ["proxy-groups:"]
    touched, merged_blocks, removed_groups = [], [], []
    for gname, glines in groups:
        new_list = group_map.get(gname)
        if new_list is None:
            out_g.extend(glines)
            continue
        touched.append(gname)
        head, tail, in_list, list_indent = [], [], False, "      "
        for ln in glines:
            if not in_list and re.match(r"^    proxies:\s*$", ln):
                in_list = True
                head.append(ln)
                continue
            if in_list:
                mi = re.match(r"^(\s+)-\s", ln)
                if mi:
                    list_indent = mi.group(1)
                tail.append(ln)
            else:
                head.append(ln)
        # 汇总组保留其子组引用（非 VPN Gate 节点名的条目），JP/KR 组只放本组节点
        extras, subs = [], []
        if gname == args.all_group:
            for ln in tail:
                m = re.match(r"^\s+-\s*(.+?)\s*$", ln)
                if m:
                    v = m.group(1).strip().strip("\"'")
                    if NODE_NAME_RE.match(v):
                        continue  # 旧节点名全部丢弃
                    if v in group_map:
                        subs.append(v)  # 子组（自动切换-JP/KR 等）
                    else:
                        extras.append(v)  # REJECT、DIRECT 等
            if not jp:
                subs.insert(0, "REJECT")
        if not tail:
            # 原组没有 proxies 列表：补一行
            head.append("    proxies:")
            list_indent = "      "
        if not (new_list or subs or extras):
            # 该组没有任何可用节点（如本轮无 KR）：mihomo 拒绝空 proxies，按 fail-closed 移除整组
            log("[warn] 组 %s 无节点，已移除" % gname)
            touched.remove(gname)
            removed_groups.append(gname)
            continue
        block = list(head) + ['%s- "%s"' % (list_indent, n) for n in new_list + subs + extras]
        if gname == args.all_group:
            merged_blocks.append(block)
        else:
            out_g.extend(block)
    # 汇总组合并到末尾，保证所有组头同层级、汇总组能引用前面所有组
    for block in merged_blocks:
        out_g.extend(block)
    # 统一清理悬空引用：被移除的组不能再出现在任何组的 proxies 列表里
    if removed_groups:
        cleaned, skip_list = [], False
        for ln in out_g:
            if re.match(r"^      - ", ln) and ln.strip() in ['- "%s"' % g for g in removed_groups]:
                continue
            cleaned.append(ln)
        out_g = cleaned
    secs[gi] = ("proxy-groups", out_g)
    log("[groups] 已重建：%s" % (", ".join(touched) or "（无）"))

    merged = "\n".join("\n".join(ls) for _, ls in secs) + "\n"

    # ---- 5. 校验 ----
    if not args.dry_run and args.mihomo:
        tmpdir = tempfile.mkdtemp(prefix="vgwarp-merge-")
        try:
            tmp_cfg = os.path.join(tmpdir, "config.yaml")
            with open(tmp_cfg, "w", encoding="utf-8") as f:
                f.write(merged)
            tdir = os.path.dirname(os.path.abspath(args.target))
            for extra in ("geoip.metadb", "GeoSite.dat", "geoip.dat", "geosite.dat",
                          "Country.mmdb", "ASN.mmdb", "cache.db"):
                src = os.path.join(tdir, extra)
                if os.path.exists(src):
                    try:
                        os.symlink(src, os.path.join(tmpdir, extra))
                    except OSError:
                        pass
            r = subprocess.run([args.mihomo, "-t", "-d", tmpdir, "-f", tmp_cfg],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            out = r.stdout.decode("utf-8", "replace")
            log("[mihomo -t] rc=%d\n%s" % (r.returncode, out.strip()[-1200:]))
            if r.returncode != 0:
                log("校验失败，目标未改动")
                return 2
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)

    summary = {
        "pool_nodes": len(keep),
        "dropped_old": len(dropped),
        "kept_manual": len(manual),
        "groups": touched,
        "front": args.front,
        "jp": len(jp),
        "kr": len(kr),
    }

    if args.dry_run:
        log("[dry-run] 未写文件；摘要：%s" % json.dumps(summary, ensure_ascii=False))
        return 0

    # ---- 6. 原子替换 ----
    out_path = args.out or args.target
    stamp = time.strftime("%Y%m%d-%H%M%S")
    if os.path.abspath(out_path) == os.path.abspath(args.target):
        bak = "%s.bak-%s" % (args.target, stamp)
        shutil.copy2(args.target, bak)
        log("[backup] %s" % bak)
    fd, tmp_out = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(out_path)))
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(merged)
    shutil.copymode(args.target, tmp_out)
    os.replace(tmp_out, out_path)
    log("[done] 已写入 %s" % out_path)

    if args.json:
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(summary, f, ensure_ascii=False, indent=2)
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
