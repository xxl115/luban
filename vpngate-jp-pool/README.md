# luban — VPN Gate 日本家宽节点池集成工具

> 融合三个 `vpngate-jp-sub` 项目的优点，形成一套**纵深防御**的节点池保鲜流水线。
> 创建：2026-12-28。来源项目见 `~/young_work/gh-repos/`。

## 一、三个来源项目及优点

| 项目 | 定位 | 核心优点 |
|------|------|----------|
| **maryking520/vpngate-jp-sub** | 最简 | 固定上游 `build_clash.py` 的 **SHA**（可复现、不 fork、不漂移）；简单 sanity check；提交后 **jsDelivr 缓存刷新** |
| **slbjbw/vpngate-jp-sub** | TCP粗筛+校验 | CSV 拉取**守卫**（行数不足中止）；**TCP 连接粗筛**（快速剔死节点）；**fail-closed**（存活不足保留旧文件）；`mihomo -t` 语法校验；`workflow_dispatch` 国家输入；运行 Summary |
| **lzpyyy/vpngate-jp-sub** | mihomo真测活（最强） | mihomo **版本+SHA256 完整性校验**；**真实数据面测活**（TLS 握手 + 出口 IP/ISP/国家核验）；**纯净度过滤**（剔除机房 IP、套娃商业 VPN，家宽/备胎分级）；`status.json` 可观测；`--keep-on-empty` 宁缺毋滥 |

## 二、集成方案：纵深防御流水线

成本从低到高、安全从弱到强，**任一级不过都 fail-closed、不覆盖旧文件**：

| 步骤 | 来源 | 动作 | 失败后果 |
|------|------|------|----------|
| 1 | slbjbw | 拉取 VPN Gate CSV，行数 ≤10 中止 | 中止，不产出 |
| 2 | lzpyyy | 下载 mihomo，SHA256 校验 | 校验失败中止 |
| 3 | maryking520 | 按固定 SHA 拉上游 `build_clash.py` | 拉取失败中止 |
| 4 | maryking520+slbjbw | `build_clash.py --tcp-only --country --top-n` 构建原始池 | 构建失败中止 |
| 5 | slbjbw | `filter_alive.py` TCP 粗筛，`--min-keep` 不足 | **保留旧文件**，不覆盖 |
| 6 | lzpyyy | `verify_jp_pool.py --in 预筛文件` 真测活（TLS+出口核验+纯净度+分级） | `--keep-on-empty` 保留旧文件 |
| 7 | slbjbw | `mihomo -t` 语法校验 | 校验失败中止 |
| 8 | maryking520 | Sanity check（proxy-groups / 节点数≥2） | 中止 |
| 9 | 三家共性 | diff 无变化则跳过提交 | 跳过 |
| 10 | maryking520+slbjbw | jsDelivr 刷新 + 运行 Summary | 忽略失败 |

## 三、目录结构

```
~/young_work/2026/luban/
├── README.md                          # 本文件：集成说明
├── workflows/
│   └── refresh-vpngate.yml            # 集成后的 GitHub Actions 工作流
├── scripts/
│   ├── build_clash.py                 # 来自上游 erick-hj010（构建原始池）
│   ├── filter_alive.py                # 来自 slbjbw（TCP 连接粗筛，fail-closed）
│   └── verify_jp_pool.py              # 来自 lzpyyy（mihomo 真测活）【集成版，见下】
├── config/
│   └── jp-home-merge.yaml             # 来自 lzpyyy（本机/手机：机场前置+家宽合并）
└── status.json                       # 测活状态（运行时生成，附样例）
```

## 四、集成版对 verify_jp_pool.py 的改动

为让三家优点**真正分层、不冗余**，对 lzpyyy 原脚本做了两处最小扩展：

1. **`--country`**：原脚本硬编码 `--country JP`，现可透传，让国家输入端到端生效
2. **`--csv`**：可直接指定已下载的 CSV，避免重复拉取
3. **`--in`**：传入已构建/预筛的 YAML 直接测活，**跳过内部 `build_clash.py` 重建**——这样 `filter_alive.py` 的 TCP 粗筛结果被真正利用，不重复劳动

原脚本其余逻辑（并发测活、纯净度过滤、分级、`--keep-on-empty`）保持不变。

## 五、如何使用

### A. 作为 GitHub Actions（推荐）
把 `workflows/refresh-vpngate.yml` 放进你的仓库 `.github/workflows/`，`scripts/` 三个脚本一并提交。
- 默认每 3 小时第 17 分钟自动运行
- 支持 `workflow_dispatch` 手动触发，可输入 `country`（如 `JP` 或 `JP,KR`）和 `top-n`
- 产出 `vpngate-jp.yaml`（订阅）+ `status.json`（状态），提交后 jsDelivr 自动刷新

### B. 本地手动跑（需境外出口）
```bash
cd ~/young_work/2026/luban
# 1. 准备 mihomo（Linux amd64）
# 2. 拉 CSV
curl -fsSL https://www.vpngate.net/api/iphone/ -o vpngate.csv
# 3. 构建 + 粗筛 + 真测活
python3 scripts/build_clash.py --csv vpngate.csv --country JP --top-n 30 --tcp-only --out raw.yaml
python3 scripts/filter_alive.py --in raw.yaml --out filtered.yaml --timeout 4 --attempts 2 --min-keep 4
python3 scripts/verify_jp_pool.py --mihomo ./mihomo --in filtered.yaml --out vpngate-jp.yaml --status status.json --keep-on-empty
```

### C. 本机/手机导入
用 `config/jp-home-merge.yaml`：把 `proxy-providers.airport.url` 的 `<填入你的机场订阅链接>` 换成你的机场订阅，导入 Clash Verge Rev / FlClash，选「🎯 仅日本纯家宽(自动-宁断不串)」。**切勿把含真实机场链接的文件传回公开仓库。**

## 六、关键约束

- **VPN Gate 节点全是 OpenVPN，国内裸连握手会被干扰**——必须经境外前置发起握手。Actions runner 在海外，直跑即可；本机测试需 `--front-proxy` 指向境外出口。
- **纯净度纪律**：志愿者家宽仅适合地区侦察/查资料/低敏感测试，**重要账号、银行支付切勿走志愿者节点**。
- **fail-closed**：任一级存活不足都保留上一份可用文件，绝不用坏池子覆盖好池子。
- **无密钥入库**：本工具不含任何机场订阅链接/密码，仅公开节点池与脚本。
