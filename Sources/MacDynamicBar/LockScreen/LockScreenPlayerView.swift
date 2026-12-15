import SwiftUI
import os

enum LockScreenPlaybackAction {
  case previous, toggle, next
}

struct LockScreenPlayerView: View {
  private static let logger = Logger(subsystem: "com.minnow.MacDynamicBar", category: "LockScreen")
  private let cardShape = RoundedRectangle(cornerRadius: 26, style: .continuous)
  @ObservedObject var player: MediaPlayer
  @ObservedObject var settings: MinnowSettings
  @ObservedObject var outputs: AudioOutputs
  let accessories: PlayerAccessories
  let audio: MusicAudioLevels
  let appearance: LockScreenCardAppearance
  let canPerformAccessoryAction: () -> Bool
  let perform: (LockScreenPlaybackAction) -> Void
  var showsArtworkThumbnail = true
  var onExpandArtwork: (() -> Void)? = nil
  /// Set in the expanded artwork state when lyrics are enabled.
  var lyricsToggle: (shown: Bool, toggle: () -> Void)? = nil
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  private var backingOpacity: Double {
    if reduceTransparency { return 1 }
    switch appearance {
    case .frosted: return 0.82
    case .glass: return 0.40
    case .clearGlass, .albumGlass: return 0.16
    }
  }

