import AppKit
import SwiftUI

@MainActor
enum LockScreenArtwork {
  static func bestBitmap(_ image: NSImage?) -> CGImage? {
    guard let image else { return nil }
    let largest = image.representations.compactMap { $0 as? NSBitmapImageRep }
      .max { min($0.pixelsWide, $0.pixelsHigh) < min($1.pixelsWide, $1.pixelsHigh) }
    return largest?.cgImage ?? image.cgImage(forProposedRect: nil, context: nil, hints: nil)
  }

  static func pixelSide(_ image: CGImage?) -> Int {
    image.map { min($0.width, $0.height) } ?? 0
  }

  static func catalogImage(
    source: MusicSource, track: MusicTrack, pixels: Int, spotify: SpotifyAccount
  ) async -> NSImage? {
    let url: URL?
    switch source {
    case .spotify:
      guard let id = track.id else { return nil }
      url = try? await spotify.catalogArtwork(for: id)
    case .appleMusic:
      url = await appleMusicArtwork(for: track, pixels: pixels)
    }
    guard !Task.isCancelled, let url, url.scheme == "https",
      let (data, response) = try? await URLSession.shared.data(
        for: URLRequest(url: url, timeoutInterval: 5)),
      (response as? HTTPURLResponse)?.statusCode == 200,
      response.mimeType?.hasPrefix("image/") == true, data.count <= 10 * 1024 * 1024
    else { return nil }
    return NSImage(data: data)
  }

  private static func appleMusicArtwork(for track: MusicTrack, pixels: Int) async -> URL? {
    guard let token = ProcessInfo.processInfo.environment["MINNOW_APPLE_MUSIC_DEVELOPER_TOKEN"],
      !token.isEmpty, !track.album.isEmpty, !track.artist.isEmpty else { return nil }
    let storefront = Locale.current.region?.identifier.lowercased() ?? "us"
    var components = URLComponents()
    components.scheme = "https"
    components.host = "api.music.apple.com"
    components.path = "/v1/catalog/\(storefront)/search"
    components.queryItems = [
      URLQueryItem(name: "term", value: "\(track.title) \(track.artist) \(track.album)"),
      URLQueryItem(name: "types", value: "songs"),
      URLQueryItem(name: "limit", value: "15"),
    ]
    guard let url = components.url else { return nil }
    var request = URLRequest(url: url, timeoutInterval: 5)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    guard let (data, response) = try? await URLSession.shared.data(for: request),
      (response as? HTTPURLResponse)?.statusCode == 200,
      let result = try? JSONDecoder().decode(AppleSearch.self, from: data)
    else { return nil }
    let matches = result.results.songs?.data.map(\.attributes).filter {
      sameName($0.name, track.title) && sameName($0.artistName, track.artist)
        && sameName($0.albumName, track.album)
    } ?? []
    // Multiple matching recordings can still be different editions.
    let artwork = Set(matches.compactMap(\.artwork))
    guard artwork.count == 1, let cover = artwork.first,
      matches.allSatisfy({ $0.artwork != nil }) else { return nil }
    let size = min(pixels, cover.width, cover.height)
    guard size > 0 else { return nil }
    return URL(string: cover.url
      .replacingOccurrences(of: "{w}", with: String(size))
      .replacingOccurrences(of: "{h}", with: String(size)))
  }

  private static func sameName(_ lhs: String, _ rhs: String) -> Bool {
    lhs.compare(rhs, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
  }

  private struct AppleSearch: Decodable {
    struct Results: Decodable {
      struct Songs: Decodable {
        struct Song: Decodable {
          struct Attributes: Decodable {
            struct Artwork: Decodable, Hashable {
              let url: String
              let width: Int
              let height: Int
            }
            let name: String
            let artistName: String
            let albumName: String
            let artwork: Artwork?
          }
          let attributes: Attributes
        }
        let data: [Song]
      }
      let songs: Songs?
    }
    let results: Results
  }
}

@MainActor
final class LockScreenArtworkPresentation: ObservableObject {
  @Published var isExpanded = false
}

struct LockScreenArtworkScene: View {
  private struct Lookup: Equatable {
    let source: MusicSource
    let track: MusicTrack
    let pixels: Int
  }

  @ObservedObject var player: MediaPlayer
  @ObservedObject var presentation: LockScreenArtworkPresentation
  let card: LockScreenPlayerView
  let compactSize: CGSize
  let maximumCoverSide: CGFloat
  let displayScale: CGFloat
  let backingScale: CGFloat
  let canInteract: () -> Bool
  let resize: (CGFloat, Bool) -> Void
  let showBackdrop: (NSImage?) -> Void
  @State private var catalogCover: (lookup: Lookup, image: NSImage)?
  @StateObject private var lyrics = LyricsStore()
  @State private var showsLyrics = false
  /// The last shown cover, held while a skipped-to track's artwork loads so the
  /// expanded (or lyrics) state and its backdrop survive the gap.
  @State private var heldCover: (image: CGImage, side: CGFloat, artwork: NSImage)?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  private var lookup: Lookup? {
    guard presentation.isExpanded, maximumCoverSide >= 80,
      let source = player.captureTarget.source, let track = player.track,
      source == .appleMusic || track.id != nil else { return nil }
    return Lookup(
      source: source, track: track, pixels: Int((maximumCoverSide * backingScale).rounded(.up)))
  }

