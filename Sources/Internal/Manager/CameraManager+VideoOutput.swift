//
//  CameraManager+VideoOutput.swift of MijickCamera
//
//  Created by Tomasz Kurylik. Sending ❤️ from Kraków!
//    - Mail: tomasz.kurylik@mijick.com
//    - GitHub: https://github.com/FulcrumOne
//    - Medium: https://medium.com/@mijick
//
//  Copyright ©2024 Mijick. All rights reserved.


@preconcurrency import AVKit
import SwiftUI
import MijickTimer

public enum MCameraVideoRecordingState: Equatable, Sendable {
    case idle, starting, recording, finishing, failed
}

@MainActor class CameraManagerVideoOutput: NSObject {
    private(set) var parent: CameraManager!
    private(set) var output: AVCaptureMovieFileOutput = .init()
    private(set) var timer: MTimer = .init(.camera)
    private(set) var recordingTime: MTime = .zero
    private(set) var firstRecordedFrame: UIImage?
    private(set) var state: MCameraVideoRecordingState = .idle
    private var activeURL: URL?

    private func updateState(_ value: MCameraVideoRecordingState) {
        guard state != value else { return }
        state = value
        parent?.objectWillChange.send()
    }
}

// MARK: Setup
extension CameraManagerVideoOutput {
    func setup(parent: CameraManager) throws(MCameraError) {
        self.output.movieFragmentInterval = CMTime.invalid
        self.parent = parent
        try parent.captureSession.add(output: output)
    }
}

// MARK: Reset
extension CameraManagerVideoOutput {
    func reset() {
        // A closed camera invalidates all later callbacks from its previous recording.
        activeURL = nil
        if output.isRecording { output.stopRecording() }
        // Each camera session owns a new file output. The previous output may
        // still deliver its final delegate callback after the session is closed.
        output = .init()
        timer.reset()
        updateState(.idle)
    }

    func interrupt() {
        // A successful partial file can still arrive via the delegate after interruption.
        _ = stopRecording()
    }
}


// MARK: - CAPTURE VIDEO



// MARK: Explicit recording commands
extension CameraManagerVideoOutput {
    func toggleRecording() {
        switch state {
        case .idle, .failed: _ = startRecording()
        case .starting, .recording: _ = stopRecording()
        case .finishing: break
        }
    }

    func startRecording() -> Bool {
        guard state == .idle || state == .failed, !output.isRecording,
              let connection = output.connection(with: .video), connection.isActive, connection.isEnabled,
              let url = prepareUrlForVideoRecording() else { return false }
        activeURL = url
        configureOutput()
        storeLastFrame()
        recordingTime = .zero
        updateState(.starting)
        output.startRecording(to: url, recordingDelegate: self)
        return true
    }

    func stopRecording() -> Bool {
        switch state {
        case .starting, .recording:
            updateState(.finishing)
            if output.isRecording { output.stopRecording() }
            timer.reset()
            return true
        case .finishing:
            return true
        case .idle, .failed:
            return false
        }
    }
}
private extension CameraManagerVideoOutput {
    func prepareUrlForVideoRecording() -> URL? {
        FileManager.prepareURLForVideoOutput()
    }
    func configureOutput() {
        guard let connection = output.connection(with: .video), connection.isVideoMirroringSupported else { return }

        connection.isVideoMirrored = parent.attributes.mirrorOutput ? parent.attributes.cameraPosition != .front : parent.attributes.cameraPosition == .front
        connection.videoOrientation = parent.attributes.deviceOrientation
    }
    func storeLastFrame() {
        guard let texture = parent.cameraMetalView.currentDrawable?.texture,
              let ciImage = CIImage(mtlTexture: texture, options: nil),
              let cgImage = parent.cameraMetalView.ciContext.createCGImage(ciImage, from: ciImage.extent)
        else { return }

        firstRecordedFrame = UIImage(cgImage: cgImage, scale: 1.0, orientation: parent.attributes.deviceOrientation.toImageOrientation())
    }
    func startRecordingTimer() { try? timer
        .publish(every: 1) { [self] in
            recordingTime = $0
            parent.objectWillChange.send()
        }
        .start()
    }
}

