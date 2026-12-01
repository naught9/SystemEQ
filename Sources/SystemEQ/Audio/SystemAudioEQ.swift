import CoreAudio
import EQCore
import Foundation
import Observation
import os
import Synchronization

private let log = Logger(subsystem: "com.jakemclain.SystemEQ", category: "audio")

/// Routes all system audio through an `EQProcessor`.
///
/// A muted global process tap captures every app's output (except our own), and a private
/// aggregate device built on the current default output device plays the processed audio.
/// If this app quits or crashes, macOS removes the tap and audio goes straight to the device again.
/// The tap keeps muting while it exists even if our playback stops, so a watchdog removes it
/// when the render callback stalls while other apps are playing, and the chain is rebuilt when
/// Core Audio or the device restarts.
@Observable @MainActor
final class SystemAudioEQ {
    enum State: Equatable {
        case stopped
        case running(outputDevice: String)
        case failed(String)
    }

    private(set) var state = State.stopped
    let processor = EQProcessor()
    /// Post-EQ audio for the visualizers.
    let meterBuffer = AudioRingBuffer()
    private(set) var sampleRate = 48_000.0

    /// This app's Core Audio process, which the tap excludes.
    private var ownProcess = AudioObjectID.unknown
    private var tapID = AudioObjectID.unknown
    private var tapUID: String?
    /// UIDs of every tap we've created that isn't confirmed destroyed. A tap created while Core Audio
    /// is reconfiguring a device can survive `AudioHardwareDestroyProcessTap` and keep muting
    /// everything, so leftovers are found in the system's tap list and destroyed until they're gone.
    private var ownedTaps: Set<String> = []
    private var sweep: DispatchWorkItem?
    /// The device the current chain plays on, so redundant default-device notifications are ignored.
    private var outputDevice = AudioObjectID.unknown
    private var aggregateID = AudioObjectID.unknown
    private var ioProcID: AudioDeviceIOProcID?
    private var systemListeners: [(AudioObjectPropertySelector, AudioObjectPropertyListenerBlock)] = []
    private var deviceListeners: [(AudioObjectID, AudioObjectPropertySelector, AudioObjectPropertyListenerBlock)] = []

    private let heartbeat = RenderHeartbeat()
    private var watchdog: DispatchSourceTimer?
    private var lastCycles = 0
    private var lastCycleTime = SuspendingClock.now
    private var builtAt = SuspendingClock.now
    private var retry: DispatchWorkItem?
    private var deviceChange: DispatchWorkItem?
    private var deviceChangeForced = false
    private var consecutiveFailures = 0
    /// The default output device when retries ran out. Nothing rebuilds until the user switches to
    /// another output, turns the EQ on again or Core Audio restarts, so a persistent problem can't
    /// keep cutting audio out.
    private var gaveUpOn: AudioObjectID?
    private var recoveringServiceRestart = false

    /// How long the render callback may go uncalled before the tap is removed.
    private static let stallLimit = Duration.milliseconds(1500)
    /// Delays between attempts to recover from a stall or failed start, after which we give up.
    private static let retryDelays: [Double] = [1, 3, 10, 30]
    /// Device changes arrive in bursts (Bluetooth handoffs, wake from sleep), and building while
    /// Core Audio is still reconfiguring fails, so rebuilds wait for the burst to settle.
    private static let deviceChangeDelay = 0.5
    /// How often leftover taps are retried until they're destroyed.
    private static let sweepInterval = 2.0

    var isRunning: Bool {
        if case .running = state { true } else { false }
    }

    func start() {
        stop()
        consecutiveFailures = 0
        gaveUpOn = nil
        watchSystem()
        rebuild()
    }

    func stop() {
        for (selector, listener) in systemListeners {
            var address = AudioObjectPropertyAddress(selector)
            AudioObjectRemovePropertyListenerBlock(.system, &address, .main, listener)
        }
        systemListeners = []
        retry?.cancel()
        retry = nil
        deviceChange?.cancel()
        deviceChange = nil
        recoveringServiceRestart = false
        tearDown()
        state = .stopped
    }

