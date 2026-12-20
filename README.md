# VoxKey

macOS 26 简体中文语音输入工具。使用 Xcode 26 和 XcodeGen 开发。

## 使用

1. 在「模型服务」分别配置语音转写和文本处理服务。当前内置豆包语音识别与 DeepSeek 文本处理，可添加多个服务配置并分别选择当前使用项。豆包需要火山引擎 API Key 和资源 ID；DeepSeek 需要 API Key，默认模型为 `deepseek-flash`。连接验证会发起短请求并消耗少量额度。
2. 在「概览」用内置样音测试听写，或允许麦克风后试用真人录音。自动写入需要在系统设置中允许辅助功能。优先通过辅助功能写入，失败时尝试模拟粘贴并恢复原剪贴板。焦点变化或未授权时保留结果供恢复。录音使用黑色胶囊、十五根实时音量条以及取消和完成按钮，处理时切换为加载条。
3. 在「快捷键」分别设置语音听写、快速问答和翻译为英文。默认按住说话，松开结束，也可切换为再按一次结束。单次最长 180 秒。
4. 在「技能」设置全局提示词，或添加场景、修改提示词、选择一个或多个应用并开启。根据转写完成、进入润色时的前台应用选择一个已开启且提示词非空的场景。没有匹配时使用全局技能。两者均未生效时直接输出识别原文。快速问答和翻译也使用所选文本处理服务。

「语音输入」里的豆包识别默认使用速度优先模式，适合中英文，录音时同步识别，收到结束确认后才处理正文。其他语种或更看重识别准确率时可切换到准确率优先模式。启用全局技能、问答或翻译时，停录后可能向 DeepSeek 发送一次不含密钥和正文的 HEAD 请求来预热连接。

「语音输入 → 听写润色」可设置短句阈值（0–50）。默认少于 5 字的听写直接输入转写原文，跳过全局和场景技能。字数不计空白和标点，达到阈值时按原技能设置处理。设为 0 关闭跳过。翻译和快速问答不受影响。

音频和自定义词典热词会发送给当前选定的语音转写服务。实际执行润色、快速问答或翻译时，识别文本会发送给当前选定的文本处理服务。调用会消耗对应服务额度。API Key 和服务设置以本地 JSON 保存在当前用户的 `~/Library/Application Support/VoxKey/ai-services.json`，文件权限限制为当前账户；新版首次打开模型服务或使用语音功能时，会将旧版豆包密钥迁移到此文件，并删除旧钥匙串条目。服务调用失败时可复制识别原文或重试。

## 构建和验证

运行 `xcodegen generate` 后用 Xcode 打开 VoxKey.xcodeproj 并运行。本机 Debug/Release 构建固定使用 FocusKey 的 20 年自签名代码签名证书（SHA-1 指纹 `23997C9C3CE745AC73838DD2B6870B743785B492`），以保持稳定的辅助功能授权身份；首次从 ad-hoc 签名迁移到此证书后，需在系统设置中重新授权一次。该证书不属于 Apple Developer ID，也未经过 Apple 公证，适用于本机安装测试。

```sh
mkdir -p build
swiftc Sources/VoxKey/Models/{AIServiceSettings,Skills}.swift Sources/VoxKey/Services/{LegacyKeychainCredential,TextAction,SpeechConnectionValidator}.swift Tests/SkillsCheck.swift -o build/SkillsCheck
build/SkillsCheck
```
