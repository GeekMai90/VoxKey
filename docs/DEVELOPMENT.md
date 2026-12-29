# VoxKey 开发、调试、测试与发布手册

本文档提供完整的本地开发闭环、测试命令、日志排障与正式发布流程。

---

## 1. 环境要求

- **macOS**：26.0+（Apple Silicon 或 Intel）
- **Xcode**：Xcode 26+（Swift 6.0 工具链）
- **XcodeGen**：用于从 `project.yml` 生成 `VoxKey.xcodeproj`（CI 固定版本 `2.45.2`）

---

## 2. 本地构建与安装测试

### 2.1 生成工程
`VoxKey.xcodeproj` 不纳入 Git 管理。首次拉取代码，或增删文件、修改 `project.yml` 后执行：

```bash
xcodegen generate
```

### 2.2 编译验证（仅验证编译，不签名）
```bash
xcodebuild -project VoxKey.xcodeproj -scheme VoxKey -configuration Debug \
  -derivedDataPath /tmp/VoxKeyDerivedData CODE_SIGNING_ALLOWED=NO build
```

### 2.3 本机签名 Release 并安装到 `/Applications/VoxKey.app`
维护者本机装有 20 年自签名证书 `VoxKey Release Code Signing`（SHA-1: `09C9174E22FCF8BD8609BFF9117DDF38B9C837ED`，已配置在 `project.yml`）。**务必用此签名安装**，否则 macOS 辅助功能与麦克风授权会失效：

```bash
xcodebuild -project VoxKey.xcodeproj -scheme VoxKey -configuration Release \
  -derivedDataPath /tmp/VoxKeyDerivedData build

osascript -e 'tell application "VoxKey" to quit' 2>/dev/null || true
sleep 1
pkill -x VoxKey 2>/dev/null || true
rm -rf /Applications/VoxKey.app
ditto /tmp/VoxKeyDerivedData/Build/Products/Release/VoxKey.app /Applications/VoxKey.app
open /Applications/VoxKey.app
```

验证安装后的签名身份：
```bash
codesign -dvv /Applications/VoxKey.app 2>&1 | grep -E "Executable|Identifier|Authority|TeamIdentifier"
```

---

## 3. 测试与自检

### 3.1 完整回归测试脚本
```bash
bash Tests/run_tests.sh
```
当前包含六套自动化测试：
1. `Tests/UpdaterTests.swift`：编译并运行自更新器回归测试（版本比较、清单验签、安全路径与回滚逻辑）。
2. `swift test --package-path Packages/VoxKeyKit`：运行 `VoxKeyKit` 单元测试（含 `VoxKeyKitTests`、`SpeechRecoveryTests`、`ReleaseNotesFormatterTests`、`DictationGuardAndAdvisorTests`、`VoiceCommandTests`，覆盖 CJK 排版、标点裁剪、防跑偏守卫、热词装盒、长录音分段恢复与杂音尾段复核、更新日志清洗、语音指令本地匹配/模板渲染/参数校验/AI 协议与快捷键迁移）。
3. `Tests/SkillsCheck.swift`：编译并运行模式迁移、提示词库、变量装盒、应用/URL/触发词路由、词典排序/作用域、历史恢复判定与概览统计回归测试。
4. `Tests/VoicePanelTests.swift`：验证悬浮胶囊多屏锚点计算、屏幕边界约束与中线磁吸/脱离逻辑。
5. `Tests/SystemMuterTests.swift`：验证录音时系统音量压低/静音恢复、重复清理隔离与慢速淡变回归。
6. `Tests/VoiceCommandAppTests.swift`：验证语音指令持久化与损坏恢复、模型跟随与独立指定、快捷指令解析、AppleScript/Shell 参数隔离与超时错误处理、以及 Mock AI/执行器状态机流程。

推送非纯文档变更到 `main` 分支时，`.github/workflows/ci.yml`（忽略 `**.md` 路径）会自动执行 Debug 编译、上述全部五套测试以及发布工具自检。

### 3.2 发布工具自检与本地隔离打包演练
```bash
python3 Tools/verify-release-assets.py --self-test
SIGN_ID=- bash Tools/package-release.sh --output-dir build/dry-run
for arch in arm64 x86_64; do
  bash Tools/sign-release-manifest.sh dry-run --dmg "build/dry-run/VoxKey-$(awk -F'"' '/MARKETING_VERSION/{print $2}' project.yml)-$arch.dmg"
done
```
> 注意：`SIGN_ID=-` 产出的临时签名 DMG 仅用于打包流程演练，不要直接覆盖本机日常使用的 `/Applications/VoxKey.app`。

---

## 4. 常用排障命令

### 4.1 查看实时/历史系统日志（`OSLog`）

