import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

private let systemAudio = AudioObjectID(kAudioObjectSystemObject)

private func address(_ selector: AudioObjectPropertySelector,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
-> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                               mElement: kAudioObjectPropertyElementMain)
}

private func uintProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector)
throws -> UInt32 {
    var property = address(selector)
    var value: UInt32 = 0
    let expected = UInt32(MemoryLayout.size(ofValue: value))
    var size = expected
    guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr,
          size == expected else { throw VoiceFailure.inventory }
    return value
}

private func textProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector)
throws -> String {
    var property = address(selector)
    var value: Unmanaged<CFString>? = nil
    let expected = UInt32(MemoryLayout.size(ofValue: value))
    var size = expected
    guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr,
          let value else { throw VoiceFailure.inventory }
    let text = value.takeRetainedValue()
    guard size == expected, CFStringGetLength(text) <= voiceByteLimit else {
        throw VoiceFailure.inventory
    }
    return text as String
}

private func hasInput(_ device: AudioDeviceID) throws -> Bool {
    var property = address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
    var size: UInt32 = 0
    if !AudioObjectHasProperty(device, &property) { return false }
    guard AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size) == noErr,
          size.isMultiple(of: UInt32(MemoryLayout<AudioStreamID>.stride)) else {
        throw VoiceFailure.inventory
    }
    return size != 0
}

private func deviceIDs() throws -> [AudioDeviceID] {
    var property = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    let stride = UInt32(MemoryLayout<AudioDeviceID>.stride)
    guard AudioObjectGetPropertyDataSize(systemAudio, &property, 0, nil, &size) == noErr,
          size.isMultiple(of: stride), size <= voiceByteLimit else { throw VoiceFailure.inventory }
    if size == 0 { return [] }

    let expected = size
    var ids = [AudioDeviceID](repeating: 0, count: Int(size / stride))
    let status = ids.withUnsafeMutableBufferPointer {
        AudioObjectGetPropertyData(systemAudio, &property, 0, nil, &size, $0.baseAddress!)
    }
    guard status == noErr, size == expected, !ids.contains(kAudioObjectUnknown),
          Set(ids).count == ids.count else { throw VoiceFailure.inventory }
    return ids
}

private func readyDevice(_ device: VoiceDevice) -> Bool {
    guard (try? uintProperty(device.id, kAudioDevicePropertyDeviceIsAlive)) == 1,
          (try? hasInput(device.id)) == true,
          let uid = try? textProperty(device.id, kAudioDevicePropertyDeviceUID) else { return false }
    return uid.utf8.elementsEqual(device.uid.utf8)
}

private func currentDevice(_ unit: AudioUnit) -> AudioDeviceID? {
    var id: AudioDeviceID = kAudioObjectUnknown
    let expected = UInt32(MemoryLayout.size(ofValue: id))
    var size = expected
    guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                               0, &id, &size) == noErr, size == expected else { return nil }
    return id
}

private func authorize(_ callbacks: CaptureCallbacks) throws {
    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
        let done = DispatchSemaphore(value: 0)
        guard !callbacks.isStopping() else { return }
        AVCaptureDevice.requestAccess(for: .audio) { _ in done.signal() }
        while !callbacks.isStopping() {
            if done.wait(timeout: .now() + .milliseconds(50)) == .success { break }
        }
    }
    if !callbacks.isStopping(), AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
        throw VoiceFailure.permission
    }
}

// AVAudioEngine retains this state through its tap. Only the tap uses the
// converter. The owner closes common admission before stopping the engine,
// then waits on the conversion lock after removing the tap.
private final class InputTap: @unchecked Sendable {
    private let admission = NSLock()
    private let conversion = NSLock()
    private var accepting = false
    private let converter: AVAudioConverter
    private let source: AVAudioFormat
    private let output: AVAudioFormat
    private let callbacks: CaptureCallbacks

    init(converter: AVAudioConverter, source: AVAudioFormat, output: AVAudioFormat,
         callbacks: CaptureCallbacks) {
        self.converter = converter
        self.source = source
        self.output = output
        self.callbacks = callbacks
    }

    func activate() {
        admission.lock()
        accepting = true
        admission.unlock()
    }

    func drain() {
        admission.lock()
        accepting = false
        admission.unlock()
        conversion.lock()
        conversion.unlock()
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        admission.lock()
        let active = accepting
        admission.unlock()
        guard active, !callbacks.isStopping() else { return }
        guard conversion.try() else {
            // A callback already converting owns the only output buffer.
            // Never queue another source buffer behind a blocked writer.
            if !callbacks.isStopping() { callbacks.fail(.conversion) }
            return
        }
        defer { conversion.unlock() }
        guard !callbacks.isStopping() else { return }

        let frames = buffer.frameLength
        guard buffer.format == source, frames <= buffer.frameCapacity else {
            callbacks.fail(.deviceLost)
            return
        }
        if frames == 0 { return }
        let capacity = ceil(Double(frames) * (output.sampleRate / source.sampleRate)) + 32
        let maxFrames = voiceByteLimit / MemoryLayout<Int16>.stride
        guard capacity.isFinite, capacity > 0, capacity <= Double(maxFrames),
              let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(capacity)) else {
            callbacks.fail(.conversion)
            return
        }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, supplied, status == .haveData || status == .inputRanDry,
              pcm.frameLength <= pcm.frameCapacity, pcm.frameLength <= maxFrames else {
            callbacks.fail(.conversion)
            return
        }
        if pcm.frameLength == 0 { return } // the resampler may be buffering
        let framesOut = Int(pcm.frameLength)
        let list = pcm.audioBufferList.pointee
        guard list.mNumberBuffers == 1, list.mBuffers.mNumberChannels == 1,
              list.mBuffers.mDataByteSize >= framesOut * MemoryLayout<Int16>.stride,
              let data = list.mBuffers.mData else {
            callbacks.fail(.conversion)
            return
        }
        callbacks.receive(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int16.self), count: framesOut))
    }
}

