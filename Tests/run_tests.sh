#!/bin/bash
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/voxkey-verify.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
echo "==> 1. Compiling and running Updater regression tests in $TMP_DIR"
xcrun swiftc -swift-version 5 \
    -target "$(uname -m)-apple-macosx26.0" \
    -parse-as-library \
    "$REPO_ROOT/Sources/VoxKey/Services/Updater.swift" \
    "$REPO_ROOT/Tests/UpdaterTests.swift" \
    -o "$TMP_DIR/UpdaterTests"
codesign --force --sign - "$TMP_DIR/UpdaterTests"
"$TMP_DIR/UpdaterTests"

echo "==> 2. Running VoxKeyKit Swift Package unit tests"
swift test --package-path "$REPO_ROOT/Packages/VoxKeyKit"

echo "==> 3. Compiling and running Mode & Prompt regression tests"
xcrun swiftc -swift-version 6 \
    -target "$(uname -m)-apple-macosx26.0" \
    -module-name VoxKeyKit \
    -emit-module \
    -emit-module-path "$TMP_DIR/VoxKeyKit.swiftmodule" \
    -emit-library \
    -lz \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Text/CJKSpacing.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Text/DictationGuard.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Text/DictationPolishAdvisor.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Text/ReleaseNotesFormatter.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Text/TokenEstimate.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Speech/SpeechAudio.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Speech/SpeechDiagnostics.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Speech/TranscriptIntegrity.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Speech/SpeechBoundary.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Speech/SpeechRecovery.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Speech/SpeechProvider.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Speech/DoubaoSpeechProvider.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Commands/VoiceCommandModels.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Commands/VoiceCommandMatcher.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Commands/VoiceCommandTemplateRenderer.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Commands/VoiceCommandAIProtocol.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Commands/HotKeyMigration.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Commands/ChineseDateTimeParser.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Commands/VoiceCommandStoreCatalog.swift" \
    "$REPO_ROOT/Packages/VoxKeyKit/Sources/VoxKeyKit/Commands/StoreDiscovery.swift" \
    -o "$TMP_DIR/libVoxKeyKit.dylib"
xcrun swiftc -swift-version 6 \
    -target "$(uname -m)-apple-macosx26.0" \
    -parse-as-library \
    -I "$TMP_DIR" \
    -L "$TMP_DIR" \
    -lVoxKeyKit \
    -Xlinker -rpath -Xlinker "$TMP_DIR" \
    "$REPO_ROOT/Sources/VoxKey/Models/AIServiceSettings.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/DictionaryStore.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/HistoryStore.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/OverviewStats.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/Modes.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/PromptLibrary.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/LegacyKeychainCredential.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/SpeechBridge.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/ContextCapture.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/ChatGPTAuthService.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/QuickAskService.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/TextAction.swift" \
    "$REPO_ROOT/Tests/SkillsCheck.swift" \
    -o "$TMP_DIR/SkillsCheck"
codesign --force --sign - "$TMP_DIR/libVoxKeyKit.dylib" "$TMP_DIR/SkillsCheck"
"$TMP_DIR/SkillsCheck"

echo "==> 4. Running voice panel placement tests"
xcrun swiftc -swift-version 6 -parse-as-library \
    "$REPO_ROOT/Sources/VoxKey/Services/VoicePanel.swift" \
    "$REPO_ROOT/Tests/VoicePanelTests.swift" -o "$TMP_DIR/VoicePanelTests"
"$TMP_DIR/VoicePanelTests"

echo "==> 5. Running system volume restoration tests"
xcrun swiftc -swift-version 6 -parse-as-library \
    "$REPO_ROOT/Sources/VoxKey/Services/SystemMuter.swift" \
    "$REPO_ROOT/Tests/SystemMuterTests.swift" -o "$TMP_DIR/SystemMuterTests"
"$TMP_DIR/SystemMuterTests"

echo "==> 6. Compiling and running Voice Commands app integration tests"
xcrun swiftc -swift-version 6 \
    -target "$(uname -m)-apple-macosx26.0" \
    -parse-as-library \
    -I "$TMP_DIR" \
    -L "$TMP_DIR" \
    -lVoxKeyKit \
    -Xlinker -rpath -Xlinker "$TMP_DIR" \
    "$REPO_ROOT/Sources/VoxKey/Models/AIServiceSettings.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/DictionaryStore.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/HistoryStore.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/OverviewStats.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/Modes.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/PromptLibrary.swift" \
    "$REPO_ROOT/Sources/VoxKey/Models/VoiceCommandStore.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/LegacyKeychainCredential.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/SpeechBridge.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/ContextCapture.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/ChatGPTAuthService.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/QuickAskService.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/TextAction.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/TextInsertion.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/FailureLog.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/SoundFeedback.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/HotKeyModels.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/HotKeys.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/Capture.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/SystemMuter.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/RecordingWaveform.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/DictionaryAutoLearn.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/VoicePanel.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/ShortcutsBridge.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/NativeScheduleService.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/GetNoteQueue.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/GetNoteService.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/VoiceCommandExecutor.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/VoiceCommandAIService.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/VoiceCommandDraftBuilder.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/VoiceCommandCoordinator.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/DictationPolishOverlap.swift" \
    "$REPO_ROOT/Sources/VoxKey/Services/Voice.swift" \
    "$REPO_ROOT/Sources/VoxKey/Views/MarkdownContentView.swift" \
    "$REPO_ROOT/Sources/VoxKey/Views/VoiceHUDView.swift" \
    "$REPO_ROOT/Sources/VoxKey/Views/VoiceCommands/VoiceCommandHUDCardView.swift" \
    "$REPO_ROOT/Tests/DictationPolishOverlapTests.swift" \
    "$REPO_ROOT/Tests/VoiceCommandAppTests.swift" \
    -o "$TMP_DIR/VoiceCommandAppTests"
codesign --force --sign - "$TMP_DIR/VoiceCommandAppTests"
"$TMP_DIR/VoiceCommandAppTests"
