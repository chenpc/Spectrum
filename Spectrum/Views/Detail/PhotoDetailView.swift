import SwiftUI
import SwiftData
import AVFoundation

// MARK: - PhotoDetailView

struct PhotoDetailView: View {
    let windowSession: WindowSession
    private var session: SpectrumSession {
        get { windowSession.host.session }
        nonmutating set { windowSession.host.session = newValue }
    }
    let photo: PhotoItem
    private var showInspector: Bool {
        get { session.inspectorVisible }
        nonmutating set {
            guard let id = displayedDocument?.id else { return }
            _ = try? session.execute(.inspector, doc: id, enabled: newValue)
        }
    }
    private var isHDR: Bool { displayedDocument?.isHDR == true }
    @Query private var folders: [ScannedFolder]
    @State private var image: NSImage?
    private var displayedDocument: SpectrumSession.Document? {
        session.original(photo.filePath)
    }
    private var showEDR: Bool {
        get { displayedDocument?.edr ?? true }
        nonmutating set {
            guard let id = displayedDocument?.id else { return }
            _ = try? session.execute(.edr, doc: id, enabled: newValue)
        }
    }
    private var hdrFormat: HDRFormat? { displayedDocument?.hdrFormat }
    @State private var hlgCGImage: CGImage?
    @State private var videoController = VideoController()
    private var edit: CompositeEdit { .from(displayedDocument?.edits ?? photo.editOps) }
    private var activeRotation: Int { edit.rotation }
    private var activeFlipH: Bool { edit.flipH }
    private var isCropMode: Bool { displayedDocument?.draft != nil }
    private var activeCrop: CGRect {
        if !isCropMode, let c = edit.crop { return c.pixelRect(imageWidth: 1, imageHeight: 1) }
        return CGRect(x: 0, y: 0, width: 1, height: 1)
    }
    private var draftBinding: Binding<CGRect> {
        Binding(get: {
            displayedDocument?.draft?.pixelRect(imageWidth: 1, imageHeight: 1) ?? .zero
        }, set: { rect in
            guard let id = displayedDocument?.id else { return }
            let crop = CropRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
            _ = try? session.execute(.cropUpdate, doc: id, crop: crop)
        })
    }
    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>? = nil
    @State private var barOffset: CGSize = .zero
    @State private var barDragStart: CGSize = .zero
    @State private var videoStarted = false
    @State private var previewThumbnail: NSImage?
    private var livePhotoPlaying: Bool {
        get { displayedDocument?.livePlaying ?? false }
        nonmutating set {
            guard let id = displayedDocument?.id else { return }
            _ = try? session.execute(newValue ? .livePlay : .liveStop, doc: id)
        }
    }
    // Gyro config (stored in XMP sidecar, not DB)
    @State private var attachedVideoID: String?
    @State private var editError: String?

    private var videoDocument: SpectrumSession.Document? {
        guard photo.isVideo, let attachedVideoID,
              let document = try? session.document(attachedVideoID),
              document.path == photo.filePath else { return nil }
        return document
    }

    private var gyroConfigJson: String? { videoDocument?.current.gyro }

    // Shared
    @State private var fullscreenActive = false
    @State private var spaceKeyMonitor: Any?
    @State private var cursorHidden = false
    @State private var statusBadgeVisible = false
    @State private var statusBadgeTask: Task<Void, Never>?
    private var showDiagBadge: Bool { session.diagnostics ?? true }
    @AppStorage("gyroSmooth") private var gyroSmooth: Double = 0.5
    @AppStorage("gyroOffsetMs") private var gyroOffsetMs: Double = 0
    @AppStorage("gyroLensPath") private var gyroLensPath: String = ""
    @AppStorage("gyroIntegrationMethod") private var gyroIntegrationMethod: Int = -1
    @AppStorage("gyroImuOrientation") private var gyroImuOrientation: String = ""
    @AppStorage("gyroFov") private var gyroFov: Double = 1.0
    @AppStorage("gyroLensCorrectionAmount") private var gyroLensCorrectionAmount: Double = 1.0
    @AppStorage("gyroZoomingMethod") private var gyroZoomingMethod: Int = 1
    @AppStorage("gyroZoomingAlgorithm") private var gyroZoomingAlgorithm: Int = 1
    @AppStorage("gyroAdaptiveZoom") private var gyroAdaptiveZoom: Double = 4.0
    @AppStorage("gyroMaxZoom") private var gyroMaxZoom: Double = 130.0
    @AppStorage("gyroMaxZoomIterations") private var gyroMaxZoomIterations: Int = 5
    @AppStorage("gyroUseGravityVectors") private var gyroUseGravityVectors: Bool = false
    @AppStorage("gyroVideoSpeed") private var gyroVideoSpeed: Double = 1.0
    @AppStorage("gyroHorizonLockEnabled") private var gyroHorizonLockEnabled: Bool = false
    @AppStorage("gyroHorizonLockAmount") private var gyroHorizonLockAmount: Double = 1.0
    @AppStorage("gyroHorizonLockRoll") private var gyroHorizonLockRoll: Double = 0
    @AppStorage("gyroPerAxis") private var gyroPerAxis: Bool = false
    @AppStorage("gyroSmoothnessPitch") private var gyroSmoothnessPitch: Double = 0
    @AppStorage("gyroSmoothnessYaw") private var gyroSmoothnessYaw: Double = 0
    @AppStorage("gyroSmoothnessRoll") private var gyroSmoothnessRoll: Double = 0

