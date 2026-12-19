import Cocoa
import CoreMedia
import FlutterMacOS
import VideoToolbox

/// Decodes H.264/H.265 access units with `VTDecompressionSession` and hands the
/// newest decoded frame to a `FlutterTexture`, so the Flutter side can paint the
/// remote screen with a plain `Texture` widget.
///
/// The agent sends Annex-B access units (start-code prefixed NALs) with the
/// parameter sets in-band on keyframes, i.e. the `hev1`/`avc3` style. VideoToolbox
/// wants a `CMVideoFormatDescription` plus length-prefixed sample data, so this
/// plugin strips the parameter sets, (re)builds the format description when they
/// change, converts the remaining NALs to 4-byte-length form and submits the
/// sample buffer.
public class FrekVideoPlugin: NSObject, FlutterPlugin, FlutterTexture {
  private static let channelName = "org.frek.remote/video"

  private let lock = NSLock()
  private weak var registry: FlutterTextureRegistry?
  private var channel: FlutterMethodChannel?
  private var textureId: Int64 = -1

  private var session: VTDecompressionSession?
  private var format: CMVideoFormatDescription?
  private var parameterSets: Data?
  private var codec: String = "hevc"

  private var latest: CVPixelBuffer?
  private var reportedWidth = 0
  private var reportedHeight = 0
  private var decodedFrames = 0
  private var droppedFrames = 0
  private var awaitingKeyframe = true
  private var lastErrorReport = Date.distantPast
  /// Test hook: corrupt the next access unit to exercise the recovery path.
  private var corruptNext = false

  // Frame-path tracing. Off unless the shell asks for it; while off every hook
  // below is one boolean test, so decoding and presenting are unchanged.
  private var traceEnabled = false
  private var traceTimer: Timer?
  private var traceDecoded = 0
  private var traceCoalesced = 0
  /// `[pts, decode, hold, gap]` per picture the engine pulled, in microseconds.
  private var traceSamples: [[Int64]] = []
  /// Submit time of each access unit, keyed by pts, for the decode/hold split.
  private var traceSubmittedAt: [UInt64: UInt64] = [:]
  private var traceLastPresentUs: UInt64 = 0
  /// Bookkeeping for the picture currently held for the engine.
  private var latestPtsUs: UInt64 = 0
  private var latestSubmittedUs: UInt64 = 0
  private var latestDecodeUs: UInt64 = 0

