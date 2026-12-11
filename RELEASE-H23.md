# RELEASE-H23 — 卸载快捷命令清理回归修复版

- 兼容握手：`3.4.10-h23`（脚本 `readonly VERSION="3.4.10-h23"`）
- 产品 SHA-256：`f706d7079ca03062a628853f557a2d8578ef06579014da4e42313b20f8916b06`
- 上一版：`3.4.10-h22`（`0d2637523d6aa7c29a10ce839df7d8f339e880beecafe5aba7d37da4afd35b1f`）
- 详细变更见 [CHANGELOG.md](./CHANGELOG.md)。

**发布状态**：本版为私有测试分支上的文档-版本-哈希对齐轮次，**未做公开发布、未推送 tag**；上一版 `3.4.10-h22` 的发行说明见 [RELEASE-H22.md](./RELEASE-H22.md)。面向使用者的说明见 [USAGE.md](./USAGE.md) §10「完全卸载」与 §11 验收基线。

为让快捷命令清理「失败可见」，`6761238`（当时 VERSION 仍为 `3.4.10-h21`）把单条 `rm -f a b c d 2>/dev/null` 改成逐路径循环，并给每个路径加了存在性前置判断；`813176e` 随后把版本抬到 `3.4.10-h22`，逻辑未变，因此该逻辑**进入了 H22 制品**。这层前置判断在隔离测试环境里跳过了 `/usr/bin/vless` 这一项的删除，导致该快捷命令残留。H23 去掉前置判断，改为「无条件尝试删除 + 删后复查」——`rm` 本身返回非零、或删后复查仍存在（含悬空符号链接）才计失败。

> **对真实主机的影响（结论先说）**：在路径状态稳定、权限正常且无路径重映射时，`/usr/bin/vless` 要么存在（前置判断为真，删除照常执行）、要么不存在（本无内容可删），两条路径的结果与 H23 一致。因此该缺陷**本次只在路径被重映射的隔离夹具中复现**；据此判断，**权限正常、路径稳定的 H22 生产节点无需仅为本修复升级**（若环境曾出现卸载残留，应先按失败清单与权限排查，再决定是否换用本版）。

## 回归与修复

1. **缺陷形态（H22，`f0e56d9`）**：逐路径循环外层多了一层 `[[ -e "$_shortcut_path" || -L "$_shortcut_path" ]]`，只有前置判断为真才执行删除与复查：

   ```bash
   for _shortcut_path in /usr/local/bin/vless /usr/local/bin/vless.sh /usr/local/bin/vless-server.sh /usr/bin/vless; do
       if [[ -e "$_shortcut_path" || -L "$_shortcut_path" ]]; then
           if ! rm -f "$_shortcut_path" 2>/dev/null || [[ -e "$_shortcut_path" || -L "$_shortcut_path" ]]; then
   ```

2. **回归机理**：`rm -f` 本身幂等、对缺失路径静默，因此前置判断对真实主机的行为没有任何收益，只多出一个 TOCTOU 窗口（判断与删除之间路径状态可能变化）。真正致命的是它把「是否删除」交给**未映射的真实路径**：项目自带的 `tests/test-webroot-ownership.sh` 用 `rm()` 函数覆写把 `/usr/bin/vless` 映射到隔离根 `$WORK_ROOT/root/usr-bin/vless`，而前置判断查的是真实 `/usr/bin/vless`——隔离环境里它不存在 → `/usr/bin/vless` 这一项的删除被跳过 → 夹具内的隔离快捷命令残留 → 断言 `FAIL: uninstall left isolated shortcut` 失败。

3. **H23 修法**：删除不再有前置判断，每个路径都无条件走一次 `rm -f`；仅当 `rm` 返回非零**或**删后复查仍存在（`-e` 或悬空 `-L`）才计入 `_shortcut_left`，末尾汇总清单并返回非零：

   ```bash
   for _shortcut_path in /usr/local/bin/vless /usr/local/bin/vless.sh /usr/local/bin/vless-server.sh /usr/bin/vless; do
       if ! rm -f "$_shortcut_path" 2>/dev/null || [[ -e "$_shortcut_path" || -L "$_shortcut_path" ]]; then
           [[ -n "$_shortcut_left" ]] && _shortcut_left+=$'\n'
           _shortcut_left+="$_shortcut_path"
       fi
   done
   ```

4. **保留的 H22 语义**：失败可见性、清单汇总、非零返回，以及「待处理标记只在快捷命令也已清理后才移除」全部不变；本次只删掉那层前置判断，失败路径仍保留合法标记供下一次卸载重试。

## 发现路径