  var body: some View {
    let currentLookup = lookup
    let original = LockScreenArtwork.bestBitmap(player.artwork)
    let originalPixels = LockScreenArtwork.pixelSide(original)
    let upgrade = catalogCover.flatMap { $0.lookup == currentLookup ? $0.image : nil }
    let upgradedBitmap = LockScreenArtwork.bestBitmap(upgrade)
    let upgradePixels = LockScreenArtwork.pixelSide(upgradedBitmap)
    let useUpgrade = upgradePixels > originalPixels
    let cover = useUpgrade ? upgradedBitmap : original
    let visiblePixels = max(originalPixels, upgradePixels)
    let requestedSide = min(maximumCoverSide, CGFloat(visiblePixels) / backingScale).rounded(.down)
    let liveSide = presentation.isExpanded && requestedSide >= 80 ? requestedSide : 0
    let held = presentation.isExpanded && liveSide == 0 && player.track != nil ? heldCover : nil
    let side = held?.side ?? liveSide
    let shownCover = held?.image ?? cover
    let liveArtwork = useUpgrade ? upgrade : player.artwork
    let playerSize = LockScreenGeometry.expandedPlayerSize(compact: compactSize, side: side)
    let backdrop = side > 0 && !reduceTransparency ? (held?.artwork ?? liveArtwork) : nil

    let focused = showsLyrics && side > 0
    GeometryReader { geometry in
    let layout = LockScreenGeometry.lyricsLayout(
      width: geometry.size.width, column: max(side, playerSize.width), scale: displayScale)
    ZStack(alignment: .topLeading) {
    VStack(spacing: LockScreenGeometry.artworkSpacing) {
      if side > 0, let cover = shownCover {
        Button { focused ? setLyrics(false) : toggle() } label: {
          Image(decorative: cover, scale: backingScale).resizable().interpolation(.high).scaledToFit()
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.42), radius: 14, y: 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(focused ? "Hide lyrics" : "Collapse album artwork")
        .transition(reduceMotion ? .opacity : coverTransition(side: side, cardWidth: playerSize.width))
      }
      playerCard(showThumbnail: side == 0)
        .frame(width: playerSize.width, height: playerSize.height)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    // The cover and card slide left as one flattened column; they never leave the screen.
    .compositingGroup()
    .offset(x: focused ? layout.columnCenter - geometry.size.width / 2 : 0)
    if focused {
      ZStack(alignment: .topTrailing) {
        LockScreenLyricsView(player: player, lyrics: lyrics, fontSize: (30 * displayScale).rounded()) { time in
          guard canInteract() else { return }
          card.perform(.seek(time))
        }
          .padding(.trailing, 44)
        Button { setLyrics(false) } label: {
          Image(systemName: "xmark")
            .font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(.white.opacity(0.16), in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close lyrics")
      }
      .frame(width: layout.lyricsWidth, height: geometry.size.height)
      .offset(x: layout.lyricsX)
      .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 80)))
    }
    }
    }
    .animation(
      reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.5, dampingFraction: 0.86),
      value: side)
    .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.45, dampingFraction: 0.9),
               value: showsLyrics)
    .onChange(of: liveArtwork.map(ObjectIdentifier.init), initial: true) { _, _ in
      if liveSide > 0, let cover, let liveArtwork {
        heldCover = (cover, liveSide, liveArtwork)
      } else if !presentation.isExpanded {
        heldCover = nil
      }
    }
    .task(id: player.track) {
      // A track with no artwork at all eventually lets the hold go.
      try? await Task.sleep(for: .seconds(4))
      if !Task.isCancelled, LockScreenArtwork.bestBitmap(player.artwork) == nil { heldCover = nil }
    }
    .onChange(of: side, initial: true) { _, size in
      if size == 0 { showsLyrics = false }
      resize(size, showsLyrics && size > 0)
    }
    .onChange(of: showsLyrics) { _, shown in resize(side, shown && side > 0) }
    .task(id: LyricsKey(
      track: player.track, duration: player.duration,
      active: presentation.isExpanded && card.settings.onlineLyrics)) {
      // Fetch only while the artwork is expanded with lyrics enabled.
      if presentation.isExpanded && card.settings.onlineLyrics {
        lyrics.fetch(for: player.track, duration: player.duration)
      } else {
        lyrics.trackChanged(nil)
      }
    }
    .onChange(of: backdrop.map(ObjectIdentifier.init), initial: true) { _, _ in
      showBackdrop(backdrop)
    }
    .task(id: currentLookup.flatMap { originalPixels < $0.pixels ? $0 : nil }) {
      guard let currentLookup, canInteract(), originalPixels < currentLookup.pixels,
        catalogCover?.lookup != currentLookup else { return }
      let image = await LockScreenArtwork.catalogImage(
        source: currentLookup.source, track: currentLookup.track, pixels: currentLookup.pixels,
        spotify: card.accessories.account)
      guard !Task.isCancelled, canInteract(), lookup == currentLookup, let image else { return }
      catalogCover = (currentLookup, image)
    }
  }

  private func playerCard(showThumbnail: Bool) -> LockScreenPlayerView {
    var content = card
    content.showsArtworkThumbnail = showThumbnail
    if maximumCoverSide >= 80, player.track != nil {
      content.onExpandArtwork = { toggle() }
    }
    if !showThumbnail, card.settings.onlineLyrics {
      content.lyricsToggle = (showsLyrics, { setLyrics(!showsLyrics) })
    }
    return content
  }

  /// Scales the cover down into the card's thumbnail slot (and back out), so its
  /// rounded corners shrink with it rather than being cut square by the card.
  private func coverTransition(side: CGFloat, cardWidth: CGFloat) -> AnyTransition {
    // Thumbnail centre, in the cover's own unit space: the card sits below the
    // cover, centred, with its 48 pt thumbnail inset 16 pt and 12 pt.
    let x = ((side - cardWidth) / 2 + 16 + 24) / side
    let y = (side + LockScreenGeometry.artworkSpacing + 12 + 24) / side
    return .scale(scale: 48 / side, anchor: UnitPoint(x: x, y: y)).combined(with: .opacity)
  }

  private struct LyricsKey: Equatable {
    let track: MusicTrack?
    let duration: TimeInterval
    let active: Bool
  }

  private func setLyrics(_ shown: Bool) {
    guard canInteract() else { return }
    showsLyrics = shown
  }

  private func toggle() {
    guard canInteract() else { return }
    presentation.isExpanded.toggle()
  }
}

