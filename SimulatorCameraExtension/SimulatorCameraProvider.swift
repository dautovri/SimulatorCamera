//
//  SimulatorCameraProvider.swift
//  SimulatorCameraExtension
//
//  CMIOExtensionProvider + DeviceSource + StreamSource for the
//  "SimulatorCamera Virtual" camera. Emits frames at 1280x720 / 30fps
//  (with 1080p stream format option) to standard AVFoundation clients
//  such as the iOS Simulator.
//

import Foundation
import CoreMediaIO
import IOKit.audio
import os.log

private let kWhiteStripeHeight: Int = 10
private let kFrameRate: Int = 30

// Stable UUIDs so System Profiler / AVCaptureDevice see the same device
// across launches. Generated once with `uuidgen`.
private let kDeviceUUID = UUID(uuidString: "6F58C7E7-5C3A-4A0E-9F7E-9F0E3D8F1A0B")!
private let kStreamUUID = UUID(uuidString: "D2E4B9F1-7A3C-4D8E-A0B2-3F5E7D9C1B0A")!

// MARK: - Device Source

final class SimulatorCameraDeviceSource: NSObject, CMIOExtensionDeviceSource {

    private(set) var device: CMIOExtensionDevice!
    private var _streamSource: SimulatorCameraStreamSource!

    private var _streamingCounter: UInt32 = 0
    private var _timer: DispatchSourceTimer?
    private let _timerQueue = DispatchQueue(
        label: "com.dautov.SimulatorCameraExtension.timer",
        qos: .userInteractive,
        attributes: [],
        autoreleaseFrequency: .workItem,
        target: .global(qos: .userInteractive)
    )

    private var _videoDescription: CMFormatDescription!
    private var _bufferPool: CVPixelBufferPool!
    private var _bufferAuxAttributes: NSDictionary!

    private var _whiteStripeStartRow: UInt32 = 0
    private var _whiteStripeIsAscending: Bool = false

    /// State lock protecting streaming counter, active source, cached frames, and pools.
    private let _lock = NSLock()
    private var _activeSource: SimCamSourceKind = .testPattern

    private var _lastInjectedPixelBuffer: CVPixelBuffer?
    private var _lastInjectedFormatDescription: CMFormatDescription?
    private var _injectedBufferPool: CVPixelBufferPool?
    private var _injectedPoolWidth: Int = 0
    private var _injectedPoolHeight: Int = 0
    private var _injectedAuxAttributes: NSDictionary!

    var activeSource: SimCamSourceKind {
        get { _lock.lock(); defer { _lock.unlock() }; return _activeSource }
        set { _lock.lock(); _activeSource = newValue; _lock.unlock() }
    }

    init(localizedName: String) {
        super.init()

        self.device = CMIOExtensionDevice(
            localizedName: localizedName,
            deviceID: kDeviceUUID,
            legacyDeviceID: nil,
            source: self
        )

        let dims = CMVideoDimensions(width: 1280, height: 720)
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_32BGRA,
            width: dims.width,
            height: dims.height,
            extensions: nil,
            formatDescriptionOut: &_videoDescription
        )

        let pixelBufferAttributes: NSDictionary = [
            kCVPixelBufferWidthKey: dims.width,
            kCVPixelBufferHeightKey: dims.height,
            kCVPixelBufferPixelFormatTypeKey: _videoDescription.mediaSubType,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pixelBufferAttributes, &_bufferPool)

        let videoStreamFormat = CMIOExtensionStreamFormat(
            formatDescription: _videoDescription,
            maxFrameDuration: CMTime(value: 1, timescale: Int32(kFrameRate)),
            minFrameDuration: CMTime(value: 1, timescale: Int32(kFrameRate)),
            validFrameDurations: nil
        )
        _bufferAuxAttributes = [kCVPixelBufferPoolAllocationThresholdKey: 5]
        _injectedAuxAttributes = [kCVPixelBufferPoolAllocationThresholdKey: 5]

        _streamSource = SimulatorCameraStreamSource(
            localizedName: "SimulatorCamera.Video",
            streamID: kStreamUUID,
            streamFormat: videoStreamFormat,
            device: device
        )
        do {
            try device.addStream(_streamSource.stream)
        } catch {
            fatalError("Failed to add stream: \(error.localizedDescription)")
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let deviceProperties = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            deviceProperties.transportType = kIOAudioDeviceTransportTypeVirtual
        }
        if properties.contains(.deviceModel) {
            deviceProperties.model = "SimulatorCamera Virtual"
        }
        return deviceProperties
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {
        // No settable device properties in v1.0.
    }

    func startStreaming() {
        _lock.lock()
        _streamingCounter += 1
        let shouldStartTimer = (_streamingCounter == 1)
        _lock.unlock()

        Task { @MainActor in
            XPCListener.shared.isStreamRunning = true
        }

        guard shouldStartTimer else { return }

        _timer = DispatchSource.makeTimerSource(flags: .strict, queue: _timerQueue)
        _timer!.schedule(deadline: .now(), repeating: 1.0 / Double(kFrameRate), leeway: .seconds(0))

        _timer!.setEventHandler { [weak self] in
            guard let self else { return }
            self.tick()
        }
        _timer!.setCancelHandler { }
        _timer!.resume()
    }