private final class DeviceChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private let callbacks: CaptureCallbacks

    init(_ callbacks: CaptureCallbacks) {
        self.callbacks = callbacks
    }

    func changed() {
        lock.lock()
        defer { lock.unlock() }
        if active && !callbacks.isStopping() { callbacks.fail(.deviceLost) }
    }

    func finish() {
        lock.lock()
        active = false
        lock.unlock()
    }
}

// All methods belong to the common entry thread. The engine and observer
// closures retain their own callback references until their registrations end.
final class CaptureEndpoint {
    private let observerQueue = DispatchQueue(label: "noko.voice.device")
    private struct Listener {
        let device: AudioDeviceID
        var property: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private var listeners: [Listener] = []
    private var engine: AVAudioEngine?
    private var input: AVAudioInputNode?
    private var tap: InputTap?
    private var observer: NSObjectProtocol?
    private var changes: DeviceChanges?
    private var selected: VoiceDevice?
    private var processing = false

    func devices() throws -> [VoiceDevice] {
        let ids = try deviceIDs()
        if ids.isEmpty { return [] }
        let defaultID = try uintProperty(systemAudio, kAudioHardwarePropertyDefaultInputDevice)
        var entries: [VoiceDevice] = []
        var remaining = voiceByteLimit
        for id in ids {
            guard try hasInput(id) else { continue }
            let uid = try textProperty(id, kAudioDevicePropertyDeviceUID)
            let name = try textProperty(id, kAudioObjectPropertyName)
            let bytes = uid.utf8.count + name.utf8.count + 35
            guard !uid.isEmpty, bytes <= remaining else { throw VoiceFailure.inventory }
            remaining -= bytes
            entries.append(VoiceDevice(id: id, uid: uid, name: name, isDefault: id == defaultID))
        }
        return entries
    }

    func start(device: VoiceDevice, voiceProcessing: Bool, callbacks: CaptureCallbacks) throws {
        guard readyDevice(device) else { throw VoiceFailure.deviceLost }
        try authorize(callbacks)
        guard !callbacks.isStopping() else { return }

        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        self.input = input
        if input.isVoiceProcessingEnabled != voiceProcessing {
            do { try input.setVoiceProcessingEnabled(voiceProcessing) }
            catch { throw VoiceFailure.processing }
        }
        guard input.isVoiceProcessingEnabled == voiceProcessing else { throw VoiceFailure.processing }
        guard let unit = input.audioUnit else { throw VoiceFailure.selection }
        var id = device.id
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &id, UInt32(MemoryLayout.size(ofValue: id))) == noErr,
              currentDevice(unit) == device.id else { throw VoiceFailure.selection }

        let source = input.outputFormat(forBus: 0)
        let hardware = input.inputFormat(forBus: 0)
        guard Self.valid(source), Self.valid(hardware),
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: output) else {
            throw VoiceFailure.conversion
        }
        let tap = InputTap(converter: converter, source: source, output: output, callbacks: callbacks)
        let changes = DeviceChanges(callbacks)
        self.changes = changes
        try listen(device.id, address(kAudioDevicePropertyDeviceIsAlive), changes)
        try listen(device.id, address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput), changes)
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: nil) { _ in
            changes.changed()
        }
        guard !callbacks.isStopping() else { return }
        guard readyDevice(device), currentDevice(unit) == device.id else { throw VoiceFailure.deviceLost }
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in tap.receive(buffer) }
        self.tap = tap
        self.selected = device
        self.processing = voiceProcessing
        do { try engine.start() } catch { throw VoiceFailure.start }
        try check()
        guard input.outputFormat(forBus: 0) == source else { throw VoiceFailure.deviceLost }
    }

    func check() throws {
        guard let engine, let input, let selected, let unit = input.audioUnit, engine.isRunning,
              currentDevice(unit) == selected.id,
              (try? uintProperty(selected.id, kAudioDevicePropertyDeviceIsAlive)) == 1 else {
            throw VoiceFailure.deviceLost
        }
        guard input.isVoiceProcessingEnabled == processing else { throw VoiceFailure.processing }
    }

    func activate() {
        tap?.activate()
    }

    func stop() throws {
        // The common entry closed callback admission and interrupted writes.
        changes?.finish()
        engine?.stop()
        if let tap {
            input?.removeTap(onBus: 0)
            tap.drain()
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        var removed = true
        for var listener in listeners {
            if AudioObjectRemovePropertyListenerBlock(listener.device, &listener.property,
                                                      observerQueue, listener.block) != noErr {
                removed = false
            }
        }
        observerQueue.sync {}
        listeners.removeAll()
        observer = nil
        changes = nil
        tap = nil
        input = nil
        engine = nil
        selected = nil
        if !removed { throw VoiceFailure.shutdown }
    }

    private static func valid(_ format: AVAudioFormat) -> Bool {
        format.channelCount > 0 && format.sampleRate.isFinite && format.sampleRate > 0
    }

    private func listen(_ id: AudioDeviceID, _ property: AudioObjectPropertyAddress,
                        _ changes: DeviceChanges) throws {
        var installed = property
        let block: AudioObjectPropertyListenerBlock = { _, _ in changes.changed() }
        guard AudioObjectAddPropertyListenerBlock(id, &installed, observerQueue, block) == noErr else {
            throw VoiceFailure.deviceLost
        }
        listeners.append(Listener(device: id, property: installed, block: block))
    }
}
