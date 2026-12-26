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
