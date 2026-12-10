import AudioToolbox
import CAudioIO
import CoreAudio
import Foundation

enum PipelineError: LocalizedError {
    case audioUnit(String, OSStatus)
    case noVirtualMic
    case noMicrophone

    var errorDescription: String? {
        switch self {
        case let .audioUnit(step, status): return "Audio error while \(step) (\(status))."
        case .noVirtualMic: return "The Mac Voice Isolator driver is not installed."
        case .noMicrophone: return "No microphone found."
        }
    }
}

/// Owns the two AUHAL units (real mic in, virtual mic out) and the processor
/// thread that connects them.
final class AudioPipeline {
    private let io: UnsafeMutablePointer<vi_io>
    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?
    private(set) var processor: Processor?
    private(set) var inputDevice: AudioDevice?
    /// Loaded models, kept across start/stop so a new dictation starts at once.
    let modelCache = ModelCache()

    init() {
        // ~1.3 s of headroom in each ring; at most 8192 frames per mic callback.
        io = vi_io_create(65536, 65536, 8192)!
    }

    deinit {
        stop()
        vi_io_destroy(io)
    }

    var isRunning: Bool { processor != nil }

    func start(input: AudioDevice, output: AudioDevice, models: ModelFiles?,
               options: ProcessingOptions, voiceSample: [Float]?) throws {
        stop()
        vi_io_reset(io)

        do {
            let inRate = try makeInputUnit(device: input.id)
            try makeOutputUnit(device: output.id)

            let processor = Processor(io: io, inputRate: inRate, models: models, cache: modelCache)
            processor.update(options: options)
            processor.update(voiceSample: voiceSample)
            processor.start()
            self.processor = processor
            inputDevice = input

            try check(AudioOutputUnitStart(outputUnit!), "starting the virtual mic")
            try check(AudioOutputUnitStart(inputUnit!), "starting the microphone")
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let u = inputUnit {
            AudioOutputUnitStop(u)
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
        }
        if let u = outputUnit {
            AudioOutputUnitStop(u)
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
        }
        inputUnit = nil
        outputUnit = nil
        io.pointee.input_unit = nil
        processor?.stop()
        processor = nil
        inputDevice = nil
    }

    func takeLevels() -> (input: Float, output: Float) {
        (vi_io_take_input_peak(io), vi_io_take_output_peak(io))
    }

    var underruns: UInt32 { io.pointee.underruns }
    var overflows: UInt32 { io.pointee.overflows }

    // MARK: - AUHAL setup

    private func newHALUnit() throws -> AudioUnit {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw PipelineError.audioUnit("finding the HAL unit", -1)
        }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &unit), "creating an audio unit")
        return unit!
    }

    /// Returns the mic's sample rate.
    private func makeInputUnit(device: AudioDeviceID) throws -> Double {
        let unit = try newHALUnit()
        inputUnit = unit

        var enable: UInt32 = 1
        var disable: UInt32 = 0
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                       &enable, UInt32(MemoryLayout<UInt32>.size)), "enabling mic input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                       &disable, UInt32(MemoryLayout<UInt32>.size)), "disabling mic output")

        var dev = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "selecting the microphone")

        // The HAL unit does not resample on the input side, so ask for the
        // device's own rate and convert later.
        var hw = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                       &hw, &size), "reading the microphone format")
        let rate = hw.mSampleRate > 0 ? hw.mSampleRate : 48000

        var fmt = monoFloat(rate: rate, channels: 1)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                       &fmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                  "setting the microphone format")

        var maxFrames: UInt32 = 8192
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                             &maxFrames, UInt32(MemoryLayout<UInt32>.size))

        try check(vi_attach_input(io, unit), "attaching the microphone callback")
        try check(AudioUnitInitialize(unit), "initializing the microphone")
        return rate
    }

    private func makeOutputUnit(device: AudioDeviceID) throws {
        let unit = try newHALUnit()
        outputUnit = unit

        var dev = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "selecting the virtual mic")

        var fmt = monoFloat(rate: Double(Processor.rate), channels: 2)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                       &fmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                  "setting the virtual mic format")

        try check(vi_attach_output(io, unit), "attaching the virtual mic callback")
        try check(AudioUnitInitialize(unit), "initializing the virtual mic")
    }

    /// Non-interleaved 32-bit float.
    private func monoFloat(rate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0)
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr {
            throw PipelineError.audioUnit(step, status)
        }
    }
}
