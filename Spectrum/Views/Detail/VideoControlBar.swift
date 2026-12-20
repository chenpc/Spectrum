import SwiftUI

// MARK: - VideoControlBar

struct VideoControlBar: View {
    let playback: SpectrumSession.Playback
    let onPlay: () -> Void
    let onSeek: (Double) -> Void
    let onMute: () -> Void
    let onVolume: (Double) -> Void
    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0   // normalised 0…1

    var body: some View {
        HStack(spacing: 8) {
            // Play / Pause — matches AVPlayerView button weight & size
            Button {
                onPlay()
            } label: {
                Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityIdentifier(AccessibilityID.videoPlayPause)

            // Elapsed time
            Text(formatTime(displaySeconds))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
                .accessibilityIdentifier(AccessibilityID.videoElapsedTime)

            // Scrubber
            Slider(
                value: Binding(
                    get: {
                        isScrubbing ? scrubPosition
                            : (playback.duration > 0
                               ? playback.seconds / playback.duration
                               : 0)
                    },
                    set: { scrubPosition = $0 }
                ),
                in: 0...1,
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if !editing {
                        let seconds = scrubPosition * playback.duration
                        onSeek(seconds)
                    }
                }
            )
            .controlSize(.small)
            .accessibilityIdentifier(AccessibilityID.videoScrubber)

            // Remaining / total
            Text(formatTime(playback.duration))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .leading)
                .accessibilityIdentifier(AccessibilityID.videoTotalTime)

            // Mute toggle
            Button {
                onMute()
            } label: {
                Image(systemName: playback.muted ? "speaker.slash.fill"
                      : playback.volume > 0.5 ? "speaker.wave.2.fill"
                      : playback.volume > 0 ? "speaker.wave.1.fill"
                      : "speaker.fill")
                    .font(.system(size: 12))
                    .frame(width: 20, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(playback.muted ? .secondary : .primary)
            .accessibilityIdentifier(AccessibilityID.videoMuteToggle)

            // Volume slider
            Slider(value: Binding(
                get: { playback.muted ? 0 : playback.volume },
                set: onVolume
            ), in: 0...1)
            .controlSize(.small)
            .frame(width: 60)
            .accessibilityIdentifier(AccessibilityID.videoVolumeSlider)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var displaySeconds: Double {
        isScrubbing ? scrubPosition * playback.duration : playback.seconds
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
