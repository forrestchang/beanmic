// SPDX-License-Identifier: Apache-2.0
import AVFoundation
import CoreAudio

/// No default-device lookup. In particular, never capture our own BlackHole output.
final class BuiltInMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    // All session and delegate state is confined to this queue.
    private let queue = DispatchQueue(label: "BeanMic.builtInCapture")
    private var session: AVCaptureSession?
    private var deliver: ((AVAudioPCMBuffer) -> Void)?

    static func eligible(transport: Int32, connected: Bool) -> Bool {
        connected && UInt32(bitPattern: transport) == kAudioDeviceTransportTypeBuiltIn
    }

    private static func device() -> AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
            .devices.first { eligible(transport: $0.transportType, connected: $0.isConnected) }
    }

    @MainActor func start(_ receive: @escaping @MainActor (AVAudioPCMBuffer) -> Void) -> Bool {
        guard let uid = Self.device()?.uniqueID else { return false }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            // The user may have changed focus while responding. Require a new gesture.
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return false
        case .authorized: break
        default: return false
        }
        queue.async { [self] in
            let capture = AVCaptureSession()
            guard let device = AVCaptureDevice(uniqueID: uid),
                  Self.eligible(transport: device.transportType, connected: device.isConnected),
                  let input = try? AVCaptureDeviceInput(device: device), capture.canAddInput(input) else { return }
            capture.addInput(input)
            let output = AVCaptureAudioDataOutput()
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            guard capture.canAddOutput(output) else { return }
            capture.addOutput(output)
            deliver = { pcm in DispatchQueue.main.async { receive(pcm) } }
            output.setSampleBufferDelegate(self, queue: queue)
            session = capture
            capture.startRunning()
        }
        return true
    }

    func stop() {
        queue.async { [self] in
            deliver = nil
            session?.stopRunning()
            session = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard session?.outputs.first === output, let pcm = Self.convert(sample) else { return }
        deliver?(pcm)
    }

    static func convert(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0, count <= 48_000, let format = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate == 48_000,
              asbd.mChannelsPerFrame == 1, asbd.mBitsPerChannel == 32, asbd.mBytesPerFrame == 4,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let pcm = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(count)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(count)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                                                           into: pcm.mutableAudioBufferList) == noErr else { return nil }
        return pcm
    }
}