    private var bookmarkData: Data? {
        photo.resolveBookmarkData(from: Array(folders))
    }

    var body: some View {
        observedContent
            .toolbar { detailToolbar }
            .navigationTitle(photo.fileName)
    }

    private var mediaContent: some View {
        Group {
            if photo.isVideo {
                videoContent
            } else {
                imageContent
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // 非全螢幕時在底部顯示相鄰照片 filmstrip（裁切模式中隱藏以保留空間）
            if !fullscreenActive, !isCropMode, session.flatPhotos.count > 1 {
                FilmstripView(
                    items: session.filmstrip,
                    currentPath: photo.filePath,
                    folders: Array(folders),
                    onSelect: { windowSession.present($0, bookmark: $0.resolveBookmarkData(from: folders)) }
                )
            }
        }
        .background(.black)
        .onAppear { fullscreenActive = isFullScreen }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in
            fullscreenActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            fullscreenActive = false
        }
        .focusedSceneValue(\.videoPlayPause, startPlayback)
        .alert("Edit failed", isPresented: Binding(
            get: { editError != nil }, set: { if !$0 { editError = nil } }
        )) { Button("OK") { editError = nil } } message: { Text(editError ?? "") }
        .focusedSceneValue(\.videoController, videoController)
        .onChange(of: showDiagBadge) { _, enabled in
            videoController.diagnosticsEnabled = enabled
        }
    }