// MARK: Receive Data
extension CameraManagerVideoOutput: @preconcurrency AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) { Task {
        guard self.output === output, activeURL == fileURL else {
            if output.isRecording { output.stopRecording() }
            return
        }
        if state == .finishing {
            // A stop may have been requested before AVFoundation confirmed the start.
            if self.output.isRecording { self.output.stopRecording() }
            return
        }
        guard state == .starting else { return }
        startRecordingTimer()
        updateState(.recording)
    }}

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: (any Error)?) { Task {
        guard self.output === output, activeURL == outputFileURL else {
            try? FileManager.default.removeItem(at: outputFileURL)
            return
        }
        timer.reset()
        updateState(.finishing)
        // Some interruptions report an error alongside a successfully finalized movie.
        let validDespiteError = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
        guard error == nil || validDespiteError else {
            activeURL = nil
            try? FileManager.default.removeItem(at: outputFileURL)
            updateState(.failed)
            return
        }
        do {
            let videoURL = try await prepareVideo(outputFileURL: outputFileURL, cameraFilters: parent.attributes.cameraFilters)
            await Task.sleep(seconds: Animation.duration)
            guard activeURL == outputFileURL else {
                try? FileManager.default.removeItem(at: videoURL)
                if videoURL != outputFileURL { try? FileManager.default.removeItem(at: outputFileURL) }
                return
            }
            activeURL = nil
            updateState(.idle)
            parent.setCapturedMedia(MCameraMedia(data: videoURL))
        } catch {
            guard activeURL == outputFileURL else { return }
            activeURL = nil
            try? FileManager.default.removeItem(at: outputFileURL)
            updateState(.failed)
        }
    }}
}
private extension CameraManagerVideoOutput {
    func prepareVideo(outputFileURL: URL, cameraFilters: [CIFilter]) async throws -> URL {
        if cameraFilters.isEmpty { return outputFileURL }

        let asset = AVAsset(url: outputFileURL)
        let videoComposition = try await AVVideoComposition.applyFilters(to: asset) { self.applyFiltersToVideo($0, cameraFilters) }
        let fileUrl = FileManager.prepareURLForVideoOutput()
        let exportSession = prepareAssetExportSession(asset, fileUrl, videoComposition)

        try await exportVideo(exportSession, fileUrl)
        return fileUrl ?? outputFileURL
    }
}
private extension CameraManagerVideoOutput {
    nonisolated func applyFiltersToVideo(_ request: AVAsynchronousCIImageFilteringRequest, _ filters: [CIFilter]) {
        let videoFrame = prepareVideoFrame(request, filters)
        request.finish(with: videoFrame, context: nil)
    }
    nonisolated func exportVideo(_ exportSession: AVAssetExportSession?, _ fileUrl: URL?) async throws { if let fileUrl {
        if #available(iOS 18, *) { try await exportSession?.export(to: fileUrl, as: .mov) }
        else { await exportSession?.export() }
    }}
}
private extension CameraManagerVideoOutput {
    nonisolated func prepareVideoFrame(_ request: AVAsynchronousCIImageFilteringRequest, _ filters: [CIFilter]) -> CIImage { request
        .sourceImage
        .clampedToExtent()
        .applyingFilters(filters)
    }
    nonisolated func prepareAssetExportSession(_ asset: AVAsset, _ fileUrl: URL?, _ composition: AVVideoComposition?) -> AVAssetExportSession? {
        let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1920x1080)
        export?.outputFileType = .mov
        export?.outputURL = fileUrl
        export?.videoComposition = composition
        return export
    }
}


// MARK: - HELPERS
fileprivate extension MTimerID {
    static let camera: MTimerID = .init(rawValue: "mijick-camera")
}
