import Foundation

/// Gate for deciding whether an audio frame should be forwarded.
public protocol AudioFrameGate: Sendable {
    func shouldForward(frameIndex: Int, timestamp: TimeInterval) -> Bool
}

/// A gate that forwards every frame and adds no timing assumptions.
public struct PassthroughAudioFrameGate: AudioFrameGate, Sendable {
    public init() {}
    public func shouldForward(frameIndex: Int, timestamp: TimeInterval) -> Bool { true }
}
