# VoxKey

macOS 26 简体中文语音输入工具。使用 Xcode 26 和 XcodeGen 开发。

## 使用

1. 在「AI 服务」保存火山引擎语音识别 API Key 和资源 ID，点「验证连接」发送内置中文样音。通过本机 Codex CLI 登录 ChatGPT。VoxKey 不读取登录令牌。
2. 在「概览」用内置样音测试听写，或允许麦克风后试用真人录音。自动写入需要在系统设置中允许辅助功能。优先通过辅助功能写入，失败时尝试模拟粘贴并恢复原剪贴板。焦点变化或未授权时保留结果供恢复。录音使用黑色胶囊、九根实时音量条以及取消和完成按钮，处理时切换为加载条。
3. 在「快捷键」分别设置语音听写、快速问答和翻译为英文。默认按住说话，松开结束，也可切换为再按一次结束。单次最长 180 秒。
4. 在「技能」设置全局提示词，或添加场景、修改提示词、选择一个或多个应用并开启。根据开始听写时的前台应用选择一个已开启且提示词非空的场景。没有匹配时使用全局技能。两者均未生效时直接输出豆包原文。快速问答和翻译独立处理。

音频和自定义词典热词会发送给豆包。启用技能时将识别文本和选定提示词发送给 ChatGPT，问答和翻译也会发送识别文本。调用会消耗对应服务额度。密钥保存于系统钥匙串，设置保存在本机。ChatGPT 失败时可复制原文或重试。

## 构建和验证

运行 `xcodegen generate` 后用 Xcode 打开 VoxKey.xcodeproj，设置签名并运行。

```sh
mkdir -p build
swiftc Sources/VoxKey/Models/Skills.swift Sources/VoxKey/Services/{CodexAuthentication,TextAction,SpeechConnectionValidator}.swift Tests/SkillsCheck.swift -o build/SkillsCheck
build/SkillsCheck
```
