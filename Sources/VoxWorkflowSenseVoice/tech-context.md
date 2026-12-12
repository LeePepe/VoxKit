---
layer: VoxWorkflowSenseVoice
owns: ["Sources/VoxWorkflowSenseVoice/**", "Tests/VoxWorkflowSenseVoiceTests/**"]
depends_on: ['VoxCore', 'VoxSpeech', 'VoxLLM', 'VoxWorkflow', 'VoxSpeechSenseVoice']
gate:
  build: swift build --target VoxWorkflowSenseVoice
  test: swift test --filter VoxWorkflowSenseVoiceTests
---

# VoxWorkflowSenseVoice

Optional registration layer for the SenseVoice workflow node and `Preset.hybridSenseVoice`; it does not change the core workflow registry.
