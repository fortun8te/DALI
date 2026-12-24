import Foundation

@MainActor
extension DALIStore {
    var surroundActive: Bool {
        surround && phase == .streaming
            && !Self.surroundPlaysPlainSong(speakers: speakers, surround: surround, streaming: true,
                                            testSound: isTestSoundPlaying)
    }

    /// Test sounds go to each speaker as they are, so a position is only that position.
    var isTestSoundPlaying: Bool { speakerTestPair != nil || circleRunning || roomFader?.sound == .noise }
}

extension RoomSpeaker {
    /// "HomePod Keuken" reads as "Keuken" where space is short.
    var shortName: String {
        let trimmed = name.hasPrefix("HomePod ") ? String(name.dropFirst("HomePod ".count)) : name
        return trimmed.isEmpty ? name : trimmed
    }
}