- 该回归由 QA 流程 **L4b（隔离命名空间 E2E）**发现，不是 U2 CI。
- U2 CI 的容器 runner 对 `webroot-e2e` 是**条件跳过**（日志为 `::warning::`，不是失败），流水线此时仍显示绿色；因此**本次 U2 运行不会通过该用例发现这个回归**（是「未执行」，不是「已通过」——回归由 L4b 补出）。
- 三次实验（专用测试主机，`tests/run-ci.sh webroot-e2e`）：
  1. 基线 `9343392`（H21）→ **PASS**；
  2. `f0e56d9`（H22）→ **FAIL**（`FAIL: uninstall left isolated shortcut`）；
  3. 在 `f0e56d9` 上应用 H23 修法后重跑 → **PASS**。
- 三次实验把差异锁定在快捷命令清理这一段，与 H22 其余改动（`.uninstall.pending` 标记、`certs/` 排除、定向残留复查）无关。

## 影响面

- **仅卸载快捷命令清理**：`do_uninstall` 中那一个 `for` 循环的判定方式；其余卸载步骤、清理顺序与锁语义均未改动。
- **已正常安装的主机行为不变**：`rm -f` 幂等，在路径状态稳定、权限正常时，无条件尝试删除与「存在才删」对真实路径的结果相同；权限异常或判断与删除之间发生竞态时，两版行为都可能偏离上述预期，本版不对此作保证。已安装主机使用本版无需任何额外操作。
- **H22 的 `.uninstall.pending` 可重试语义不变**：标记仍只在快捷命令清理成功后移除，失败仍汇总清单、返回非零并保留合法标记。
- 协议安装、配置生成、在线更新与菜单其它入口均未涉及。

## 验证边界（本轮口径）

**历史受验基线：提交 `8ba20b1`。**最终发布提交的整树门禁另行绑定并在发布时登记； 以下列出的 U2 CI、L1、L4b、L5 结果均绑定 `8ba20b1`。后续文档提交 `a85e10b` 另有其自身 U2 CI run 329 与 L1/L4b/L5 验收记录（内部审计记录，未公开）；这里不把后续提交结果混写成 `8ba20b1` 的证据。

- **U2 CI run 328（commit `8ba20b1`）success**，4 个 step 全部通过：Checkout full history / Install CI dependencies / Verify manifest+hygiene+version bump+static+dual AWK+upgrade / Verify pinned native cores。覆盖 manifest / hygiene / 版本闸门 / 44 文件语法与 ShellCheck / 9 项静态不变量 / `mawk` 与 `gawk` 双引擎 unit（32 脚本 + 变异自检 + 身份校验）/ `stateful-upgrade`（13 断言）/ 固定核心 `xray-e2e`(3/3) / `auth-e2e`(2/2) / `singbox-e2e`(3/3)。
- **L1 控制面预检（`8ba20b1`）PASS**：`SHA256SUMS` 68 文件校验通过、hygiene 扫描 69 个受跟踪文件 0 findings、9 项静态不变量（含 3 个 OpenRC/POSIX heredoc `sh -n`、3 个生成式 bash heredoc `bash -n`）、44 文件 `bash -n`、版本闸门判定「内容未变，无需抬升」。
- **L4b（隔离命名空间 E2E，`8ba20b1`）PASS**：`webroot-e2e` 与 `installer-e2e` 均 `completed without skip`；installer 侧 `10 lifecycle groups; container isolation + real Xray data plane verified`。
- **L5（一次性 LXC，`8ba20b1`）PASS**：Debian real-systemd **18 断言 0 失败**、Alpine real-OpenRC **14 断言 0 失败**；测试容器均按 `EXIT` trap 销毁，`pct list` 与磁盘占用回到基线。
- `webroot-e2e` 与 `installer-e2e` 在 U2 容器 runner 为**条件跳过**（日志 `::warning::`，不是通过），由上一条 L4b 补齐。
- **历史验证（仅作背景，不构成本候选的门禁结论）**：run 322（`2e01b52`）与 run 326（`c00807f`）当时亦 success；产品字节 `f706d707…` 自 `2e01b52` 起未变。
- **证据口径**：产品字节相同、且测试脚本/夹具/依赖不变时，**功能测试**（L4b/L5）结果可作为同一产品的支持证据；但**整树门禁**（manifest / hygiene / 治理契约）必须绑定各自实际运行的提交，**不随产品 SHA 继承** —— 本候选的门禁结论只来自上列 `8ba20b1` 的 run 328 与 L1。
- 本版**未做公开发布、未推送 tag**：`v3.4.10-h23` 这一 tag 目前不存在。