    func stopStreaming() {
        _lock.lock()
        var shouldStopTimer = false
        if _streamingCounter > 1 {
            _streamingCounter -= 1
        } else {
            _streamingCounter = 0
            shouldStopTimer = true
            if let timer = _timer {
                timer.cancel()
                _timer = nil
            }
        }
        _lock.unlock()

        if shouldStopTimer {
            Task { @MainActor in
                XPCListener.shared.isStreamRunning = false
            }
        }
    }

    private func tick() {
        _lock.lock()
        let source = _activeSource
        let cachedBuffer = _lastInjectedPixelBuffer
        let cachedFmt = _lastInjectedFormatDescription
        let isStreaming = _streamingCounter > 0
        _lock.unlock()

        guard isStreaming else { return }

        if source == .testPattern {
            emitTestPatternFrame()
        } else if let cachedBuffer, let cachedFmt {
            emitPixelBuffer(cachedBuffer, formatDescription: cachedFmt)
        } else {
            // No external frame received yet — emit test pattern fallback so stream never stalls.
            emitTestPatternFrame()
        }
    }

    /// Generate one frame of the scrolling-white-stripe-on-black test pattern
    /// and push it to the active CMIOExtensionStream.
    private func emitTestPatternFrame() {
        var err: OSStatus = 0
        let now = CMClockGetTime(CMClockGetHostTimeClock())

        var pixelBuffer: CVPixelBuffer?
        err = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault,
            _bufferPool,
            _bufferAuxAttributes,
            &pixelBuffer
        )
        if err != 0 {
            os_log(.error, "out of pixel buffers \(err)")
            return
        }

        guard let pixelBuffer else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        var bufferPtr = CVPixelBufferGetBaseAddress(pixelBuffer)!
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        memset(bufferPtr, 0, rowBytes * height)

        let whiteStripeStartRow = _whiteStripeStartRow
        if _whiteStripeIsAscending {
            _whiteStripeStartRow = whiteStripeStartRow - 1
            _whiteStripeIsAscending = _whiteStripeStartRow > 0
        } else {
            _whiteStripeStartRow = whiteStripeStartRow + 1
            _whiteStripeIsAscending = _whiteStripeStartRow >= (UInt32(height) - UInt32(kWhiteStripeHeight))
        }
        bufferPtr += rowBytes * Int(whiteStripeStartRow)
        for _ in 0..<kWhiteStripeHeight {
            for _ in 0..<width {
                var white: UInt32 = 0xFFFFFFFF
                memcpy(bufferPtr, &white, MemoryLayout.size(ofValue: white))
                bufferPtr += MemoryLayout.size(ofValue: white)
            }
        }

        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var sbuf: CMSampleBuffer!
        var timingInfo = CMSampleTimingInfo()
        timingInfo.presentationTimeStamp = now
        timingInfo.duration = CMTime(value: 1, timescale: Int32(kFrameRate))
        err = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: _videoDescription,
            sampleTiming: &timingInfo,
            sampleBufferOut: &sbuf
        )
        if err == 0, let sbuf {
            _streamSource.stream.send(
                sbuf,
                discontinuity: [],
                hostTimeInNanoseconds: UInt64(now.seconds * Double(NSEC_PER_SEC))
            )
        }
    }

    private func emitPixelBuffer(_ pixelBuffer: CVPixelBuffer, formatDescription: CMFormatDescription) {
        var sbuf: CMSampleBuffer!
        var timingInfo = CMSampleTimingInfo()
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        timingInfo.presentationTimeStamp = now
        timingInfo.duration = CMTime(value: 1, timescale: Int32(kFrameRate))
        let err = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleTiming: &timingInfo,
            sampleBufferOut: &sbuf
        )
        if err == 0, let sbuf {
            _streamSource.stream.send(
                sbuf,
                discontinuity: [],
                hostTimeInNanoseconds: UInt64(now.seconds * Double(NSEC_PER_SEC))
            )
        }
    }

    /// Inject a frame pushed from the container app or CLI over XPC. BGRA bytes →
    /// CVPixelBuffer → CMSampleBuffer → CMIOExtensionStream.send.
    /// Caches the frame so future ticks re-emit the frame even if the source pauses.
    func injectFrame(_ frame: SimCamFrame) {
        guard frame.pixelFormat == kCVPixelFormatType_32BGRA else {
            os_log(.error, "injectFrame: unsupported pixel format \(frame.pixelFormat)")
            return
        }

        _lock.lock()

        // Maintain or recreate pixel buffer pool if dimensions changed.
        if _injectedBufferPool == nil || _injectedPoolWidth != frame.width || _injectedPoolHeight != frame.height {
            _injectedPoolWidth = frame.width
            _injectedPoolHeight = frame.height
            let pixelBufferAttributes: NSDictionary = [
                kCVPixelBufferWidthKey: frame.width,
                kCVPixelBufferHeightKey: frame.height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pixelBufferAttributes, &pool)
            _injectedBufferPool = pool
        }

        var pixelBuffer: CVPixelBuffer?
        if let pool = _injectedBufferPool {
            CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
                kCFAllocatorDefault,
                pool,
                _injectedAuxAttributes,
                &pixelBuffer
            )
        }

        if pixelBuffer == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                frame.width,
                frame.height,
                frame.pixelFormat,
                attrs as CFDictionary,
                &pixelBuffer
            )
        }

        guard let pb = pixelBuffer else {
            _lock.unlock()
            os_log(.error, "injectFrame: failed to obtain pixel buffer")
            return
        }

        CVPixelBufferLockBaseAddress(pb, [])
        if let dest = CVPixelBufferGetBaseAddress(pb) {
            let destRowBytes = CVPixelBufferGetBytesPerRow(pb)
            frame.bgraData.withUnsafeBytes { srcRaw in
                guard let src = srcRaw.baseAddress else { return }
                if destRowBytes == frame.bytesPerRow {
                    memcpy(dest, src, frame.bytesPerRow * frame.height)
                } else {
                    let copyBytes = min(destRowBytes, frame.bytesPerRow)
                    for row in 0..<frame.height {
                        memcpy(
                            dest.advanced(by: row * destRowBytes),
                            src.advanced(by: row * frame.bytesPerRow),
                            copyBytes
                        )
                    }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        var injectedFormat: CMFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &injectedFormat
        )
        guard fmtStatus == noErr, let injectedFormat else {
            _lock.unlock()
            os_log(.error, "injectFrame: format description create failed status=\(fmtStatus)")
            return
        }

        _lastInjectedPixelBuffer = pb
        _lastInjectedFormatDescription = injectedFormat
        let isStreaming = _streamingCounter > 0
        _lock.unlock()

        if isStreaming {
            emitPixelBuffer(pb, formatDescription: injectedFormat)
        }
    }
}

