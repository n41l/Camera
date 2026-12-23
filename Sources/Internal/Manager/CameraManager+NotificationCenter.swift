//
//  CameraManager+NotificationCenter.swift of MijickCamera
//
//  Created by Tomasz Kurylik. Sending ❤️ from Kraków!
//    - Mail: tomasz.kurylik@mijick.com
//    - GitHub: https://github.com/FulcrumOne
//    - Medium: https://medium.com/@mijick
//
//  Copyright ©2024 Mijick. All rights reserved.


import AVFoundation
import Foundation

@MainActor class CameraManagerNotificationCenter {
    private(set) var parent: CameraManager!
    private var interruptionObserver: NSObjectProtocol?
}

// MARK: Setup
extension CameraManagerNotificationCenter {
    func setup(parent: CameraManager) {
        reset()
        self.parent = parent
        guard let session = parent.captureSession as? AVCaptureSession else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionWasInterrupted, object: session, queue: .main
        ) { [weak self] notification in
            // Capture the source before crossing to the main actor. A queued old
            // interruption must never interrupt the next take after a retake.
            guard let source = notification.object as? AVCaptureSession else { return }
            Task { @MainActor [weak self] in
                guard let self, parent.isCurrentCaptureSession(source) else { return }
                parent.attributes.lightMode = .off
                parent.videoOutput.interrupt()
            }
        }
    }
}

// MARK: Reset
extension CameraManagerNotificationCenter {
    func reset() {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
    }
}