  var body: some View {
    VStack(spacing: showsArtworkThumbnail ? 8 : 4) {
      HStack(spacing: 13) {
        if !showsArtworkThumbnail, let lyricsToggle {
          Button(action: lyricsToggle.toggle) {
            Image(systemName: lyricsToggle.shown ? "quote.bubble.fill" : "quote.bubble")
              .font(.system(size: 15, weight: .semibold))
              .frame(width: 30, height: 30).contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(lyricsToggle.shown ? "Hide lyrics" : "Show lyrics")
        } else if !showsArtworkThumbnail && settings.audioReactive {
          PlaybackIndicator(isPlaying: player.isPlaying, audio: audio, style: .lockScreen)
            .hidden()
            .accessibilityHidden(true)
        }
        if showsArtworkThumbnail {
          if let onExpandArtwork {
            Button(action: onExpandArtwork) { artworkThumbnail.contentShape(Rectangle()) }
              .buttonStyle(.plain)
              .accessibilityLabel("Expand album artwork")
          } else {
            artworkThumbnail.accessibilityHidden(true)
          }
        }
        VStack(alignment: showsArtworkThumbnail ? .leading : .center, spacing: 4) {
          Text(player.track?.title ?? player.title)
            .font(.system(size: 15, weight: .bold)).lineLimit(1)
          Text(player.track?.artist ?? "")
            .font(.system(size: 12, weight: .bold)).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: showsArtworkThumbnail ? .leading : .center)
        if settings.audioReactive {
          PlaybackIndicator(isPlaying: player.isPlaying, audio: audio, style: .lockScreen)
            .frame(width: lyricsToggle != nil && !showsArtworkThumbnail ? 30 : nil)
        } else if lyricsToggle != nil && !showsArtworkThumbnail {
          // Balances the lyrics button so the title stays centred.
          Color.clear.frame(width: 30, height: 30).accessibilityHidden(true)
        }
      }
      TimelineView(.periodic(from: .now, by: 0.5)) { context in
        let progress = LockScreenGeometry.progress(
          position: player.playbackPosition(at: context.date), duration: player.duration)
        let duration = player.duration
        let hasDuration = duration.isFinite && duration > 0
        let elapsed = hasDuration ? progress * duration : 0
        Group {
          if showsArtworkThumbnail {
            VStack(spacing: 4) {
              GeometryReader { geometry in
                Capsule().fill(.white.opacity(0.25))
                  .overlay(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.94)).frame(width: geometry.size.width * progress)
                  }
              }.frame(height: 5)
              HStack {
                Text(hasDuration ? timeLabel(elapsed) : "–:––")
                Spacer()
                Text(hasDuration ? "−" + timeLabel(duration - elapsed) : "–:––")
              }
              .font(.system(size: 10, weight: .bold).monospacedDigit())
              .foregroundStyle(.white.opacity(0.78))
            }
          } else {
            HStack(spacing: 6) {
              Text(hasDuration ? timeLabel(elapsed) : "–:––")
              Capsule().fill(.white.opacity(0.25))
                .overlay(alignment: .leading) {
                  GeometryReader { geometry in
                    Capsule().fill(.white.opacity(0.94))
                      .frame(width: geometry.size.width * progress)
                  }
                }
                .frame(height: 4)
              Text(hasDuration ? "−" + timeLabel(duration - elapsed) : "–:––")
            }
            .font(.system(size: 9, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.78))
          }
        }
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("Playback progress")
          .accessibilityValue(hasDuration ? "\(Int(progress * 100)) percent" : "Unavailable")
      }
      HStack(spacing: 8) {
        if settings.showLeftButton {
          PlayerActionButton(
            accessories: accessories, settings: settings, songColor: player.artworkAccent,
            lockScreenAuthorization: canPerformAccessoryAction)
        } else {
          Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
        }
        Spacer(minLength: 0)
        HStack(spacing: 16) {
          playbackButton(.previous, symbol: "backward.fill", label: "Previous track", size: 18)
          playbackButton(
            .toggle, symbol: player.isPlaying ? "pause.fill" : "play.fill",
            label: player.isPlaying ? "Pause" : "Play", size: showsArtworkThumbnail ? 23 : 20)
          playbackButton(.next, symbol: "forward.fill", label: "Next track", size: 18)
        }
        .disabled(!player.canControlPlayback)
        Spacer(minLength: 0)
        AudioOutputIcon(device: outputs.current, weight: .bold)
          .frame(width: 44, height: 44)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("Sound output")
          .accessibilityValue(outputs.current?.name ?? "No selected output")
      }
    }
      .padding(.horizontal, 16)
      .padding(.top, 12)
      .padding(.bottom, showsArtworkThumbnail ? 4 : 12)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .foregroundStyle(.white)
      .shadow(color: .black.opacity(0.38), radius: 2, y: 1)
      .background {
        ZStack {
          cardShape.fill(Color(white: 0.12).opacity(backingOpacity))
          if !reduceTransparency {
            // Bound the system material's contribution so opaque fallback materials
            // cannot make the three styles look alike on the lock screen.
            switch appearance {
            case .frosted:
              cardShape.fill(.regularMaterial).opacity(0.45)
            case .glass:
              if #available(macOS 26, *) {
                Color.clear.glassEffect(.regular, in: cardShape).opacity(0.55)
              } else {
                cardShape.fill(.regularMaterial).opacity(0.55)
              }
            case .clearGlass, .albumGlass:
              // No system material: materials are drawn by a separate AppKit effect
              // view whose rounded mask lags the card while it resizes, showing a
              // square card for a moment. The lens below supplies the glass instead.
              EmptyView()
            }
            if appearance == .clearGlass || appearance == .albumGlass {
              if LockScreenGlassSource.shared.missing, appearance == .clearGlass {
                // No wallpaper to refract: frost the cover instead of an empty card.
                LockScreenRefractedGlass(artwork: player.artwork).opacity(0.55)
              }
              LockScreenRippleGlass(cornerRadius: 26)
              if appearance == .albumGlass {
                LockScreenRefractedGlass(artwork: player.artwork).opacity(0.3)
              }
            } else {
              // The sheen is painted into the card, even when backdrop sampling is unavailable.
              cardShape.fill(
                LinearGradient(
                  colors: [
                    .white.opacity(appearance == .frosted ? 0.08 : 0.22),
                    (player.artwork == nil ? Color.white : player.artworkAccent).opacity(0.07),
                    .clear,
                  ],
                  startPoint: .topLeading, endPoint: .bottomTrailing))
            }
          }
        }
      }
      .clipShape(cardShape)
      .overlay {
        // The ripple glass draws its own hairline rim.
        if reduceTransparency || !(appearance == .clearGlass || appearance == .albumGlass) {
          cardShape.strokeBorder(
            LinearGradient(
              colors: [.white.opacity(reduceTransparency ? 0.22 : 0.56), .white.opacity(0.12)],
              startPoint: .topLeading, endPoint: .bottomTrailing),
            lineWidth: 1)
          .allowsHitTesting(false)
        }
      }
      .preferredColorScheme(.dark)
      .onChange(of: reduceTransparency, initial: true) { _, reduced in
        let effective = reduced ? "solid" : appearance.rawValue
        Self.logger.info("card appearance selected=\(appearance.rawValue, privacy: .public) effective=\(effective, privacy: .public) reduceTransparency=\(reduced) backingOpacity=\(backingOpacity)")
      }
  }

  private var artworkThumbnail: some View {
    Group {
      if let artwork = player.artwork {
        Image(nsImage: artwork).resizable().scaledToFill()
      } else {
        Image(systemName: "music.note").font(.system(size: 24, weight: .medium))
          .frame(maxWidth: .infinity, maxHeight: .infinity).background(.white.opacity(0.12))
      }
    }.frame(width: 48, height: 48)
      .clipShape(RoundedRectangle(cornerRadius: 10))
  }

  private func timeLabel(_ seconds: TimeInterval) -> String {
    Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .minuteSecond))
  }

  private func playbackButton(
    _ action: LockScreenPlaybackAction, symbol: String, label: String, size: CGFloat
  ) -> some View {
    Button {
      perform(action)
    } label: {
      Image(systemName: symbol)
        .font(.system(size: size, weight: .bold))
        .offset(y: -2)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }
}