// MARK: - Stream Source

final class SimulatorCameraStreamSource: NSObject, CMIOExtensionStreamSource {

    private(set) var stream: CMIOExtensionStream!
    let device: CMIOExtensionDevice
    private let _streamFormat: CMIOExtensionStreamFormat

    init(
        localizedName: String,
        streamID: UUID,
        streamFormat: CMIOExtensionStreamFormat,
        device: CMIOExtensionDevice
    ) {
        self.device = device
        self._streamFormat = streamFormat
        super.init()
        self.stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: .source,
            clockType: .hostTime,
            source: self
        )
    }

    var formats: [CMIOExtensionStreamFormat] { [_streamFormat] }

    var activeFormatIndex: Int = 0 {
        didSet {
            if activeFormatIndex >= 1 { os_log(.error, "Invalid index") }
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let streamProperties = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            streamProperties.activeFormatIndex = 0
        }
        if properties.contains(.streamFrameDuration) {
            streamProperties.frameDuration = CMTime(value: 1, timescale: Int32(kFrameRate))
        }
        return streamProperties
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let activeFormatIndex = streamProperties.activeFormatIndex {
            self.activeFormatIndex = activeFormatIndex
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        true
    }

    func startStream() throws {
        guard let deviceSource = device.source as? SimulatorCameraDeviceSource else {
            fatalError("Unexpected source type \(String(describing: device.source))")
        }
        deviceSource.startStreaming()
    }

    func stopStream() throws {
        guard let deviceSource = device.source as? SimulatorCameraDeviceSource else {
            fatalError("Unexpected source type \(String(describing: device.source))")
        }
        deviceSource.stopStreaming()
    }
}

// MARK: - Provider Source

@objc(SimulatorCameraProviderSource)
final class SimulatorCameraProviderSource: NSObject, CMIOExtensionProviderSource {

    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: SimulatorCameraDeviceSource!
    private var connectedClients: Set<CMIOExtensionClient> = []
    private let clientLock = NSLock()

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = SimulatorCameraDeviceSource(localizedName: "SimulatorCamera Virtual")

        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            fatalError("Failed to add device: \(error.localizedDescription)")
        }

        let dev = deviceSource!
        Task { @MainActor [weak dev] in
            let listener = XPCListener.shared
            listener.onFrameReceived = { frame in
                dev?.injectFrame(frame)
            }
            listener.onSourceSwitched = { kind in
                dev?.activeSource = kind
            }
            listener.start()
        }
    }

    func connect(to client: CMIOExtensionClient) throws {
        clientLock.lock()
        connectedClients.insert(client)
        let count = connectedClients.count
        clientLock.unlock()
        Task { @MainActor in
            XPCListener.shared.connectedClientCount = count
        }
    }

    func disconnect(from client: CMIOExtensionClient) {
        clientLock.lock()
        connectedClients.remove(client)
        let count = connectedClients.count
        clientLock.unlock()
        Task { @MainActor in
            XPCListener.shared.connectedClientCount = count
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.providerManufacturer]
    }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let providerProperties = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) {
            providerProperties.manufacturer = "SimulatorCamera (open source)"
        }
        return providerProperties
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {
        // No settable properties in v1.0.
    }
}