听写硬切可按 `ASR boundary` 查看直接对齐（aligned）、短音频复核（review）和复核成功（verified）。按 `session` 关联。查看 `reason` 区分缺时间戳、时间不一致、无重叠或多处重叠。`expanded=true` 表示本切点唯一一次扩窗复核，`relaxed=true` 表示确认时使用了有限容错。`mismatch` 记录候选数和复核字数，`conflict` 表示两次证据冲突，`reviewFailed` 区分请求失败、完整性异常和金额冲突，`unresolved` 表示最终未能确认。`ASR boundary upload` 中的 `pacing` 是该复核窗口的累计限速等待时间（含调度延迟），不包含发送时间和模型处理时间。实际上传耗时可结合 `audio-path` 同一会话的 `firstSendMs`、`finalMs` 和 `lastSentAgoMs` 排查。日志不写识别内容或音频。复核与备用连接独立。硬切后新段的连接字节数包括 64,000 字节前文，采集字节数与上传队列只计一次。接近上限时检测到较短换气的切点标为 `breath`。润色局部恢复数量记录 `DictationGuard restored local quantity`，整篇回退仍记录 `fallback triggered`。

`ASR boundary ahead` 以 `session`、`segment` 和 `bytes` 关联切点及窗口。`early=true` 表示后台路径，`shared=true` 代表找到同一音频的任务，`reused` 中的 `wait` 是正式路径仍需等待的时间。`retry` 表示后台请求失败后由正式路径补试。不要把后台和正式路径各自的拼接校验日志计作两次上传，实际复核上传见 `ASR boundary upload`。

`Polish overlap started` 的 `source` 区分已定稿字幕（`confirmed`）和分段终稿（`finalSegments`）。长度或内容不同时，`Polish overlap diff` 按复用规则规范化后，仅记录差异区域、字符类型、相同前后缀和变化部分的 Unicode 标量数。差异区域是首尾公共内容之间的整体范围，类型只作排障提示，不参与复用判定。后台任务只在采集结束后才能发起润色。

`Polish HTTP` 与 `Polish model` 用随机 `session`、`job` 和 `early` 关联同一次听写及其提前或正式请求。每次 HTTP 尝试按 `attempt` 编号。连接复用见 `reused`，最后一次网络事务的建连（含 TLS）、TLS、发送、从发送结束到首个响应、接收耗时依次为 `connectMs`、`tlsMs`、`uploadMs`、`firstResponseWaitMs`、`responseMs`。`httpMs` 覆盖整次 HTTP 任务，`Polish model` 的 `totalMs` 覆盖所有兼容重试和解码。非流式接口的首响应时间不能视为首个 token 时间。仅服务明确提供 `timings.predicted_ms` 时记录 `generationMs`，不可用的计时为 -1。上述日志不包含端点、提示词、凭据或正文。

`Polish overlap measured` 的 `actualMs` 为提前任务执行时间与识别尚未结束时间的交集，不含提前任务完成后空等的时间。每次听写的 `audio-path` 结束摘要包含提前任务数 `earlyCount`、未复用数 `discardedCount`（含失败和取消）、实际重叠时间 `polishOverlapMs`。兼容重试不重复计任务数。重叠时间不代表净提速。

`ASR short tail kept` 记录并回当前段的尾音字节数。`ASR integrity review` 表示触发完整性检查，`amount=true` 表示金额异常。复核和并行备用是不同路径，需分别统计。复核日志中 `timing` 标记时间轴是否可用，`phrases` 是分句数。`ASR batch complete` 汇总原始分片数、需要完整性复核的分片数和排队任务数。前段备用胜出后，后续分段仍可能有一次 `reason=upload` 救援。日志不含识别正文和实际金额。

`ASR backup policy` 记录封段后首次检查时的预算。查看 `rolling`、`earliestMS` 和 `limitMS` 可区分中间段宽限、触发下限和最迟检查时间。实际启动还取决于上传和响应状态、语音活动、备用名额及每 200 ms 的检查。查看 `ASR backup started` 的 `segment`（从 0 开始）、`reason`、`afterSeal` 和 `wait` 判断触发点。后续 `ASR backup upload complete` 的 `pacing` 为实际主动等待总量，连接失败时可能没有此行。`ASR race completed` 记录获胜连接。提前润色使用 `voice-performance` 下的 `Polish overlap` 日志，区分 started、reused、discarded、failed。临时字幕不再使用定时器发起请求。复用日志的 `kind=exact` 表示原文逐字节一致，`kind=formatting` 表示仅有允许的排版差异。丢弃日志的 `reason` 区分正文长度或内容变化（length、content）、路由后原文变化（routing）、目标进程、模式、提示词、模型、词表或上下文变化（target、mode、prompt、service、vocabulary、context）、不满足提前处理条件（unsafe）、终稿护栏拦截（guard）及取消（cancelled）。只记录分类和耗时，不记录文本差异本身。`lead` 是正式接手时已提前运行的时间，不等于实际节省量。历史中的润色耗时只包含正式处理阶段的等待，比较整体体验以 `totalMs` 为准。

`audio-path` 的 `hedged=true` 表示启动过备用，`backupStarts`、`backupWins`、`backupCancelled`、`backupFailures`、`bothFailed` 分开记录结果。取消包括主路先胜及整次取消。按 `dictation session=` 可查首次实时听写的 `success` 和 `totalMs`。相邻字幕更新间隔包含自然停顿，不能直接当作网络卡顿。额外发送量包含备用回放、主路重叠前文、自动补传与复核，按本地发送成功计数，不能推算费用。