  public static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = FrekVideoPlugin()
    plugin.registry = registrar.textures
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: registrar.messenger)
    plugin.channel = channel
    registrar.addMethodCallDelegate(plugin, channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "create":
      let id = registry?.register(self) ?? -1
      textureId = id
      result(["textureId": id])
    case "configure":
      let args = call.arguments as? [String: Any] ?? [:]
      let codecName = (args["codec"] as? String) ?? "hevc"
      configure(codec: codecName)
      result(nil)
    case "push":
      guard let args = call.arguments as? [String: Any],
        let typed = args["data"] as? FlutterStandardTypedData
      else {
        result(FlutterError(code: "bad_args", message: "push needs data", details: nil))
        return
      }
      let ptsUs = UInt64((args["ptsUs"] as? NSNumber)?.uint64Value ?? 0)
      let keyframe = (args["keyframe"] as? Bool) ?? false
      do {
        try push(bytes: [UInt8](typed.data), ptsUs: ptsUs, keyframe: keyframe)
        result(nil)
      } catch {
        reportError("\(error)")
        result(
          FlutterError(code: "decode", message: "\(error)", details: nil))
      }
    case "setTrace":
      let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? false
      setTrace(enabled)
      result(nil)
    case "debugCorruptNext":
      lock.lock()
      corruptNext = true
      lock.unlock()
      result(nil)
    case "dispose":
      teardown()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - FlutterTexture

  public func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    guard let buffer = latest else { return nil }
    latest = nil
    if traceEnabled {
      // This is the shell's only sight of the present edge: the engine takes
      // the picture for the frame it is compositing right now.
      let now = Self.monotonicUs()
      let gap = traceLastPresentUs == 0 ? 0 : now &- traceLastPresentUs
      let hold = latestSubmittedUs == 0 ? 0 : now &- latestSubmittedUs
      traceSamples.append([
        Int64(bitPattern: latestPtsUs), Int64(bitPattern: latestDecodeUs), Int64(bitPattern: hold),
        Int64(bitPattern: gap),
      ])
      traceLastPresentUs = now
    }
    return Unmanaged.passRetained(buffer)
  }

  // MARK: - Frame-path tracing

  /// Microseconds on a monotonic clock; only differences of these are used.
  private static func monotonicUs() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds / 1000
  }

  private func setTrace(_ enabled: Bool) {
    lock.lock()
    traceEnabled = enabled
    traceDecoded = 0
    traceCoalesced = 0
    traceSamples.removeAll()
    traceSubmittedAt.removeAll()
    traceLastPresentUs = 0
    lock.unlock()
    traceTimer?.invalidate()
    traceTimer = nil
    guard enabled else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.traceEnabled else { return }
      self.traceTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
        self?.emitTraceWindow()
      }
    }
  }

  /// Hands one second of present-stage counters to Dart and starts the next.
  private func emitTraceWindow() {
    lock.lock()
    let decoded = traceDecoded
    let coalesced = traceCoalesced
    let samples = traceSamples
    traceDecoded = 0
    traceCoalesced = 0
    traceSamples.removeAll(keepingCapacity: true)
    // An access unit that never produced a picture (a decode failure, or the
    // parameter-set pre-roll) would otherwise leak its submit time.
    let now = Self.monotonicUs()
    if now > 5_000_000 {
      let cutoff = now - 5_000_000
      traceSubmittedAt = traceSubmittedAt.filter { $0.value >= cutoff }
    }
    lock.unlock()
    guard decoded > 0 || !samples.isEmpty else { return }
    channel?.invokeMethod(
      "trace",
      arguments: [
        "decoded": decoded,
        "presented": samples.count,
        "coalesced": coalesced,
        "samples": samples,
      ])
  }

  // MARK: - Session management

  private func configure(codec name: String) {
    teardownSession()
    codec = name.lowercased().contains("h264") || name.lowercased().contains("avc") ? "h264" : "hevc"
    parameterSets = nil
    awaitingKeyframe = true
    lock.lock()
    decodedFrames = 0
    droppedFrames = 0
    latest = nil
    traceSubmittedAt.removeAll()
    traceLastPresentUs = 0
    lock.unlock()
  }

  private func teardownSession() {
    if let session {
      VTDecompressionSessionInvalidate(session)
    }
    session = nil
    format = nil
  }

  private func teardown() {
    teardownSession()
    parameterSets = nil
    traceTimer?.invalidate()
    traceTimer = nil
    lock.lock()
    latest = nil
    traceEnabled = false
    traceSamples.removeAll()
    traceSubmittedAt.removeAll()
    lock.unlock()
    if textureId >= 0 {
      registry?.unregisterTexture(textureId)
      textureId = -1
    }
  }

  // MARK: - Decoding

  private enum DecodeFailure: Error, CustomStringConvertible {
    case noParameterSets
    case badAccessUnit(String)
    case formatDescription(OSStatus)
    case session(OSStatus)
    case sampleBuffer(OSStatus)

    var description: String {
      switch self {
      case .noParameterSets: return "no parameter sets yet"
      case .badAccessUnit(let detail): return "bad access unit: \(detail)"
      case .formatDescription(let status): return "format description failed (\(status))"
      case .session(let status): return "decompression session failed (\(status))"
      case .sampleBuffer(let status): return "sample buffer failed (\(status))"
      }
    }
  }

  private var loggedFirstUnit = false

  private func debugLog(_ message: String) {
    NSLog("[frek_video] %@", message)
  }

  private func push(bytes: [UInt8], ptsUs: UInt64, keyframe: Bool) throws {
    var data = bytes
    lock.lock()
    let corrupt = corruptNext
    corruptNext = false
    if traceEnabled { traceSubmittedAt[ptsUs] = Self.monotonicUs() }
    lock.unlock()
    if corrupt, data.count > 64 {
      // Simulated damage: keep the header, wreck the slice payload.
      for index in stride(from: data.count / 2, to: data.count, by: 7) {
        data[index] = data[index] ^ 0xFF
      }
    }

    let units = Self.splitAnnexB(data)
    if units.isEmpty { throw DecodeFailure.badAccessUnit("no start codes") }
    if !loggedFirstUnit {
      loggedFirstUnit = true
      let types = units.prefix(6).map { Self.nalType($0, codec: codec) }
      debugLog(
        "first AU: bytes=\(data.count) units=\(units.count) types=\(types) codec=\(codec) keyframe=\(keyframe)"
      )
    }

    var pictures: [ArraySlice<UInt8>] = []
    var sets: [ArraySlice<UInt8>] = []
    for unit in units {
      let type = Self.nalType(unit, codec: codec)
      if codec == "hevc" {
        if type == 32 || type == 33 || type == 34 { sets.append(unit) } else { pictures.append(unit) }
      } else {
        if type == 7 || type == 8 { sets.append(unit) } else { pictures.append(unit) }
      }
    }

    if !sets.isEmpty {
      let joined = sets.reduce(into: Data()) { $0.append(contentsOf: $1) }
      if joined != parameterSets {
        try rebuildFormat(from: sets)
        parameterSets = joined
        debugLog(
          "format description: \(reportedWidth)x\(reportedHeight) from \(sets.count) parameter sets"
        )
      }
    }

    guard format != nil else {
      // Everything before the first keyframe carries no parameter sets; that is
      // the normal pre-roll, not a failure to report upstream.
      lock.lock()
      awaitingKeyframe = true
      droppedFrames += 1
      lock.unlock()
      return
    }
    if pictures.isEmpty { return }

    var avcc = Data()
    for picture in pictures {
      var length = UInt32(picture.count).bigEndian
      withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
      avcc.append(contentsOf: picture)
    }

    let sample = try makeSampleBuffer(avcc, ptsUs: ptsUs)
    let session = try ensureSession()
    var infoFlags = VTDecodeInfoFlags()
    let status = VTDecompressionSessionDecodeFrame(
      session,
      sampleBuffer: sample,
      flags: [._EnableAsynchronousDecompression],
      frameRefcon: nil,
      infoFlagsOut: &infoFlags
    )
    if status != noErr {
      debugLog("decode submit failed status=\(status) au=\(avcc.count) pictures=\(pictures.count)")
      throw DecodeFailure.session(status)
    }
    lock.lock()
    awaitingKeyframe = false
    if keyframe { droppedFrames = 0 }
    lock.unlock()
  }

  private func rebuildFormat(from sets: [ArraySlice<UInt8>]) throws {
    teardownSession()
    // The parameter set bytes must stay at a stable address for the duration of
    // the CoreMedia call, so copy them into explicit allocations.
    let arrays = sets.map { Array($0) }.filter { !$0.isEmpty }
    guard !arrays.isEmpty else { throw DecodeFailure.badAccessUnit("empty parameter sets") }

    var allocations: [UnsafeMutablePointer<UInt8>] = []
    for array in arrays {
      let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: array.count)
      buffer.initialize(from: array, count: array.count)
      allocations.append(buffer)
    }
    defer { allocations.forEach { $0.deallocate() } }

    let pointers: [UnsafePointer<UInt8>] = allocations.map { UnsafePointer($0) }
    var sizes = arrays.map { $0.count }
    var description: CMVideoFormatDescription?
    let status: OSStatus = pointers.withUnsafeBufferPointer { pointerBuffer in
      sizes.withUnsafeBufferPointer { sizeBuffer in
        if codec == "hevc" {
          return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: arrays.count,
            parameterSetPointers: pointerBuffer.baseAddress!,
            parameterSetSizes: sizeBuffer.baseAddress!,
            nalUnitHeaderLength: 4,
            extensions: nil,
            formatDescriptionOut: &description
          )
        }
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: kCFAllocatorDefault,
          parameterSetCount: arrays.count,
          parameterSetPointers: pointerBuffer.baseAddress!,
          parameterSetSizes: sizeBuffer.baseAddress!,
          nalUnitHeaderLength: 4,
          formatDescriptionOut: &description
        )
      }
    }
    guard status == noErr, let description else {
      throw DecodeFailure.formatDescription(status)
    }
    format = description
    if let dimensions = Self.dimensions(of: description) {
      reportedWidth = dimensions.width
      reportedHeight = dimensions.height
    }
  }

  private func ensureSession() throws -> VTDecompressionSession {
    if let session { return session }
    guard let format else { throw DecodeFailure.noParameterSets }

    let attributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var callback = VTDecompressionOutputCallbackRecord(
      decompressionOutputCallback: frekDecodeCallback,
      decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
    )
    var created: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: format,
      decoderSpecification: nil,
      imageBufferAttributes: attributes as CFDictionary,
      outputCallback: &callback,
      decompressionSessionOut: &created
    )
    guard status == noErr, let created else { throw DecodeFailure.session(status) }
    VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    session = created
    return created
  }

  private func makeSampleBuffer(_ avcc: Data, ptsUs: UInt64) throws -> CMSampleBuffer {
    guard let format else { throw DecodeFailure.noParameterSets }
    var block: CMBlockBuffer?
    var status = CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault,
      memoryBlock: nil,
      blockLength: avcc.count,
      blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil,
      offsetToData: 0,
      dataLength: avcc.count,
      flags: 0,
      blockBufferOut: &block
    )
    guard status == kCMBlockBufferNoErr, let block else {
      debugLog("block buffer failed status=\(status)")
      throw DecodeFailure.sampleBuffer(status)
    }
    status = avcc.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return OSStatus(-1) }
      return CMBlockBufferReplaceDataBytes(
        with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
    }
    guard status == kCMBlockBufferNoErr else { throw DecodeFailure.sampleBuffer(status) }

    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
      decodeTimeStamp: .invalid
    )
    var size = avcc.count
    var sample: CMSampleBuffer?
    status = CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault,
      dataBuffer: block,
      formatDescription: format,
      sampleCount: 1,
      sampleTimingEntryCount: 1,
      sampleTimingArray: &timing,
      sampleSizeEntryCount: 1,
      sampleSizeArray: &size,
      sampleBufferOut: &sample
    )
    guard status == noErr, let sample else { throw DecodeFailure.sampleBuffer(status) }
    return sample
  }

  /// Called from VideoToolbox's own queue.
  fileprivate func deliver(_ image: CVImageBuffer, ptsUs: UInt64) {
    lock.lock()
    // A picture still held here was replaced before the engine ever took it,
    // i.e. it never reached the screen.
    let replaced = latest != nil
    latest = image
    decodedFrames += 1
    let frames = decodedFrames
    let width = reportedWidth
    let height = reportedHeight
    if traceEnabled {
      traceDecoded += 1
      if replaced { traceCoalesced += 1 }
      latestPtsUs = ptsUs
      latestSubmittedUs = traceSubmittedAt.removeValue(forKey: ptsUs) ?? 0
      latestDecodeUs =
        latestSubmittedUs == 0 ? 0 : Self.monotonicUs() &- latestSubmittedUs
    }
    lock.unlock()

    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      if self.textureId >= 0 {
        self.registry?.textureFrameAvailable(self.textureId)
      }
      if frames == 1 || frames % 30 == 0 {
        self.channel?.invokeMethod(
          "decoded",
          arguments: ["frames": frames, "width": width, "height": height])
      }
    }
  }

  fileprivate func reportError(_ message: String) {
    debugLog("decode error: \(message)")
    lock.lock()
    let now = Date()
    let shouldReport = now.timeIntervalSince(lastErrorReport) > 0.25
    if shouldReport { lastErrorReport = now }
    awaitingKeyframe = true
    droppedFrames += 1
    lock.unlock()
    guard shouldReport else { return }
    DispatchQueue.main.async { [weak self] in
      self?.channel?.invokeMethod("decodeError", arguments: ["message": message])
    }
  }

  // MARK: - Annex B helpers

  /// Ranges of NAL payloads (start codes removed) in wire order.
  static func splitAnnexB(_ bytes: [UInt8]) -> [ArraySlice<UInt8>] {
    // Both the delimiter's first byte and the payload's first byte per unit: a
    // payload ends where the *next delimiter* begins, never at its payload.
    var ranges: [(delimiter: Int, payload: Int)] = []
    var index = 0
    while index + 2 < bytes.count {
      if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
        ranges.append((index, index + 3))
        index += 3
        continue
      }
      if index + 3 < bytes.count, bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 0,
        bytes[index + 3] == 1
      {
        ranges.append((index, index + 4))
        index += 4
        continue
      }
      index += 1
    }
    guard !ranges.isEmpty else { return [] }
    var units: [ArraySlice<UInt8>] = []
    for (position, range) in ranges.enumerated() {
      var end = position + 1 < ranges.count ? ranges[position + 1].delimiter : bytes.count
      // Drop the trailing_zero_8bits that pad a NAL to the next delimiter.
      while end > range.payload, bytes[end - 1] == 0 { end -= 1 }
      guard end > range.payload else { continue }
      units.append(bytes[range.payload..<end])
    }
    return units
  }

  static func nalType(_ unit: ArraySlice<UInt8>, codec: String) -> Int {
    guard let first = unit.first else { return -1 }
    return codec == "hevc" ? Int((first >> 1) & 0x3F) : Int(first & 0x1F)
  }

  static func dimensions(of format: CMVideoFormatDescription) -> (width: Int, height: Int)? {
    let size = CMVideoFormatDescriptionGetDimensions(format)
    guard size.width > 0, size.height > 0 else { return nil }
    return (Int(size.width), Int(size.height))
  }
}

private func frekDecodeCallback(
  refCon: UnsafeMutableRawPointer?,
  sourceFrameRefCon: UnsafeMutableRawPointer?,
  status: OSStatus,
  infoFlags: VTDecodeInfoFlags,
  imageBuffer: CVImageBuffer?,
  presentationTimeStamp: CMTime,
  presentationDuration: CMTime
) {
  guard let refCon else { return }
  let plugin = Unmanaged<FrekVideoPlugin>.fromOpaque(refCon).takeUnretainedValue()
  if status != noErr {
    plugin.reportError("VideoToolbox decode status \(status)")
    return
  }
  if let imageBuffer {
    // The timing info handed to VideoToolbox round-trips unchanged, so the pts
    // identifies the access unit this picture came from.
    let ptsUs =
      presentationTimeStamp.timescale == 1_000_000 ? UInt64(max(0, presentationTimeStamp.value)) : 0
    plugin.deliver(imageBuffer, ptsUs: ptsUs)
  }
}
