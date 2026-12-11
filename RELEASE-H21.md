# RELEASE-H21 — 新版 Xray 配置预检 `.json` 扩展名兼容热修复版

- 兼容握手 / Tag：`3.4.10-h21` / `v3.4.10-h21`
- 产品 SHA-256：`d8b39738c5b2627bdf46630bc8edf7ce130b41b2cdfa216f3034c7e1a44fbece`
- 上一公开版：`v3.4.10-h20`（`4f781c66b7d40721281db85f3f66471643c6cf690f60e8e43bb8664a60a92be6`）
- 详细变更见 [CHANGELOG.md](./CHANGELOG.md)。

**指定 stable 有界验证（2026-12-09）**：验证对象为 Xray `26.11.9`、Linux amd64。已验证产品 `install_xray` 真实下载及安装、`26.3.27 → 26.11.9` 二进制更新，以及 VLESS WS+TLS 产品生成配置校验、真实客户端—服务端—HTTP 数据面和隔离安装生命周期。数据面夹具在断网容器的回环接口使用公网形态地址，保留回环拒绝断言；不代表真实公网连通性测试。未覆盖其它架构、其它协议或现有生产部署的在线更新。CI 核心仍固定 `26.3.27`；stable 日后变化须重新评估，以上不是全量兼容保证。

卸载锁失败时保留核心配置、数据库/分流规则、WARP 配置及凭据，并返回非零。锁前服务、cron 和站点清理可能已执行；自动停服标记 `.singbox-stopped-empty` 与站点归属记录 `webroot-placeholder.meta` 属故意清理的状态，不在保留承诺内。

## 修复内容

1. **Xray 配置预检暂存文件扩展名兼容（`Xray 26.11.9+` / Alpine BusyBox）**：
   - 此前 `generate_xray_config` 使用 `mktemp "$CFG/config.json.new.XXXXXX"` 创建临时文件，随后执行 `xray run -test -format json -c "$stage"`。在新版 Xray（实测 `Xray 26.11.9`）中，即使传了 `-format json`，`main/confloader/external` 仍拒绝非 `.json` 扩展名路径（`unsupported config file extension`），导致全新安装与配置重建失败。
   - 同时 BusyBox `mktemp`（Alpine）不支持 `--suffix=.json`，且要求模板必须以 `XXXXXX` 结尾。
   - H21 改为在 `$CFG` 下创建 `0700` 隐藏暂存目录 `(umask 077 && mktemp -d "$CFG/.config.json.stage.XXXXXX")`，在其中生成 `config.json` 完成 `jq empty` 与 `xray run -test` 后原子 `mv -f` 替换 `$CFG/config.json` 并清理暂存目录。
2. **Sing-box 暂存路径对称加固**：
   - `generate_singbox_config` 同步改为 `(umask 077 && mktemp -d "$CFG/.singbox.json.stage.XXXXXX")` + `singbox.json` 预检与原子替换。
3. **测试防回归**：
   - `tests/test-h16-audit-fixes.sh` 中的 `install_fake_xray` 新增对 `-c` 路径 `.json` 扩展名的校验以及 `.config.json.stage.*` 清理断言。

## 候选期交叉复核补强（同属 H21，未单独发版）

本轮 H21 候选在发布前经异构模型只读对抗复核，另修三处同类缺陷：

1. **空产物 fail-open 收口**：`jq empty` 对空文件返回 `0`（零文档视为合法），因此"渲染/合并失败但退出码被吞"时会放行空配置。两个生成器现显式拒绝空产物（`[[ -s ]]`），且 `generate_singbox_config` 的 `jq` 合并管道单独检查退出码（该函数以 `|| _sb_rc=$?` 调用，函数体内 `errexit` 被抑制，普通命令失败不会自动中断）。
2. **发布前 `0600` 硬校验**：`chmod 600` 失败不再被 `|| true` 吞掉，改为清理暂存目录并保留原配置，避免带凭据的配置以默认 umask 权限落到可遍历的 `$CFG`。
3. **测试假绿修正**：`F2` 的残留断言原先把两个 glob 传给同一条 `ls`，只要有一个 glob 未匹配 `ls` 就返回非零，前置 `!` 会把它翻成通过（实测可复现假绿）；现拆成两条独立断言，并补"成功路径无残留"与"空产物被拒绝"两条回归断言。

