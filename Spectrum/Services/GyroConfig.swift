import Foundation

// MARK: - GyroConfig
/// All configurable parameters for gyroflow-core stabilization.
/// Serialized to JSON and passed to gyrocore_load() via config_json.
struct GyroConfig: Codable {
    var readoutMs:            Double = 0      // RS readout time; 0 = auto from metadata
    var smooth:               Double = 0      // Global smoothness; 0 = default 0.5
    var gyroOffsetMs:         Double = 0      // Gyro-video sync offset
    var integrationMethod:    Int?   = nil    // nil=auto; 0=Complementary 1=Complementary2 2=VQF
    var imuOrientation:       String? = nil   // nil=auto from video metadata
    var fov:                  Double = 1.0    // FOV scale
    var lensCorrectionAmount: Double = 1.0    // 0.0–1.0
    var zoomingMethod:        Int    = 1      // 0=None 1=Dynamic 2=Static
    var zoomingAlgorithm:     Int    = 1      // 0=GaussianFilter 1=EnvelopeFollower (Dynamic only)
    var adaptiveZoom:         Double = 4.0    // Adaptive zoom window in seconds (Dynamic only)
    var maxZoom:              Double = 130.0  // Max zoom percent
    var maxZoomIterations:    Int    = 5
    var useGravityVectors:    Bool   = false
    var videoSpeed:           Double = 1.0
    var horizonLockEnabled:   Bool   = false
    var horizonLockAmount:    Double = 1.0    // 0.0–1.0
    var horizonLockRoll:      Double = 0      // Degrees
    var perAxis:              Bool   = false
    var smoothnessPitch:      Double = 0      // 0 = use global
    var smoothnessYaw:        Double = 0
    var smoothnessRoll:       Double = 0
    var lensDbDir:            String? = nil  // Dir containing camera_presets/ (e.g. Gyroflow.app)

    enum CodingKeys: String, CodingKey {
        case readoutMs            = "readout_ms"
        case smooth
        case gyroOffsetMs         = "gyro_offset_ms"
        case integrationMethod    = "integration_method"
        case imuOrientation       = "imu_orientation"
        case fov
        case lensCorrectionAmount = "lens_correction_amount"
        case zoomingMethod        = "zooming_method"
        case zoomingAlgorithm     = "zooming_algorithm"
        case adaptiveZoom         = "adaptive_zoom"
        case maxZoom              = "max_zoom"
        case maxZoomIterations    = "max_zoom_iterations"
        case useGravityVectors    = "use_gravity_vectors"
        case videoSpeed           = "video_speed"
        case horizonLockEnabled   = "horizon_lock_enabled"
        case horizonLockAmount    = "horizon_lock_amount"
        case horizonLockRoll      = "horizon_lock_roll"
        case perAxis              = "per_axis"
        case smoothnessPitch      = "smoothness_pitch"
        case smoothnessYaw        = "smoothness_yaw"
        case smoothnessRoll       = "smoothness_roll"
        case lensDbDir            = "lens_db_dir"
    }
}

// MARK: - GyroCoreProvider

/// Common interface for gyro stabilization cores.
/// Used by the GPU warp pipeline to render stabilized frames.
/// Sendable: instances are handed across renderQueue / gyroComputeQueue;
/// GyroCore is internally synchronized (readyLock + coreLock).
protocol GyroCoreProvider: AnyObject, Sendable {
    var isReady: Bool { get }
    var gyroVideoW: Float { get }
    var gyroVideoH: Float { get }
    var gyroFps: Double { get }
    var frameCount: Int { get }
    func computeMatrixAtTime(timeSec: Double) -> (UnsafeBufferPointer<Float>, Bool)?
    var frameFx: Float { get }
    var frameFy: Float { get }
    var frameCx: Float { get }
    var frameCy: Float { get }
    var frameK: [Float] { get }
    var distortionK: [Float] { get }
    var distortionModel: Int32 { get }
    var rLimit: Float { get }
    var frameFov: Float { get }
    var lensCorrectionAmount: Float { get }
    var lastFetchMs: Double { get }
    func stop()
}

extension GyroConfig {
    /// Lens database paths are host configuration, never an agent-supplied path.
    static let editableKeys: Set<String> = [
        "readout_ms", "smooth", "gyro_offset_ms", "integration_method", "imu_orientation",
        "fov", "lens_correction_amount", "zooming_method", "zooming_algorithm", "adaptive_zoom",
        "max_zoom", "max_zoom_iterations", "use_gravity_vectors", "video_speed",
        "horizon_lock_enabled", "horizon_lock_amount", "horizon_lock_roll", "per_axis",
        "smoothness_pitch", "smoothness_yaw", "smoothness_roll"
    ]

    static func applying(_ patch: [String:Any], to json: String?) throws -> GyroConfig {
        guard !patch.isEmpty else { throw SessionError("Expected gyro parameters") }
        if let unknown = patch.keys.first(where: { !editableKeys.contains($0) }) {
            throw SessionError("Unknown gyro parameter " + unknown)
        }
        let data = try json.map { Data($0.utf8) } ?? JSONEncoder().encode(GyroConfig())
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String:Any] else {
            throw SessionError("Invalid gyro configuration")
        }
        object.removeValue(forKey: "lens_db_dir")
        object.merge(patch) { _, new in new }
        return try JSONDecoder().decode(GyroConfig.self, from: JSONSerialization.data(withJSONObject:object))
    }

    func sessionJSON() throws -> String {
        guard (0...1).contains(smooth), (0...1).contains(smoothnessPitch),
              (0...1).contains(smoothnessYaw), (0...1).contains(smoothnessRoll),
              (0.1...2).contains(fov), (0...1).contains(lensCorrectionAmount),
              (0...2).contains(zoomingMethod), (0...1).contains(zoomingAlgorithm),
              (0.1...15).contains(adaptiveZoom), (100...300).contains(maxZoom),
              (1...20).contains(maxZoomIterations), (0.1...4).contains(videoSpeed),
              (0...1).contains(horizonLockAmount), (-180...180).contains(horizonLockRoll),
              (0...6).contains(integrationMethod ?? 0), gyroOffsetMs.isFinite, readoutMs.isFinite
        else { throw SessionError("Gyro parameter outside supported range") }
        if let orientation = imuOrientation, !orientation.isEmpty {
            guard orientation.utf8.count == 3, Set(orientation.uppercased()) == Set("XYZ")
            else { throw SessionError("Expected an XYZ axis permutation") }
        }
        var copy = self
        copy.lensDbDir = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(copy), as: UTF8.self)
    }
}
