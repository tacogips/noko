import AudioToolbox
import CoreAudio
import Foundation

private func property(_ selector: AudioObjectPropertySelector,
                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
-> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func deviceString(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) throws -> String {
    var address = property(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout.size(ofValue: value))
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
          let value, size == MemoryLayout.size(ofValue: value) else { throw Refusal.unavailable }
    return value.takeRetainedValue() as String
}

func nativeDevices() throws -> [OutputDevice] {
    var address = property(kAudioHardwarePropertyDevices)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else {
        throw Refusal.unavailable
    }
    let stride = UInt32(MemoryLayout<AudioDeviceID>.stride)
    guard size.isMultiple(of: stride), size <= stride * 100 else { throw Refusal.limit }
    if size == 0 { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size / stride))
    let filled = ids.withUnsafeMutableBytes { bytes in
        AudioObjectGetPropertyData(system, &address, 0, nil, &size, bytes.baseAddress!)
    }
    guard filled == noErr, size == ids.count * Int(stride), Set(ids).count == ids.count else {
        throw Refusal.changed
    }
    var result: [OutputDevice] = []
    for id in ids {
        var scope = property(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)
        var streams: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &scope, 0, nil, &streams) == noErr else {
            throw Refusal.unavailable
        }
        if streams == 0 { continue }
        let name = try deviceString(id, kAudioObjectPropertyName)
        let uid = try deviceString(id, kAudioDevicePropertyDeviceUID)
        result.append(OutputDevice(id: id, name: name, uid: uid, supported: true))
    }
    return result
}

func nativePlayback(_ pcm: Data, device: OutputDevice, cancellation: Cancellation) throws {
    try cancellation.check()
    var format = AudioStreamBasicDescription(
        mSampleRate: 16000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
        mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    var queue: AudioQueueRef?
    let completed = DispatchSemaphore(value: 0)
    let callbacks = DispatchQueue(label: "noko.apple.audio")
    guard AudioQueueNewOutputWithDispatchQueue(&queue, &format, 0, callbacks, { _, _ in completed.signal() }) == noErr,
          let queue else { throw Refusal.unavailable }
    var result: Result<Void, Error>
    do {
        var uid = device.uid as CFString
        let pointerSize = UInt32(MemoryLayout<CFString>.size)
        guard AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid, pointerSize) == noErr else {
            throw Refusal.unavailable
        }
        func confirmRoute() throws {
            var actual: Unmanaged<CFString>?
            var size = pointerSize
            guard AudioQueueGetProperty(queue, kAudioQueueProperty_CurrentDevice, &actual, &size) == noErr,
                  let actual, size == pointerSize,
                  sameText(actual.takeRetainedValue() as String, device.uid) else { throw Refusal.changed }
        }
        try confirmRoute()
        var buffer: AudioQueueBufferRef?
        guard AudioQueueAllocateBuffer(queue, UInt32(pcm.count), &buffer) == noErr, let buffer,
              buffer.pointee.mAudioDataBytesCapacity >= pcm.count else { throw Refusal.unavailable }
        pcm.copyBytes(to: buffer.pointee.mAudioData.assumingMemoryBound(to: UInt8.self), count: pcm.count)
        buffer.pointee.mAudioDataByteSize = UInt32(pcm.count)
        guard AudioQueueEnqueueBuffer(queue, buffer, 0, nil) == noErr else { throw Refusal.unavailable }
        try cancellation.check()
        guard AudioQueueStart(queue, nil) == noErr else { throw Refusal.failed }
        // A returned buffer can still be in the device's output pipeline.
        // Request a drain and acknowledge only when the queue has stopped.
        guard AudioQueueStop(queue, false) == noErr else { throw Refusal.failed }
        var returned = false
        while true {
            try cancellation.check()
            try confirmRoute()
            if !returned {
                returned = completed.wait(timeout: .now() + .milliseconds(20)) == .success
                if !returned { continue }
            }
            var running: UInt32 = 0
            var count = UInt32(MemoryLayout.size(ofValue: running))
            guard AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &running, &count) == noErr else {
                throw Refusal.failed
            }
            if running == 0 { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        result = .success(())
    } catch {
        result = .failure(error)
    }
    let stopped = AudioQueueStop(queue, true)
    let disposed = AudioQueueDispose(queue, true)
    guard disposed == noErr else { throw Refusal.failed }
    callbacks.sync {}
    try result.get()
    guard stopped == noErr else { throw Refusal.failed }
}