## 候选期复核遗留项合入（同属 H21，未单独发版）

配置发布事务的以下 5 项补强已全部合入：

1. **中断残留暂存目录（5.1）**：`SIGKILL`/断电时 `trap` 无法执行，`0700` 暂存目录会残留。新增 `_reap_stale_stage_dirs`，在**持有该生成器发布锁之后**回收同名模式的残留目录——持锁期间同一生成器不可能并发，故命中即必为上次异常终止的遗留；且只删目录、不删普通文件。
2. **目录型发布目标（5.2）**：`mv -f src dst` 在 `dst` 已是目录时会把配置**搬进**目录并返回 `0`（静默停在旧配置）。新增 `_atomic_publish_config` 在发布前用 `[[ -d "$dst" ]]` 显式拒绝（跟随符号链接）。刻意不用 `mv -T`：旧版 Alpine BusyBox 不保证支持，`先判后搬` 语义等价且无支持矩阵依赖。
3. **卸载与生成器并发（5.3）**：`do_uninstall` 的递归删除改为与两个生成器共用 `.reload-apply.{xray,singbox}.lock` 发布锁，并按全局锁序再取得流量/数据库锁，在删除前显式清理暂存目录；任一锁获取失败即保留配置并返回失败；清理后保留配置目录及 flock 文件，避免删除并发写者使用的锁路径。
4. **静态不变量缺口（5.4）**：`scripts/check-static-invariants.py` 由 8 项升至 9 项，新增 **INV-9「配置发布事务」**：暂存必须落在 `.<name>.json.stage.XXXXXX` 目录且文件名以 `.json` 结尾、必须显式判空、必须经 `_atomic_publish_config` 发布、发布前 `chmod` 必须硬失败、必须持锁回收废弃暂存、`do_uninstall` 必须共享两把发布锁。`tests/test-h19-audit-regression.sh` 新增 M11 对上述每种回归形态做**定向反假绿变异自检**（9 个变异体 + 1 条未变异对照），确保 INV-9 不是空门禁。
5. **CI 固定核心覆盖盲区（5.5，采用备选 b）**：`PINNED_XRAY_VERSION` **维持 `26.3.27`**。候选期 `installer-e2e` 在 `26.11.9` 下第 3 组失败（`not ok 3 - real Xray data plane did not return nonce`），而同一候选在 `26.3.27` 下 10/10 全通过，因此本轮不抬升 pin；该类回归改由 `tests/test-h16-audit-fixes.sh` 的严格桩（`install_fake_xray` 对无 `.json` 扩展名的 `-c` 直接 `rc=23`）加 2 条敏感性断言在单元层持续证伪。
   - **归因更正（2026-12-04 根因复核）**：候选期把该失败记为「`Xray 26.11.9` 与本产品生成的 server 配置**真实数据面不兼容**」——**该结论不成立，已撤回**。复核结论分两层：①该 E2E 失败的原因是 `26.11.9` 起 `freedom` 出站新增默认 `finalRules`，拦截**非公网目标**，而 `installer-e2e` 的靶机是 loopback/TEST-NET——属**靶机选型造成的夹具假象**，产品 `vless-ws+tls` 完整形状在 `26.11.9` 上实测 **PASS**；②候选期四臂归因实验**不能支撑**原「不兼容」结论，但并非四臂全部无效（2026-12-09 口径收窄）：**仅臂 C**（以 `tlsSettings.allowInsecure` 替代 pin）**无效**——该字段自 `26.3.27` 起已被移除，客户端配置加载即失败、从未启动；臂 A（pin）、臂 B（pin + `alpn`）与臂 D（`26.11.9` server + 已验证可用的 `26.3.27` client）客户端实际已运行（客户端日志可见 `accepted`），其失败均由 ① 的默认 `finalRules` 拦截靶机解释（根因复核以固定 `26.3.27` client 复现臂 D 并命中 `target blocked by a finalrule`），故不能据此「排除测试夹具」或「排除 TLS pin / ALPN」。根因复核修复夹具时另发现自签证书仅 `CN=localhost`、缺 SAN，会被 Go 1.26+ 拒绝，后续夹具须一并规避。已测回环目标在两版上均由产品路由层拦截，且一个公网目标在 `26.11.9` 下 PASS；该结果不保证其它目标行为一致，产品 CIDR 未覆盖所有保留网段（例如 `192.0.2.0/24`），详见 USAGE §1.1。面向使用者的说明见 [USAGE.md](./USAGE.md) §1.1。
   - **pin 决策不变**（仍为 `26.3.27`）；但原「不抬 pin」的理由已消失，是否抬 pin 属**独立轮次**，需重跑 L1a–L5。