    private var observedContent: some View {
        mediaContent
        .onChange(of: session.bufferSeconds, initial: true) { _, value in
            videoController.setBuffer(seconds: Double(value))
        }
        .onChange(of: videoDocument?.video?.volume) { _, _ in applyAudio() }
        .onChange(of: videoDocument?.video?.muted) { _, _ in applyAudio() }
        .onChange(of: videoDocument?.video?.stabilization) { _, enabled in
            if videoStarted, videoDocument != nil, let enabled { applyStabilization(enabled) }
        }
        .onChange(of: videoDocument?.video?.revision) { _, revision in
            guard let revision, revision > 0 else { return }
            applyPlayback()
        }
        .onChange(of: videoController.currentTime) { _, _ in
            if videoStarted { recordPlayback() }
        }
        .onChange(of: videoController.isPlaying) { _, playing in
            if videoStarted { recordPlayback() }
            // 播放期間暫停鄰圖 prefetch — 預載全解析度影像會與高碼率影片
            // 搶 NAS 頻寬造成播放卡頓；暫停（或停止）後恢復並補跑
            ImagePreloadCache.setPrefetchSuspended(playing)
            if !playing { prefetchAdjacentImages() }
        }
        .onChange(of: videoController.gyroStabEnabled) { _, enabled in
            if enabled { flashStatusBadge() }
        }
        .onChange(of: gyroConfigJson) { _, _ in
            guard videoDocument != nil, videoController.gyroStabEnabled else { return }
            videoController.stopGyroStab()
            let fps = videoController.videoFPS > 0 ? videoController.videoFPS : 30.0
            let lens: String? = gyroLensPath.isEmpty ? nil : gyroLensPath
            videoController.startGyroStab(videoPath: photo.filePath, fps: fps,
                                          config: buildGyroConfig(), lensPath: lens)
        }
        .onDisappear {
            stopSessionPlayback()
            removeSpaceMonitor()
            showCursor()
            // 離開 detail view 時 isPlaying 的 onChange 不一定會再觸發，
            // 這裡確保 prefetch 恢復
            ImagePreloadCache.setPrefetchSuspended(false)
        }
        .onChange(of: photo.filePath) { _, _ in
            stopSessionPlayback()
            // Immediately clear stale gyro state to prevent badge flash
            videoController.reset()
        }
        .task(id: photo.filePath) {
            guard !Task.isCancelled, session.detail?.filePath == photo.filePath else { return }
            if photo.isVideo {
                await loadVideo()
            } else {
                await loadFullImage()
                guard !Task.isCancelled, session.detail?.filePath == photo.filePath else { return }
                installImageKeyMonitor()
            }
        }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
            ToolbarItemGroup {
                if !photo.isVideo {
                    Button {
                        applyEdit(.fit)
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .help("Fit to Window")
                    .accessibilityIdentifier(AccessibilityID.detailFitWindow)

                    Button {
                        applyEdit(.actualSize)
                    } label: {
                        Image(systemName: "1.magnifyingglass")
                    }
                    .help("Actual Size")
                    .accessibilityIdentifier(AccessibilityID.detailActualSize)

                    Button {
                        applyEdit(.zoomIn)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .help("Zoom In")
                    .accessibilityIdentifier(AccessibilityID.detailZoomIn)

                    Button {
                        applyEdit(.zoomOut)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .help("Zoom Out")
                    .accessibilityIdentifier(AccessibilityID.detailZoomOut)

                    Divider()

                    Button { enterCropMode() } label: {
                        Image(systemName: "crop")
                    }
                    .help("Crop")
                    .disabled(isCropMode)
                    .accessibilityIdentifier(AccessibilityID.detailCrop)

                    Button { rotateLeft() } label: {
                        Image(systemName: "rotate.left")
                    }
                    .help("Rotate Left")
                    .disabled(isCropMode)
                    .accessibilityIdentifier(AccessibilityID.detailRotateLeft)

                    Button { flipHorizontal() } label: {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    .help("Flip Horizontal")
                    .disabled(isCropMode)
                    .accessibilityIdentifier(AccessibilityID.detailFlipH)

                    Menu {
                        Button("Copy Edits") {
                            if let id = displayedDocument?.id { _ = try? session.execute(.copyEdits, doc: id) }
                        }.disabled(displayedDocument?.edits.isEmpty ?? true)
                        Button("Paste Edits") {
                            applyEdit(.pasteEdits)
                        }.disabled(session.clipboard == nil)
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                    }
                    .help("Copy or Paste Edits")
                    .disabled(isCropMode)

                    if displayedDocument?.edits.isEmpty == false {
                        Button { restoreEdits() } label: {
                            Image(systemName: "arrow.uturn.backward")
                        }
                        .help("Restore Original")
                        .disabled(isCropMode)
                        .accessibilityIdentifier(AccessibilityID.detailRestore)
                    }
                }

                if let document = displayedDocument,
                       !document.undo.isEmpty || !document.redo.isEmpty {
                        Button { applyEdit(.undo) } label: {
                            Image(systemName: "arrow.uturn.backward.circle")
                        }
                        .help("Undo")
                        .disabled(isCropMode || !document.enabled(.undo))
                        Button { applyEdit(.redo) } label: {
                            Image(systemName: "arrow.uturn.forward.circle")
                        }
                        .help("Redo")
                        .disabled(isCropMode || !document.enabled(.redo))
                    }

                Button {
                    showInspector.toggle()
                } label: {
                    Image(systemName: "info.circle")
                }
                .help("Toggle Inspector")
                .accessibilityIdentifier(AccessibilityID.detailInspectorToggle)
            }
    }

    @ViewBuilder
    private var videoContent: some View {
        activeVideoContent
    }

    /// Active video player — created only after user presses play.
    @ViewBuilder
    private var activeVideoContent: some View {
        ZStack(alignment: .bottom) {
            if videoStarted {
                VideoPlayerView(path: photo.filePath, bookmarkData: bookmarkData,
                              controller: videoController,
                              showEDR: showEDR)
            } else if let previewThumbnail {
                ZStack(alignment: .bottomTrailing) {
                    // HDR-aware：HLG 影片預覽格需要 EDR 路徑，SwiftUI Image 會壓暗
                    HDRThumbnailImageView(image: previewThumbnail, fit: true, video: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if let duration = videoDocument?.video?.duration, duration > 0 {
                        Text(formatDuration(duration))
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                            .padding(12)
                    }
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            VStack(alignment: .leading, spacing: 4) {
                statusBadge
                videoLoadingBadge
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if showDiagBadge {
                diagBadge
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            if controlsVisible {
                VideoControlBar(playback: videoDocument?.video ?? .init(duration: 0), onPlay: startPlayback, onSeek: seekPlayback,
                                onMute: toggleMute, onVolume: setVolume)
                    .frame(maxWidth: 480)
                    .offset(barOffset)
                    .gesture(
                        DragGesture()
                            .onChanged { v in
                                barOffset = CGSize(
                                    width:  barDragStart.width  + v.translation.width,
                                    height: barDragStart.height + v.translation.height
                                )
                                resetControlsTimer()
                            }
                            .onEnded { v in
                                barOffset = CGSize(
                                    width:  barDragStart.width  + v.translation.width,
                                    height: barDragStart.height + v.translation.height
                                )
                                barDragStart = barOffset
                            }
                    )
                    .padding(.bottom, 20)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: controlsVisible)
        .onContinuousHover { phase in
            if case .active = phase { resetControlsTimer() }
        }
        .onAppear { resetControlsTimer() }
    }

    /// EXIF orientation number → display rotation degrees.
    /// Only applies to HLG images where the raw CGImage is in landscape
    /// sensor orientation; non-HLG images have EXIF already applied by NSImage.
    private var exifRotationDegrees: Double {
        guard hlgCGImage != nil && showEDR && hdrFormat == .hlg else { return 0 }
        switch photo.orientation {
        case 6:  return 90     // 90° CW
        case 8:  return -90    // 90° CCW
        case 3:  return 180    // 180°
        default: return 0
        }
    }

    @ViewBuilder
    private var imageContent: some View {
        GeometryReader { geometry in
            if let image {
                let totalRotation = activeRotation + Int(exifRotationDegrees)
                let normalizedRotation = ((totalRotation % 360) + 360) % 360
                let isTransposedTotal = normalizedRotation == 90 || normalizedRotation == 270
                // HLG images: use raw CGImage dimensions for frame (not NSImage size
                // which has EXIF-oriented dimensions). The raw landscape CGImage fills
                // the landscape frame completely; SwiftUI .rotationEffect handles the
                // visual orientation without losing screen real estate.
                let isHLG = hlgCGImage != nil && showEDR && hdrFormat == .hlg
                let rawImageSize: CGSize = isHLG
                    ? CGSize(width: hlgCGImage!.width, height: hlgCGImage!.height)
                    : image.size
                let orientedImageSize = isTransposedTotal
                    ? CGSize(width: rawImageSize.height, height: rawImageSize.width)
                    : rawImageSize
                let cropW = orientedImageSize.width * activeCrop.width
                let cropH = orientedImageSize.height * activeCrop.height
                let fitScale = min(geometry.size.width / cropW, geometry.size.height / cropH)
                let zoom: CGFloat = displayedDocument?.actualSize == true && fitScale > 0
                    ? 1 / fitScale : (displayedDocument?.zoom ?? 1)
                let displayZoom: CGFloat = isCropMode ? 1.0 : zoom
                // Pre-rotation dimensions (raw CGImage aspect)
                let origW = rawImageSize.width * fitScale * displayZoom
                let origH = rawImageSize.height * fitScale * displayZoom
                // Post-rotation dimensions (oriented aspect)
                let fullW = orientedImageSize.width * fitScale * displayZoom
                let fullH = orientedImageSize.height * fitScale * displayZoom
                let cropDisplayW = cropW * fitScale * displayZoom
                let cropDisplayH = cropH * fitScale * displayZoom

                ZStack {
                    ScrollView([.horizontal, .vertical]) {
                        Group {
                            if let hlgCGImage, showEDR, hdrFormat == .hlg {
                                HLGImageView(cgImage: hlgCGImage)
                            } else {
                                HDRImageView(image: image, dynamicRange: imageDynamicRange)
                            }
                        }
                        .frame(width: origW, height: origH)
                        .scaleEffect(x: activeFlipH ? -1 : 1, y: 1)
                        .rotationEffect(.degrees(Double(activeRotation) + exifRotationDegrees))
                        .frame(width: fullW, height: fullH)
                        .offset(
                            x: -activeCrop.minX * fullW,
                            y: -activeCrop.minY * fullH
                        )
                        .frame(width: cropDisplayW, height: cropDisplayH, alignment: .topLeading)
                        .clipped()
                        .contentShape(Rectangle())
                        .frame(
                            minWidth: geometry.size.width,
                            minHeight: geometry.size.height
                        )
                    }
                    .scrollDisabled(isCropMode)
                    .scrollIndicators(.hidden)
                    .overlay {
                        if let doc = displayedDocument, doc.livePlaying, let movPath = doc.companion {
                            LivePhotoPlayerView(
                                url: URL(fileURLWithPath: movPath),
                                bookmarkData: bookmarkData,
                                isPlaying: livePhotoPlaying,
                                onEnded: { session.acknowledgePlaybackEnd(doc.id) }
                            ).id(doc.id)
                        }
                    }
                    .contextMenu {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: photo.filePath)])
                        }
                        if hdrFormat == .hlg, let hlgImage = hlgCGImage {
                            Divider()
                            Button("Export HLG as SDR JPEG…") {
                                let save = NSSavePanel()
                                save.title = "Export HLG as SDR JPEG"
                                save.nameFieldStringValue = URL(fileURLWithPath: photo.filePath)
                                    .deletingPathExtension().lastPathComponent + " (SDR).jpg"
                                save.allowedContentTypes = [.jpeg]
                                save.canCreateDirectories = true
                                guard save.runModal() == .OK, let url = save.url else { return }
                                let orientation = photo.orientation ?? 1
                                let edit = self.edit
                                Task.detached {
                                    let ok = HLGExportService.exportAsJPEG(hlgCGImage: hlgImage, to: url,
                                                                           orientation: orientation, edit: edit)
                                    await MainActor.run {
                                        if ok {
                                            NSWorkspace.shared.activateFileViewerSelecting([url])
                                        } else {
                                            let alert = NSAlert()
                                            alert.messageText = "Export failed"
                                            alert.informativeText = "Could not export to \(url.lastPathComponent)"
                                            alert.runModal()
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if isCropMode {
                        CropOverlayView(
                            cropRect: draftBinding,
                            imagePixelWidth: isTransposedTotal ? photo.pixelHeight : photo.pixelWidth,
                            imagePixelHeight: isTransposedTotal ? photo.pixelWidth : photo.pixelHeight,
                            onApply: applyCrop,
                            onCancel: cancelCrop
                        )
                        .frame(width: fullW, height: fullH)
                        .animation(nil, value: isCropMode)
                        .transition(.opacity)
                    }
                }
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 6) {
                        if isHDR && showDiagBadge && !isCropMode {
                            Button { showEDR.toggle() } label: { edrBadge }
                                .buttonStyle(.plain)
                                .help(showEDR ? "Switch to SDR" : "Switch to EDR")
                        }
                        if displayedDocument?.companion != nil && !isCropMode {
                            Button { livePhotoPlaying.toggle() } label: {
                                Image(systemName: livePhotoPlaying ? "livephoto.play" : "livephoto")
                                    .font(.title2)
                                    .foregroundStyle(livePhotoPlaying ? .yellow : .white)
                                    .shadow(radius: 3)
                            }
                            .buttonStyle(.plain)
                            .help("Play Live Photo (Space)")
                        }
                    }
                    .padding(12)
                }
                .onChange(of: fitScale, initial: true) { _, scale in
                    if let id = displayedDocument?.id { session.observeScale(id, fit: scale) }
                }
            } else {
                ProgressView("Loading...")
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }

    // MARK: - Rotate actions

    private func rotateLeft() {
        applyEdit(.rotateLeft)
    }

    private func flipHorizontal() {
        applyEdit(.flip)
    }

    private func enterCropMode() { applyEdit(.cropBegin) }
    private func applyCrop() { applyEdit(.cropCommit) }
    private func cancelCrop() { applyEdit(.cropCancel) }
    private func restoreEdits() { applyEdit(.restore) }

    private func applyEdit(_ command: SpectrumSession.Command) {
        guard let doc = displayedDocument else { return }
        do {
            try windowSession.edit(command, document: doc.id, orientation: photo.orientation ?? 1, bookmark: bookmarkData)
        } catch { editError = String(describing: error) }
    }

    @ViewBuilder
    private var diagBadge: some View {
        // Same thresholds as testmpv: green CV<0.05, yellow CV<0.15, red CV≥0.15
        let cv = videoController.renderCV
        let dotColor: Color = cv < 0.05 ? .green : cv < 0.15 ? .yellow : .red
        let videoFPS = videoController.videoFPS
        let renderFPS = videoController.renderFPS

        VStack(alignment: .trailing, spacing: 4) {
            // Toggle pills — separate row so they look clearly interactive
            HStack(spacing: 4) {
                if isHDR && !videoController.isAVFLayerMode {
                    togglePill(label: showEDR ? "EDR" : "SDR",
                               active: showEDR, color: .orange) {
                        showEDR.toggle()
                    }
                }
                if videoController.gyroAvailable {
                    togglePill(label: videoController.gyroStabEnabled ? "GYRO" : "GYRO OFF",
                               active: videoController.gyroStabEnabled, color: .green) {
                        toggleGyroStab()
                    }
                }
            }

            if let codec = videoController.codecInfo {
                Text("Codec: \(codec)")
            }
            Text("Format: \(videoController.pixelFormatInfo)")
            Text("ColorSpace: \(videoController.colorSpaceInfo)")
            if videoController.isAVFLayerMode {
                Text("Render: AVPlayerLayer")
            } else {
                Text("Decode: \(videoController.decodeColorspaceInfo)")
            }

            HStack(spacing: 4) {
                Circle()
                    .fill(renderFPS > 0 ? dotColor : .secondary)
                    .frame(width: 6, height: 6)
                if videoFPS > 0 {
                    Text(String(format: "FPS: %.1f/%.0f", renderFPS, videoFPS))
                } else {
                    Text(String(format: "FPS: %.1f", renderFPS))
                }
                Text(String(format: "CV: %.3f", videoController.renderCV))
                    .foregroundStyle(dotColor)
                if videoController.gyroStabEnabled && videoController.gyroSI > 0 {
                    Text(String(format: "SI: %.4f", videoController.gyroSI))
                        .foregroundStyle(.cyan)
                }
            }

        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 5))
        .padding(8)
    }

    /// Persistent loading badge (top-left): shows active loading stages while player starts.
    @ViewBuilder
    private var videoLoadingBadge: some View {
        let analyzing = videoController.videoIsAnalyzing
        let buffering  = videoController.videoIsBuffering
        let gyroLoad   = videoController.gyroShowLoadingUI
        if videoStarted && (analyzing || buffering || gyroLoad) {
            VStack(alignment: .leading, spacing: 5) {
                if analyzing {
                    loadingRow(label: "Decode")
                }
                if buffering {
                    loadingRow(label: "Buffer")
                }
                if gyroLoad {
                    let pct = videoController.gyroLoadProgress
                    let label = pct >= 0 ? "Loading Gyro \(Int(pct * 100))%" : "Loading Gyro"
                    loadingRow(label: label, prominent: true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            .padding(.leading, 8)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func loadingRow(label: String, prominent: Bool = false) -> some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(prominent ? .small : .mini)
                .tint(prominent ? .yellow : .white)
            Text(label)
                .font(.system(size: prominent ? 12 : 11,
                              weight: prominent ? .semibold : .medium,
                              design: .monospaced))
                .foregroundStyle(prominent ? Color.yellow : .white.opacity(0.85))
        }
    }

    /// Transient status badge (top-left): shows HDR / GYRO state for 2 seconds.
    @ViewBuilder
    private var statusBadge: some View {
        let hasHDR = showEDR && isHDR && !videoController.isAVFLayerMode
        let hasGyro = videoController.gyroStabEnabled
        if statusBadgeVisible && (hasHDR || hasGyro) {
            HStack(spacing: 4) {
                if hasHDR { Text("HDR") }
                if hasGyro { Text("GYRO") }
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.75))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
            .padding(8)
            .transition(.opacity)
        }
    }

    private func flashStatusBadge() {
        statusBadgeTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { statusBadgeVisible = true }
        statusBadgeTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.3)) { statusBadgeVisible = false }
        }
    }

    private func togglePill(label: String, active: Bool, color: Color,
                            action: @escaping () -> Void) -> some View {
        Text(label)
            .font(.caption2.bold())
            .foregroundStyle(active ? .white : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(active ? color.opacity(0.8) : Color.secondary.opacity(0.2),
                        in: Capsule())
            .onTapGesture(perform: action)
    }

    private func buildGyroConfig() -> GyroConfig {
        // Per-video override takes priority
        if let json = gyroConfigJson,
           let data = json.data(using: .utf8),
           var config = try? JSONDecoder().decode(GyroConfig.self, from: data) {
            if config.lensDbDir == nil {
                config.lensDbDir = "/Applications/Gyroflow.app/Contents/Resources"
            }
            return config
        }
        // Fallback to global settings
        return GyroConfig(
            smooth:               gyroSmooth,
            gyroOffsetMs:         gyroOffsetMs,
            integrationMethod:    gyroIntegrationMethod == -1 ? nil : gyroIntegrationMethod,
            imuOrientation:       gyroImuOrientation.isEmpty ? nil : gyroImuOrientation,
            fov:                  gyroFov,
            lensCorrectionAmount: gyroLensCorrectionAmount,
            zoomingMethod:        gyroZoomingMethod,
            zoomingAlgorithm:     gyroZoomingAlgorithm,
            adaptiveZoom:         gyroAdaptiveZoom,
            maxZoom:              gyroMaxZoom,
            maxZoomIterations:    gyroMaxZoomIterations,
            useGravityVectors:    gyroUseGravityVectors,
            videoSpeed:           gyroVideoSpeed,
            horizonLockEnabled:   gyroHorizonLockEnabled,
            horizonLockAmount:    gyroHorizonLockAmount,
            horizonLockRoll:      gyroHorizonLockRoll,
            perAxis:              gyroPerAxis,
            smoothnessPitch:      gyroSmoothnessPitch,
            smoothnessYaw:        gyroSmoothnessYaw,
            smoothnessRoll:       gyroSmoothnessRoll,
            lensDbDir:            "/Applications/Gyroflow.app/Contents/Resources"
        )
    }

    /// Toggle gyro stabilization on/off.
    private func toggleGyroStab() {
        guard let doc = videoDocument, let state = doc.video else { return }
        _ = try? session.execute(.stabilization, doc: doc.id, enabled: !state.stabilization)
    }

    private func applyStabilization(_ enabled: Bool) {
        if !enabled {
            videoController.stopGyroStab()
        } else if GyroCore.dylibFound {
            let fps = videoController.videoFPS > 0 ? videoController.videoFPS : 30.0
            let lens = gyroLensPath.isEmpty ? nil : gyroLensPath
            videoController.startGyroStab(videoPath: photo.filePath, fps: fps,
                                          config: buildGyroConfig(), lensPath: lens)
        }
    }

    private var imageDynamicRange: NSImage.DynamicRange {
        showEDR && isHDR ? .high : .standard
    }

    private var edrBadge: some View {
        HStack(spacing: 6) {
            Text(showEDR ? "EDR" : "SDR")
                .font(.caption.bold())
                .foregroundStyle(showEDR ? .orange : .secondary)
            let edr = NSScreen.main?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
            if showEDR && edr > 1.0 {
                Text("\(String(format: "%.1f", edr))x")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(showEDR ? .orange.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 4))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 4))
    }

    // MARK: - Loading

    /// Load video: reset state and show thumbnail preview. Heavy work deferred until play is pressed.
    private func loadVideo() async {
        // Reset all player state from previous video
        showCursor()
        videoStarted = false
        previewThumbnail = nil
        attachedVideoID = displayedDocument?.id
        videoController.reset()
        applyAudio()
        resetControlsTimer()
        barOffset = .zero
        barDragStart = .zero
        removeSpaceMonitor()

        // Show cached thumbnail as static preview (no AVFoundation, no gyro)
        let path = photo.filePath
        let bookmark = bookmarkData
        let filename = URL(fileURLWithPath: path).lastPathComponent
        var previewDuration = photo.duration
        Log.debug(Log.video, "[duration] \(filename) — photo.duration=\(photo.duration.map { String(format: "%.1f", $0) } ?? "nil") bookmark=\(bookmark != nil ? "yes" : "nil")")
        if let cached = ThumbnailService.shared.cachedThumbnail(for: path) {
            previewThumbnail = cached
        } else {
            previewThumbnail = await ThumbnailService.shared.thumbnail(for: path, bookmarkData: bookmarkData)
        }

        guard !Task.isCancelled, session.detail?.filePath == path else { return }
        // Fetch duration if not yet in DB — use security scope from folder bookmark
        if photo.isVideo && photo.duration == nil {
            Log.debug(Log.video, "[duration] \(filename) — fetching via AVAsset (bookmark=\(bookmark != nil ? "yes" : "nil"))")
            let fileURL = URL(fileURLWithPath: path)
            let seconds: Double?
            if let bm = bookmark, let folderURL = try? BookmarkService.resolveBookmark(bm) {
                let started = folderURL.startAccessingSecurityScopedResource()
                Log.debug(Log.video, "[duration] \(filename) — scope started=\(started) folderURL=\(folderURL.lastPathComponent)")
                let t = try? await AVURLAsset(url: fileURL).load(.duration)
                if started { folderURL.stopAccessingSecurityScopedResource() }
                seconds = (t?.seconds).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                Log.debug(Log.video, "[duration] \(filename) — AVAsset result=\(seconds.map { String(format: "%.1f", $0) } ?? "nil") raw=\(t?.seconds ?? -1)")
            } else {
                Log.debug(Log.video, "[duration] \(filename) — no bookmark, trying without scope")
                let t = try? await AVURLAsset(url: fileURL).load(.duration)
                seconds = (t?.seconds).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                Log.debug(Log.video, "[duration] \(filename) — no-scope result=\(seconds.map { String(format: "%.1f", $0) } ?? "nil")")
            }
            guard !Task.isCancelled, session.detail?.filePath == path else { return }
            if let s = seconds {
                Log.debug(Log.video, "[duration] \(filename) — \(String(format: "%.1f", s))s")
                previewDuration = s
            } else {
                Log.debug(Log.video, "[duration] \(filename) — fetch failed, duration remains nil")
            }
        }

        if let doc = videoDocument, let video = doc.video, let duration = previewDuration {
            session.observePlayback(doc.id, seconds: video.seconds, playing: video.playing, duration: duration)
        }
        if !videoStarted, let state = videoDocument?.video, state.revision > 0 { applyPlayback() }
        // Key monitor before play: Space starts playback; full monitor installed in startPlayback()
        installActiveKeyMonitor()
    }

    private func stopSessionPlayback() {
        if let id = attachedVideoID {
            session.observePlayback(id, seconds: videoController.currentTime,
                                    playing: false, duration: videoController.duration)
        }
        attachedVideoID = nil
    }

    private func recordPlayback() {
        guard let id = videoDocument?.id else { return }
        session.observePlayback(id, seconds: videoController.currentTime,
                                playing: videoController.isPlaying, duration: videoController.duration)
    }

    private func applyAudio() {
        guard let state = videoDocument?.video else { return }
        videoController.volume = Float(state.volume)
        videoController.isMuted = state.muted
    }

    private func toggleMute() {
        guard let doc = videoDocument, let state = doc.video else { return }
        _ = try? session.execute(.mute, doc: doc.id, enabled: !state.muted)
    }

    private func setVolume(_ level: Double) {
        guard let id = videoDocument?.id else { return }
        _ = try? session.execute(.volume, doc: id, volume: level)
    }

    private func startPlayback() {
        guard let doc = videoDocument, let video = doc.video else { return }
        _ = try? session.execute(video.playing ? .pause : .play, doc: doc.id)
    }

    private func seekPlayback(_ seconds: Double) {
        guard let doc = videoDocument else { return }
        _ = try? session.execute(.seek, doc: doc.id, seconds: seconds)
    }

    private func applyPlayback() {
        guard let state = videoDocument?.video else { return }
        if !videoStarted { preparePlayback() }
        videoController.seek(to: state.seconds)
        if videoController.isPlaying != state.playing { videoController.togglePlayPause() }
    }

    private func preparePlayback() {
        videoStarted = true

        // Start gyro loading (non-blocking background task)
        applyStabilization(videoDocument?.video?.stabilization == true)

        videoController.diagnosticsEnabled = showDiagBadge

        // Detect HDR in parallel with player creation (both are async)
        Task {
            let detectedType = await ImagePreloadCache.detectVideoHDRType(
                path: photo.filePath, bookmarkData: bookmarkData)
            guard session.detail?.filePath == photo.filePath else { return }
            session.observeHDR(path: photo.filePath, video: detectedType?.rawValue)
            if detectedType != nil { flashStatusBadge() }
        }

        // Upgrade key monitor to full playback controls
        installActiveKeyMonitor()
    }

    /// Install key monitor for image viewing (f = fullscreen).
    private func installImageKeyMonitor() {
        removeSpaceMonitor()
        spaceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
            let bare = event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty
            guard bare else { return event }
            guard event.type == .keyDown, !event.isARepeat else { return event }
            if event.charactersIgnoringModifiers == " " && displayedDocument?.companion != nil {
                livePhotoPlaying.toggle()
                return nil
            }
            switch event.charactersIgnoringModifiers {
            case "f":
                NSApp.keyWindow?.toggleFullScreen(nil)
                return nil
            default:
                return event
            }
        }
    }

    /// Install key monitor with full playback controls (called after startPlayback).
    private func installActiveKeyMonitor() {
        removeSpaceMonitor()
        let hdrToggle: () -> Void = { [self] in self.showEDR.toggle(); flashStatusBadge() }
        let gyroToggleWithBadge: () -> Void = { [self] in toggleGyroStab(); flashStatusBadge() }
        let inspectorToggle: () -> Void = { [self] in self.showInspector.toggle() }
        spaceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
            let bare = event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty
            guard bare else { return event }
            switch event.charactersIgnoringModifiers {
            case " ":
                startPlayback()  // handles first-play and subsequent toggle
                return nil
            case "f":
                NSApp.keyWindow?.toggleFullScreen(nil)
                return nil
            case "h":
                hdrToggle()
                return nil
            case "s", "g":
                gyroToggleWithBadge()
                return nil
            case "i":
                inspectorToggle()
                return nil
            default:
                return event
            }
        }
    }

    private func removeSpaceMonitor() {
        if let m = spaceKeyMonitor { NSEvent.removeMonitor(m); spaceKeyMonitor = nil }
    }

    private func showCursor() {
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
    }

    private var isFullScreen: Bool {
        NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
    }

    private func hideCursor() {
        guard isFullScreen else { return }
        if !cursorHidden { NSCursor.hide(); cursorHidden = true }
    }

    private func resetControlsTimer() {
        hideTask?.cancel()
        showCursor()
        if !controlsVisible {
            withAnimation(.easeIn(duration: 0.15)) { controlsVisible = true }
        }
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.5)) { controlsVisible = false }
            hideCursor()
        }
    }

    private func loadFullImage() async {
        // Never associate a previous photo's export buffer with a newly selected file.
        hlgCGImage = nil
        let path = photo.filePath

        // Use cached thumbnail immediately (nonisolated, no actor wait) to avoid
        // black screen when the ThumbnailService actor is busy generating grid thumbnails.
        image = ThumbnailService.shared.cachedThumbnail(for: path)

        // Load full image directly — skip actor-bound thumbnail generation
        let bookmark = bookmarkData
        let entry = await ImagePreloadCache.loadImageEntry(path: path, bookmarkData: bookmark)

        guard !Task.isCancelled, session.detail?.filePath == path else { return }
        image = entry.image
        hlgCGImage = entry.hlgCGImage
        session.observeHDR(path: path, photo: entry.hdrFormat)

        // Populate EXIF metadata (pixelWidth/pixelHeight, camera info, etc.)
        // that FolderReader.makeItem() skips for performance.
        let exif = EXIFService.readEXIF(from: URL(fileURLWithPath: path))
        session.updateEXIF(exif, path: path)

        prefetchAdjacentImages()
    }

    private func prefetchAdjacentImages() {
        let flatPhotos = session.flatPhotos
        guard let idx = flatPhotos.firstIndex(where: { $0.filePath == photo.filePath }) else { return }
        // Nearest neighbors first so they win the decode queue
        for offset in [1, -1, 2, -2, 3, -3, 4, -4, 5, -5] {
            let ni = idx + offset
            guard flatPhotos.indices.contains(ni) else { continue }
            let adj = flatPhotos[ni]
            guard !adj.isVideo else { continue }
            let bm = adj.resolveBookmarkData(from: Array(folders))
            ImagePreloadCache.prefetch(path: adj.filePath, bookmarkData: bm)
        }
    }
}

// MARK: - Filmstrip

/// Detail view 底部的相鄰照片預覽列（非全螢幕時顯示）：
/// 目前項目高亮置中，其餘半透明，點擊跳轉。
private struct FilmstripView: View {
    let items: [PhotoItem]
    let currentPath: String
    let folders: [ScannedFolder]
    var onSelect: (PhotoItem) -> Void

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(items) { item in
                            FilmstripThumb(
                                item: item,
                                isCurrent: item.filePath == currentPath,
                                bookmarkData: item.resolveBookmarkData(from: folders)
                            )
                            .id(item.filePath)
                            .onTapGesture { onSelect(item) }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    // 項目不滿一排時整列置中
                    .frame(minWidth: geo.size.width)
                }
                .onAppear {
                    // 延到下一個 runloop：LazyHStack 需先完成佈局 scrollTo 才可靠
                    DispatchQueue.main.async {
                        proxy.scrollTo(currentPath, anchor: .center)
                    }
                }
                .onChange(of: currentPath) { _, path in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(path, anchor: .center)
                    }
                }
            }
        }
        .frame(height: 60)
        .background(.black.opacity(0.9))
    }
}

private struct FilmstripThumb: View {
    let item: PhotoItem
    let isCurrent: Bool
    let bookmarkData: Data?
    @State private var thumbnail: NSImage?

    var body: some View {
        Group {
            if let thumbnail {
                // HDR-aware：HLG 縮圖需要 EDR 路徑，SwiftUI Image 會壓暗
                HDRThumbnailImageView(image: thumbnail, video: item.isVideo)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .frame(width: 60, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isCurrent ? Color.accentColor : .clear, lineWidth: 2)
        )
        .opacity(isCurrent ? 1.0 : 0.6)
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .task(id: item.filePath) {
            if let cached = ThumbnailService.shared.cachedThumbnail(for: item.filePath) {
                thumbnail = cached
            } else {
                thumbnail = await ThumbnailService.shared.thumbnail(for: item.filePath, bookmarkData: bookmarkData)
            }
        }
    }
}
