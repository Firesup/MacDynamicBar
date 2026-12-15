import AppKit

/// Value data already broadcast by Music/Spotify. Partial notices never invent track IDs or timing.
struct DesktopPlaybackNotice: Sendable {
  let playing: Bool
  let track: MusicTrack?
  let position: TimeInterval?
  let duration: TimeInterval?

  init?(userInfo: [AnyHashable: Any], source: MusicSource) {
    guard let state = (userInfo["Player State"] as? String)?.lowercased(),
      ["playing", "paused", "stopped"].contains(state) else { return nil }
    playing = state == "playing"
    func seconds(_ key: String, divisor: Double = 1) -> TimeInterval? {
      guard let value = userInfo[key] as? NSNumber, value.doubleValue.isFinite,
        value.doubleValue >= 0 else { return nil }
      return value.doubleValue / divisor
    }
    position = seconds("Playback Position")
    // Music specifies Total Time in milliseconds. Spotify's notification Duration has varied
    // across versions; preserve script-confirmed duration only for the same track instead.
    duration = source == .appleMusic ? seconds("Total Time", divisor: 1000) : nil
    if let title = userInfo["Name"] as? String, !title.isEmpty {
      let id: String?
      if source == .spotify {
        id = (userInfo["Track ID"] as? String).flatMap { $0.hasPrefix("spotify:track:") ? $0 : nil }
      } else if let persistentID = userInfo["PersistentID"] as? NSNumber {
        id = String(format: "%016llX", persistentID.uint64Value)
      } else {
        id = nil
      }
      track = MusicTrack(title: title, artist: userInfo["Artist"] as? String ?? "",
        album: userInfo["Album"] as? String ?? "", id: id)
    } else {
      track = nil
    }
  }
}

extension MusicTrack {
  func matchesPlaybackNotice(_ incoming: MusicTrack) -> Bool {
    if let id, let incomingID = incoming.id { return id == incomingID }
    return title == incoming.title && artist == incoming.artist && album == incoming.album
  }
}

/// A snapshot from the running player, with timing in seconds for either source.
struct LockedPlaybackMetadata {
  let track: MusicTrack
  let playing: Bool
  let duration: TimeInterval?
  let position: TimeInterval?
  let artworkURL: String?

  init?(_ result: ScriptResult, source: MusicSource) {
    let value = result.value
    guard result.errorCode == nil,
      let state = value.atIndex(1)?.stringValue, state == "playing" || state == "paused",
      let title = value.atIndex(2)?.stringValue, !title.isEmpty,
      let id = value.atIndex(5)?.stringValue, !id.isEmpty else { return nil }
    track = MusicTrack(
      title: title, artist: value.atIndex(3)?.stringValue ?? "",
      album: value.atIndex(4)?.stringValue ?? "", id: id)
    playing = state == "playing"
    let rawDuration = value.atIndex(6)?.doubleValue ?? 0
    duration = rawDuration.isFinite && rawDuration > 0
      ? rawDuration / (source == .spotify ? 1000 : 1) : nil
    let rawPosition = value.atIndex(7)?.doubleValue
    position = rawPosition.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    artworkURL = source == .spotify ? value.atIndex(8)?.stringValue : nil
  }
}