## 升级说明

`--apply-configs` 只按 `db.json` 里**已有的协议记录**重建配置；空 DB 下它是零操作，也不会创建 systemd/OpenRC 单元。因此按主机现状分三种场景：

### A. 全新安装（DB 中无协议记录）

按 [USAGE.md](./USAGE.md) 的正常安装入口执行（`sudo ./vless-server.sh` → 菜单 `1 安装协议`）。安装入口才会写 DB 记录、创建单元并生成核心配置。

### B. 已有协议记录的既有部署（命中 `unsupported config file extension`）

1. 将 `/usr/local/bin/vless-server.sh` 更新至本版本，并按 [USAGE.md](./USAGE.md) 第 3.1 节核对 SHA-256；
2. 执行 `sudo /usr/local/bin/vless-server.sh --apply-configs`，确认命令成功返回、且 `$CFG/config.json` 已重新生成（`jq empty` 通过、权限 `0600`）；
3. **仅当**第 2 步成功、配置存在、对应单元已注册且未处于 `paused`/F04 停服状态时，才启动服务：Debian `sudo systemctl restart vless-reality`，Alpine `sudo rc-service vless-reality restart`。若第 2 步报错，先按其错误输出排障，不要盲目重启。

### C. 安装中途失败的主机

重跑安装入口（菜单 `1 安装协议`），而不是只跑 `--apply-configs`：后者不会补建单元与 DB 记录。

## 验证边界（本轮实测口径）

- 原生预检（`xray run -test` / `sing-box check`）**仅在对应二进制存在时执行**；缺失时跳过预检直接发布配置。
- 原子替换依赖暂存目录与目标同属 `$CFG`（同一文件系统）；目标被改成目录时会被显式拒绝（5.2），不再静默搬入目录。`$CFG` 跨挂载点变更仍不在本保证范围内。
- 正常返回路径都会清理暂存目录；进程被 `SIGKILL` 或断电中断时可能残留 `0700` 暂存目录（内含 `0600` 配置），**下一次任一配置生成持锁时会自动回收**（5.1），完全卸载也会连带清理。

## 勘误（2026-12-06）

- **提交信息与事实不符**：候选提交 `befc78c`（`release(h21): v3.4.10-h21 — Xray config pre-flight .json extension compatibility hotfix`）的提交信息第 19–21 行写有 `5.5 PINNED_XRAY_VERSION 26.3.27 -> 26.11.9 (both arch SHA-256 verified by download)`，**与事实不符**：该提交及其后所有 H21 提交中 `tests/run-ci.sh` 的 `PINNED_XRAY_VERSION` **始终为 `26.3.27`**（与 H20 `c34f584` 相同），pin 从未抬升。正确口径以本文 §「候选期复核遗留项合入」第 5 项（备选 b，维持 `26.3.27`）为准。
- 该提交已推送至私有 CI 仓，按「不改写已推送历史」原则保留原提交，仅以本勘误更正；产品 `vless-server.sh` 不受影响（`befc78c` 时产品 SHA-256 为 `5337829e918a82f265e48c01e2b1ce5d1b7c12946661c1bc7b508a2f01500faf`，为历史值；当前候选 SHA-256 以文首为准）。

卸载补充：无证书且按全局锁序取得两把配置发布锁及流量、数据库锁后，清除订阅令牌、分享链接及其它残留；保留所有 `*.lock.flock` 文件 inode 与其它锁目录，本次取得的锁目录在结束时释放。清理后复查仍有非锁残留时，先释放全部锁再返回失败，不显示卸载完成。有证书时维持既有保留行为。任一锁获取失败时释放已取得的锁、保留配置并返回失败；此前已尝试停止服务并删除服务单元，需重新执行卸载完成清理。
