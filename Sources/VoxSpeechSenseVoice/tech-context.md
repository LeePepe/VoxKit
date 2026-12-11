---
layer: VoxSpeechSenseVoice
owns: ["Sources/VoxSpeechSenseVoice/**", "Tests/VoxSpeechSenseVoiceTests/**"]
depends_on: ['VoxCore', 'VoxSpeech']
gate:
  build: swift build --target VoxSpeechSenseVoice
  test: swift test --filter VoxSpeechSenseVoiceTests
---

# VoxSpeechSenseVoice

Optional offline SenseVoice adapter. Model downloads and runtime access stay behind injected downloader, filesystem, and sherpa runtime protocols. Apple Speech remains the live preview and quick-release eligibility rail through `HybridWhisperTranscriber`.