用 `python3 Tools/dictation-report.py` 只读汇总历史，可加 `--since YYYY-MM-DDTHH:MM:SS` 按本地安装时间划分。只统计存在首次实时听写明细的记录，区分转写成功、出文及已确认上屏。累计处理等待截至第一次出文，排除用户思考和手动操作的间隔。未保存历史、旧版记录、主动取消及只存在重试的记录不进入首次成功率分母。只计入成功复用的重叠时间也不能等同实际净节省。

固定录音回归使用未入库的 `build/DictationRegression/fixtures.json`，数组元素包含历史记录 `id` 和原 WAV 的 `sha256`。以 `VOXKEY_RECORDING_FIXTURES="$PWD/build/DictationRegression/fixtures.json" swift test --package-path Packages/VoxKeyKit --filter RecordingRegressionTests` 启用。若清单存在而音频过期或已变更，测试报错。不开启时只执行普通离线测试。回放按 100 和 128 毫秒两种分包，比较原始字节顺序与重叠，替身不提供云端转写结果。否定、日期、金额及缺句另由 `TranscriptIntegrityTests` 等验证。

```bash
# 查看过去 1 小时音频采集、队列峰值与 WebSocket 握手/发送耗时（定位识别慢或弱网问题首选）
/usr/bin/log show --predicate 'subsystem == "com.geekmai.VoxKey" && category == "audio-path"' --last 1h --style compact

# 查看过去 1 小时上屏相关日志（定位某应用无法自动上屏或自动发送被拦截首选）
/usr/bin/log show --predicate 'subsystem == "com.geekmai.VoxKey" && category == "text-insertion"' --last 1h --style compact

# 查看语音性能、分段恢复与文本/问答处理耗时日志
/usr/bin/log show --predicate 'subsystem == "com.geekmai.VoxKey" && category == "voice-performance"' --last 1h --style compact

# 查看全部 VoxKey 日志
/usr/bin/log show --predicate 'subsystem == "com.geekmai.VoxKey"' --last 30m --style compact
```

### 4.2 应用内一键诊断与错误日志
- 打开主窗口「**设置 → 故障日志**」：
  - 点击「**一键诊断**」可在本地生成并复制脱敏环境诊断报告（涵盖版本、系统、权限、安全输入、当前麦克风、快捷键、服务名称、待恢复历史数、录音占用与词典统计，不含任何密钥或正文）。
  - 在「查看错误日志 → 语音指令未命中」查看最近 20 条未命中的时间、原因与转写原文，可单独清空。安全输入会话不记录，内容不进入一键诊断。
  - 点击「**查看错误日志**」可查看并复制 `~/Library/Application Support/VoxKey/failures.log`。

### 4.3 查看最近听写历史与上屏状态
```bash
python3 -c '
import json, os
p = os.path.expanduser("~/Library/Application Support/VoxKey/history.json")
data = json.load(open(p))
for item in data[:10]:
    print(item.get("target"), "|", item.get("insertion"), "|", item.get("failure", ""), "|", item.get("output", "")[:30])
'
```

---

## 5. 正式发布流程

1. 在 `project.yml` 更新 `MARKETING_VERSION`（严格 `X.Y.Z`）与 `CURRENT_PROJECT_VERSION`。
2. 在 `docs/releases/vX.Y.Z.md` 按 [`docs/RELEASE_NOTES_GUIDE.md`](RELEASE_NOTES_GUIDE.md) 撰写面向用户的本版本发布说明（避免工程术语，应用内更新窗口会自动渲染 Markdown 并过滤下载与校验区块）。
3. 合并改动到 `main` 分支并推送。
4. 创建并推送对应版本标签（例如 `git tag v0.2.6 && git push origin v0.2.6`）。
5. GitHub Actions（`.github/workflows/release.yml`）按两阶段自动发布：
   - **verify**：执行完整测试、发布工具自检、无密钥干跑以及临时自签名证书的干净 Mac 验签与 Updater 干跑；
   - **publish**（受保护 `release` 环境）：分别为 `arm64` 和 `x86_64` 生成 DMG、`.dmg.sha256` 和 `.manifest.json`。草稿和公开后的 Latest 均须核对标签、提交及六个附件。旧版更新器依赖 GitHub 的单文件摘要选择正确校验值，两个 DMG 都必须有匹配的 API digest。

打包时保留 Release 的 `-O` 优化，链接阶段启用 `DEAD_CODE_STRIPPING`。从同一次构建拆出两种架构，分别执行 `strip -S -x`，再签名和校验，使用 ULMO 压缩镜像。各架构签名清单分别绑定文件名、SHA-256、架构和 appCDHash。包含两种架构的 `.app.dSYM.zip` 在输出目录独立保存，正式流水线验证 UUID 后单独上传至 Actions 构建产物，保留期设为 90 天，不放入 DMG 或 Release 附件。