    private func rebuild() {
        retry?.cancel()
        retry = nil
        deviceChange?.cancel()
        deviceChange = nil
        tearDown()
        do {
            try build()
        } catch {
            log.error("Starting failed: \(error.localizedDescription, privacy: .public)")
            fail(error.localizedDescription)
        }
    }

    /// Removes the chain so system audio plays unprocessed, then tries again after a delay, backing off.
    /// Gives up after a few attempts so a persistent problem doesn't keep cutting audio out.
    private func fail(_ reason: String) {
        tearDown()
        guard consecutiveFailures < Self.retryDelays.count else {
            log.error("Giving up after \(self.consecutiveFailures, privacy: .public) attempts")
            gaveUpOn = (try? AudioObjectID.defaultOutputDevice()) ?? .unknown
            state = .failed("\(reason). Switch outputs or turn the EQ off and on to try again.")
            return
        }
        state = .failed("\(reason). Retrying…")
        let delay = Self.retryDelays[consecutiveFailures]
        consecutiveFailures += 1
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.systemListeners.isEmpty, !self.recoveringServiceRestart else { return }
                self.rebuild()
            }
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Rebuilds once a burst of device notifications settles. Unless `force` is set (a device died),
    /// the rebuild is skipped when we're already playing on the default output device.
    /// After giving up, only a switch to a different output starts over.
    private func scheduleDeviceRebuild(force: Bool) {
        deviceChangeForced = deviceChangeForced || force
        deviceChange?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.systemListeners.isEmpty, !self.recoveringServiceRestart else { return }
                let forced = self.deviceChangeForced
                self.deviceChangeForced = false
                self.deviceChange = nil
                let device = try? AudioObjectID.defaultOutputDevice()
                if let gaveUpOn = self.gaveUpOn {
                    guard let device, device != gaveUpOn else { return }
                    log.info("The output changed after giving up; starting over")
                    self.gaveUpOn = nil
                    self.consecutiveFailures = 0
                } else if !forced, self.isRunning, device == self.outputDevice {
                    return
                }
                self.rebuild()
            }
        }
        deviceChange = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.deviceChangeDelay, execute: work)
    }

    private func build() throws {
        let outputDevice = try AudioObjectID.defaultOutputDevice()
        let outputUID = try outputDevice.readString(kAudioDevicePropertyDeviceUID)
        let outputName = (try? outputDevice.readString(kAudioObjectPropertyName)) ?? outputUID

        // Exclude ourselves, or the tap would capture the processed audio we play and feed it back in.
        ownProcess = try AudioObjectID.currentProcess()
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
        description.name = "SystemEQ"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .muted
        // Recorded before creating, so a tap is swept up even if creation half-fails.
        let uid = description.uuid.uuidString.uppercased()
        ownedTaps.insert(uid)
        tapUID = uid
        try check(AudioHardwareCreateProcessTap(description, &tapID), "Creating the system audio tap")

        let tapFormat = try tapID.read(kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        let tapChannels = Int(tapFormat.mChannelsPerFrame)

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SystemEQ",
            kAudioAggregateDeviceUIDKey: "SystemEQ-" + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                // The tap and device can run on slightly different clocks. Drift compensation
                // resamples the tap to match; use the best resampler so treble isn't dulled.
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapDriftCompensationQualityKey: kAudioAggregateDriftCompensationMaxQuality,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "Creating the output device")

        let sampleRate = try aggregateID.read(kAudioDevicePropertyNominalSampleRate, default: Float64(48_000))
        processor.setSampleRate(sampleRate)
        self.sampleRate = sampleRate
        processor.reset()
        watchDevices(output: outputDevice)

        try check(
            AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil, Self.makeRenderBlock(processor: processor, meter: meterBuffer, heartbeat: heartbeat, tapChannels: tapChannels)),
            "Creating the audio callback"
        )
        try check(AudioDeviceStart(aggregateID, ioProcID), "Starting audio")
        startWatchdog()

        self.outputDevice = outputDevice
        state = .running(outputDevice: outputName)

        let deviceRate = (try? outputDevice.read(kAudioDevicePropertyNominalSampleRate, default: Float64(0))) ?? 0
        let bufferFrames = (try? aggregateID.read(kAudioDevicePropertyBufferFrameSize, default: UInt32(0))) ?? 0
        log.info("""
            Started on \(outputName, privacy: .public): device \(deviceRate, privacy: .public) Hz, \
            aggregate \(sampleRate, privacy: .public) Hz, buffer \(bufferFrames, privacy: .public) frames, \
            tap \(tapFormat.mSampleRate, privacy: .public) Hz \(tapChannels, privacy: .public)ch \
            \(tapFormat.mBitsPerChannel, privacy: .public)-bit flags 0x\(String(tapFormat.mFormatFlags, radix: 16), privacy: .public)
            """)
    }

    /// Removes the tap and aggregate. Pass `objectsAreGone` after Core Audio restarts: the old IDs
    /// are dead and may already belong to new objects, so they're forgotten rather than destroyed.
    private func tearDown(objectsAreGone: Bool = false) {
        watchdog?.cancel()
        watchdog = nil
        if !objectsAreGone {
            for (object, selector, listener) in deviceListeners {
                var address = AudioObjectPropertyAddress(selector)
                AudioObjectRemovePropertyListenerBlock(object, &address, .main, listener)
            }
            if aggregateID != .unknown {
                if let ioProcID {
                    AudioDeviceStop(aggregateID, ioProcID)
                    AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
                }
                let status = AudioHardwareDestroyAggregateDevice(aggregateID)
                if status != noErr {
                    log.error("Destroying the output device failed (\(status.fourCharCode, privacy: .public))")
                }
            }
            if tapID != .unknown {
                let status = AudioHardwareDestroyProcessTap(tapID)
                if status != noErr {
                    log.error("Destroying the tap failed (\(status.fourCharCode, privacy: .public)); will retry")
                }
            }
        } else {
            ownedTaps = []
        }
        deviceListeners = []
        ioProcID = nil
        aggregateID = .unknown
        tapID = .unknown
        tapUID = nil
        outputDevice = .unknown
        destroyLeakedTaps()
    }

    /// Destroys every tap we created that's still in the system's tap list, other than the current one.
    /// Our taps are private, so the list only shows them and other apps' public taps. A tap is only
    /// forgotten once it's gone from the list, and the check repeats on a timer until then, even after
    /// giving up or stopping, because a leftover tap mutes everything.
    private func destroyLeakedTaps() {
        sweep?.cancel()
        sweep = nil
        let leaked = ownedTaps.subtracting(tapUID.map { [$0] } ?? [])
        guard !leaked.isEmpty else { return }

        var listed: Set<String> = []
        do {
            for tap in try AudioObjectID.system.readObjectList(kAudioHardwarePropertyTapList) where tap != tapID {
                guard let uid = try? tap.readString(kAudioTapPropertyUID).uppercased(), leaked.contains(uid) else { continue }
                listed.insert(uid)
                let status = AudioHardwareDestroyProcessTap(tap)
                log.error("Destroying leftover tap \(tap, privacy: .public): \(status == noErr ? "done" : status.fourCharCode, privacy: .public)")
            }
        } catch {
            log.error("Listing taps failed: \(error.localizedDescription, privacy: .public)")
            listed = leaked
        }
        // Taps missing from the list never got created or are confirmed destroyed.
        ownedTaps.subtract(leaked.subtracting(listed))
        guard !listed.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.destroyLeakedTaps() }
        }
        sweep = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sweepInterval, execute: work)
    }

    // MARK: Watchdog

    /// Checks that the render callback is being called whenever another app plays audio. Tap auto-start
    /// holds the aggregate back until something plays, and the callback may stop when nothing is,
    /// which is harmless: there's nothing to mute. A stall while an app plays means it's being muted
    /// and our output isn't replacing it.
    private func startWatchdog() {
        lastCycles = heartbeat.cycles.load(ordering: .relaxed)
        lastCycleTime = .now
        builtAt = .now
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.checkHeartbeat() }
        }
        timer.resume()
        watchdog = timer
    }

    private func checkHeartbeat() {
        guard aggregateID != .unknown else { return }
        // The suspending clock doesn't advance during sleep, when the callback legitimately stops.
        let now = SuspendingClock.now
        let cycles = heartbeat.cycles.load(ordering: .relaxed)
        if cycles != lastCycles {
            lastCycles = cycles
            lastCycleTime = now
            if now - builtAt > .seconds(10) { consecutiveFailures = 0 }
            return
        }
        // The stall clock only runs while another app plays, so starting to play gets the full limit.
        guard AudioObjectID.otherProcessIsRunningOutput(excluding: ownProcess) else {
            lastCycleTime = now
            return
        }
        guard now - lastCycleTime > Self.stallLimit else { return }
        log.error("The render callback stalled while audio was playing; removing the tap so system audio isn't muted")
        fail("Audio stopped responding")
    }

    // MARK: Listeners

    private func watchSystem() {
        // Rebuilds on the new device when the user switches outputs, e.g. plugging in headphones.
        let defaultDeviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, !self.systemListeners.isEmpty, !self.recoveringServiceRestart else { return }
                self.scheduleDeviceRebuild(force: false)
            }
        }
        // When coreaudiod restarts, every object we made is gone and our listeners with it.
        let restartListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, !self.systemListeners.isEmpty else { return }
                log.error("Core Audio restarted; waiting for it to settle")
                if !self.recoveringServiceRestart {
                    self.tearDown(objectsAreGone: true)
                    self.stop()
                    self.watchSystem()
                    self.recoveringServiceRestart = true
                }
                self.retry?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.recoveringServiceRestart else { return }
                        self.recoveringServiceRestart = false
                        self.consecutiveFailures = 0
                        self.gaveUpOn = nil
                        self.rebuild()
                    }
                }
                self.retry = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
            }
        }
        for (selector, listener) in [
            (kAudioHardwarePropertyDefaultOutputDevice, defaultDeviceListener),
            (kAudioHardwarePropertyServiceRestarted, restartListener),
        ] {
            var address = AudioObjectPropertyAddress(selector)
            if AudioObjectAddPropertyListenerBlock(.system, &address, .main, listener) == noErr {
                systemListeners.append((selector, listener))
            }
        }
    }

    /// Keeps the filters designed for the current sample rate, logs dropouts, and rebuilds if the
    /// output device or aggregate dies, e.g. Bluetooth headphones disconnecting.
    private func watchDevices(output: AudioDeviceID) {
        let device = aggregateID
        let sampleRateListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, let rate = try? device.read(kAudioDevicePropertyNominalSampleRate, default: Float64(0)) else { return }
                log.info("Sample rate changed to \(rate, privacy: .public) Hz")
                self.processor.setSampleRate(rate)
                self.sampleRate = rate
            }
        }
        let overloadListener: AudioObjectPropertyListenerBlock = { _, _ in
            log.error("Audio dropout: the render callback missed its deadline")
        }
        func aliveListener(_ object: AudioObjectID) -> AudioObjectPropertyListenerBlock {
            { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self, self.aggregateID == device else { return }
                    let alive = (try? object.read(kAudioDevicePropertyDeviceIsAlive, default: UInt32(0))) ?? 0
                    guard alive == 0 else { return }
                    log.error("An audio device died; rebuilding")
                    self.scheduleDeviceRebuild(force: true)
                }
            }
        }
        for (object, selector, listener) in [
            (device, kAudioDevicePropertyNominalSampleRate, sampleRateListener),
            (device, kAudioDeviceProcessorOverload, overloadListener),
            (device, kAudioDevicePropertyDeviceIsAlive, aliveListener(device)),
            (output, kAudioDevicePropertyDeviceIsAlive, aliveListener(output)),
        ] {
            var address = AudioObjectPropertyAddress(selector)
            if AudioObjectAddPropertyListenerBlock(object, &address, .main, listener) == noErr {
                deviceListeners.append((object, selector, listener))
            }
        }
    }

    // MARK: Rendering

    /// Built outside the main actor so the block carries no actor isolation: it runs on the audio thread.
    private nonisolated static func makeRenderBlock(processor: EQProcessor, meter: AudioRingBuffer, heartbeat: RenderHeartbeat, tapChannels: Int) -> AudioDeviceIOBlock {
        { _, input, _, output, _ in
            heartbeat.cycles.wrappingAdd(1, ordering: .relaxed)
            render(
                input: UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)),
                output: UnsafeMutableAudioBufferListPointer(output),
                tapChannels: tapChannels,
                processor: processor,
                meter: meter
            )
        }
    }

    /// Copies the tap's audio to the output device's first channels, applies the EQ, and copies the result for metering.
    /// Real-time safe: no allocation, locking or Objective-C messaging.
    nonisolated static func render(
        input: UnsafeMutableAudioBufferListPointer,
        output: UnsafeMutableAudioBufferListPointer,
        tapChannels: Int,
        processor: EQProcessor,
        meter: AudioRingBuffer
    ) {
        for buffer in output {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }

        // The aggregate's inputs are the output device's own inputs (if any) followed by the tap.
        let inputChannels = input.reduce(0) { $0 + Int($1.mNumberChannels) }
        let outputChannels = output.reduce(0) { $0 + Int($1.mNumberChannels) }
        guard tapChannels > 0, inputChannels >= tapChannels, outputChannels > 0 else { return }
        let firstTapChannel = inputChannels - tapChannels

        processor.beginCycle()
        for channel in 0..<min(tapChannels, outputChannels) {
            guard let source = ChannelView(input, channel: firstTapChannel + channel),
                  let destination = ChannelView(output, channel: channel) else { continue }
            let frames = min(source.frames, destination.frames)
            for frame in 0..<frames {
                destination.samples[frame * destination.stride] = source.samples[frame * source.stride]
            }
            processor.process(destination.samples, frames: frames, stride: destination.stride, channel: channel)
        }

        // Mono outputs meter the same channel on both sides.
        if let left = ChannelView(output, channel: 0) {
            let right = ChannelView(output, channel: min(1, outputChannels - 1)) ?? left
            meter.write(left: left.samples, leftStride: left.stride, right: right.samples, rightStride: right.stride, frames: min(left.frames, right.frames))
        }
    }
}

/// Counts render cycles so the watchdog can tell when Core Audio stops calling us.
private final class RenderHeartbeat: Sendable {
    let cycles = Atomic<Int>(0)
}

/// One channel within an AudioBufferList, which may be interleaved or not.
private struct ChannelView {
    let samples: UnsafeMutablePointer<Float>
    let stride: Int
    let frames: Int

    init?(_ list: UnsafeMutableAudioBufferListPointer, channel: Int) {
        var remaining = channel
        for buffer in list {
            let channels = Int(buffer.mNumberChannels)
            if remaining < channels {
                guard channels > 0, let data = buffer.mData else { return nil }
                samples = data.assumingMemoryBound(to: Float.self) + remaining
                stride = channels
                frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                return
            }
            remaining -= channels
        }
        return nil
    }
}
