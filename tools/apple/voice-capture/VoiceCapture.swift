import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import Darwin

func fail(_ message: String) -> Never {
    let data = (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data()
    FileHandle.standardError.write(data + Data([10]))
    exit(1)
}

func deviceIDProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
}

func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
          let value else { return nil }
    return value.takeUnretainedValue() as String
}

func devices() -> [(AudioDeviceID, String, String, Bool)] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { fail("Cannot enumerate audio devices") }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { fail("Cannot enumerate audio devices") }
    var defaultID = AudioDeviceID(0)
    _ = deviceIDProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &defaultID)
    return ids.compactMap { id in
        var input = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var inputSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &input, 0, nil, &inputSize) == noErr, inputSize > 0 else { return nil }
        guard let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
              let name = stringProperty(id, kAudioObjectPropertyName) else { return nil }
        return (id, uid, name, id == defaultID)
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if args == ["devices"] {
    let entries = devices().map { ["uid": $0.1, "name": $0.2, "default": $0.3] as [String: Any] }
    guard let data = try? JSONSerialization.data(withJSONObject: entries) else { fail("Cannot encode devices") }
    FileHandle.standardOutput.write(data + Data([10]))
    exit(0)
}
guard args.first == "capture" else { fail("Usage: capture [--device UID] [--voice-processing true|false] | devices") }
var deviceUID: String?
var voiceProcessing = false
var index = 1
while index < args.count {
    guard index + 1 < args.count else { fail("Missing capture option value") }
    switch args[index] {
    case "--device": deviceUID = args[index + 1]
    case "--voice-processing":
        guard args[index + 1] == "true" || args[index + 1] == "false" else { fail("Invalid voice processing value") }
        voiceProcessing = args[index + 1] == "true"
    default: fail("Unknown capture option")
    }
    index += 2
}
let available = devices()
let selected = deviceUID.map { uid in available.first { $0.1 == uid } } ?? available.first { $0.3 }
guard let selected else { fail("Input device not found") }
let engine = AVAudioEngine()
let input = engine.inputNode
if voiceProcessing {
    do { try input.setVoiceProcessingEnabled(true) } catch { fail("Cannot enable voice processing: \(error.localizedDescription)") }
}
guard let unit = input.audioUnit else { fail("Cannot access input audio unit") }
var selectedID = selected.0
guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &selectedID, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else { fail("Cannot select input device") }
let sourceFormat = input.outputFormat(forBus: 0)
guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true), let converter = AVAudioConverter(from: sourceFormat, to: outputFormat) else { fail("Cannot configure audio conversion") }
input.installTap(onBus: 0, bufferSize: 4096, format: sourceFormat) { buffer, _ in
    let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16000 / sourceFormat.sampleRate)) + 32
    guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
    var supplied = false
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, inputStatus in
        if supplied { inputStatus.pointee = .noDataNow; return nil }
        supplied = true
        inputStatus.pointee = .haveData
        return buffer
    }
    guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData else { return }
    let count = Int(output.frameLength) * MemoryLayout<Int16>.size
    var length = UInt32(count).littleEndian
    FileHandle.standardOutput.write(Data(bytes: &length, count: 4))
    FileHandle.standardOutput.write(Data(bytes: samples[0], count: count))
}
FileHandle.standardOutput.write(Data("{\"protocol\":1,\"sampleRate\":16000,\"channels\":1,\"format\":\"s16le\"}\n".utf8))
do { try engine.start() } catch { fail("Cannot start microphone: \(error.localizedDescription)") }
let stop = DispatchSemaphore(value: 0)
signal(SIGTERM, SIG_IGN)
let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
signalSource.setEventHandler { stop.signal() }
signalSource.resume()
DispatchQueue.global().async {
    while !FileHandle.standardInput.availableData.isEmpty {}
    stop.signal()
}
stop.wait()
engine.stop()
input.removeTap(onBus: 0)