/// Synced lyrics in the expanded cover's square: the sung line bright and large,
/// neighbours fading and softening with distance, scrolling with a spring.
struct LockScreenLyricsView: View {
  @ObservedObject var player: MediaPlayer
  @ObservedObject var lyrics: LyricsStore
  var fontSize: CGFloat = 24
  /// Tapping a line jumps the song to that line's timestamp.
  var onSeek: ((TimeInterval) -> Void)? = nil
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    GeometryReader { geometry in
    TimelineView(.animation(minimumInterval: 0.25, paused: !player.isPlaying)) { context in
      let index = SyncedLyrics.currentIndex(
        in: lyrics.lines, at: player.playbackPosition(at: context.date))
      Group {
        if lyrics.lines.isEmpty {
          Text(lyrics.status)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white.opacity(0.7))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
              VStack(alignment: .leading, spacing: 16) {
                ForEach(Array(lyrics.lines.enumerated()), id: \.element.id) { offset, line in
                  let distance = abs(offset - (index ?? -1))
                  Text(line.text.isEmpty ? "♪" : line.text)
                    .font(.system(size: fontSize, weight: .bold))
                    .foregroundStyle(.white.opacity(distance == 0 ? 1 : 0.38))
                    .blur(radius: reduceMotion ? 0 : min(2.5, Double(distance) * 0.8))
                    .scaleEffect(distance == 0 || reduceMotion ? 1 : 0.96, anchor: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { onSeek?(line.time) }
                    .id(line.id)
                }
              }
              // Lets the first and last lines reach the focus point.
              .padding(.vertical, geometry.size.height * 0.4)
              .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: index)
            }
            .scrollDisabled(true)
            .onChange(of: index, initial: true) { _, value in
              guard let value else { return }
              let id = lyrics.lines[value].id
              if reduceMotion {
                proxy.scrollTo(id, anchor: UnitPoint(x: 0, y: 0.35))
              } else {
                withAnimation(.spring(response: 0.6, dampingFraction: 0.86)) {
                  proxy.scrollTo(id, anchor: UnitPoint(x: 0, y: 0.35))
                }
              }
            }
          }
          // Lines fade in and out at the top and bottom edges.
          .mask(LinearGradient(
            stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.18),
                    .init(color: .black, location: 0.8), .init(color: .clear, location: 1)],
            startPoint: .top, endPoint: .bottom))
        }
      }
    }
    }
    .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Lyrics")
    .accessibilityValue(currentLine ?? lyrics.status)
  }

  private var currentLine: String? {
    SyncedLyrics.currentIndex(in: lyrics.lines, at: player.playbackPosition(at: .now))
      .map { lyrics.lines[$0].text }
  }
}
