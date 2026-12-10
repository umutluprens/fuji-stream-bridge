// FujiPTPLiveView.swift
//
// Direct Fujifilm USB/PTP live-view client for Fuji Stream Bridge.
// The live-view transaction sequence is based on the GPL-3.0 PTP Webcam
// project by Doemoetoer Gulyas and contributors:
// https://github.com/dognotdog/ptpwebcam

import Foundation
import IOKit

final class FujiPTPLiveView {
    enum LiveViewError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let value): return value
            }
        }
    }

    private enum PTP {
        static let getDeviceInfo: UInt16 = 0x1001
        static let openSession: UInt16 = 0x1002
        static let closeSession: UInt16 = 0x1003
        static let getObjectInfo: UInt16 = 0x1008
        static let getObject: UInt16 = 0x1009
        static let deleteObject: UInt16 = 0x100B
        static let initiateCapture: UInt16 = 0x100E
        static let getProperty: UInt16 = 0x1015
        static let setProperty: UInt16 = 0x1016
        static let terminateOpenCapture: UInt16 = 0x1018
        static let initiateOpenCapture: UInt16 = 0x101C
        static let cancelOpenCapture: UInt16 = 0x9030

        static let ok: UInt16 = 0x2001
        static let invalidObjectHandle: UInt16 = 0x2009
        static let deviceBusy: UInt16 = 0x2019
        static let sessionAlreadyOpen: UInt16 = 0x201E
        static let accessDenied: UInt16 = 0x202A

        static let liveViewHandle: UInt32 = 0x80000001
        static let priorityMode: UInt32 = 0xD207
        static let cameraPriority: UInt16 = 0x0001
        static let computerPriority: UInt16 = 0x0002
        static let cameraAction: UInt32 = 0xD208
        static let autofocusTrigger: UInt16 = 0x0200
    }

    var onJpegFrame: ((Data) -> Void)?
    var onStatus: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.tugceumut.FujiStreamBridge.fuji-usb", qos: .userInitiated)
    private let stateLock = NSLock()
    private var _running = false
    private var _autofocusRequested = false
    private var transport: UsbPtpTransport?
    private var sessionOpen = false
    private var liveViewOpen = false

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _running
    }

    @discardableResult
    func start() -> Result<Void, LiveViewError> {
        guard !isRunning else { return .success(()) }

        stopConflictingCameraProcesses()

        var openedTransport: UsbPtpTransport?
        var lastError: Error?

        // macOS may briefly respawn ptpcamerad after it is stopped. Retrying
        // the exact physical interface makes startup reliable without asking
        // the user to run Terminal commands.
        for attempt in 1...10 {
            stopConflictingCameraProcesses()
            let services = UsbPtpTransport.findPtpServices()
            defer { services.forEach { IOObjectRelease($0) } }

            for service in services {
                var vendor: UInt16 = 0
                var product: UInt16 = 0
                var name: NSString?
                var serial: NSString?
                UsbPtpBridge.readVendorID(
                    &vendor,
                    productID: &product,
                    productName: &name,
                    serialNumber: &serial,
                    fromService: service
                )
                guard vendor == 0x04CB else { continue }

                do {
                    openedTransport = try UsbPtpTransport(service: service)
                    NSLog("[FujiUSB] opened %@ vid=0x%04x pid=0x%04x attempt=%d", name ?? "FUJIFILM", vendor, product, attempt)
                    break
                } catch {
                    lastError = error
                }
            }

            if openedTransport != nil { break }
            Thread.sleep(forTimeInterval: 0.12)
        }

        guard let openedTransport else {
            return .failure(.message("Fujifilm USB camera could not be opened: \(lastError?.localizedDescription ?? "not found")"))
        }
        transport = openedTransport

        // Give a freshly claimed body the same short settle window used by
        // mature PTP clients. Without it, the camera can still be finishing
        // its transition away from macOS's image-capture service.
        Thread.sleep(forTimeInterval: 0.5)

        let openCommand = openedTransport.buildCommand(code: PTP.openSession, parameters: [1])
        do {
            let (_, response) = try openedTransport.sendPtpCommand(openCommand)
            var code = openedTransport.responseCode(from: response)
            if code == PTP.sessionAlreadyOpen {
                let close = openedTransport.buildCommand(code: PTP.closeSession)
                _ = try? openedTransport.sendPtpCommand(close)
                Thread.sleep(forTimeInterval: 0.3)
                let (_, retryResponse) = try openedTransport.sendPtpCommand(openCommand)
                code = openedTransport.responseCode(from: retryResponse)
            }
            guard code == PTP.ok else {
                openedTransport.close()
                transport = nil
                return .failure(.message("Fujifilm PTP session failed (0x\(String(code, radix: 16)))"))
            }
            sessionOpen = true
        } catch {
            openedTransport.close()
            transport = nil
            return .failure(.message("Fujifilm PTP session error: \(error.localizedDescription)"))
        }

        // Fujifilm requires the normal DeviceInfo handshake before remote
        // capture. It also refuses InitiateOpenCapture with DeviceBusy until
        // PriorityMode (0xD207) is handed from the camera to the computer.
        do {
            let info = openedTransport.buildCommand(code: PTP.getDeviceInfo)
            let (infoData, infoResponse) = try openedTransport.sendPtpCommand(info)
            let infoCode = openedTransport.responseCode(from: infoResponse)
            NSLog("[FujiUSB] GetDeviceInfo response=0x%@ bytes=%d", String(infoCode, radix: 16), infoData?.count ?? 0)
            guard infoCode == PTP.ok else {
                closeTransport()
                return .failure(.message("Fujifilm device handshake failed (0x\(String(infoCode, radix: 16)))"))
            }

            let currentPriority = try readUInt16Property(PTP.priorityMode)
            NSLog("[FujiUSB] PriorityMode before=%@", currentPriority.map { String(format: "0x%04x", $0) } ?? "unknown")
            if currentPriority == PTP.computerPriority {
                // A previous client may have disappeared while Fuji still had
                // an open stream. End both standard and Fuji-style capture,
                // clear the synthetic preview slot, then perform a clean
                // camera -> computer priority transition.
                endOpenCapture()
                clearLiveViewSlot()
                Thread.sleep(forTimeInterval: 0.25)
                _ = restoreCameraPriority(retries: 12)
                Thread.sleep(forTimeInterval: 0.25)
            }
            try writeUInt16Property(PTP.priorityMode, value: PTP.computerPriority)
            let confirmedPriority = try readUInt16Property(PTP.priorityMode)
            NSLog("[FujiUSB] PriorityMode after=%@", confirmedPriority.map { String(format: "0x%04x", $0) } ?? "unknown")
            guard confirmedPriority == PTP.computerPriority else {
                closeTransport()
                return .failure(.message("Fujifilm did not hand camera control to the computer"))
            }
            Thread.sleep(forTimeInterval: 0.4)
        } catch {
            closeTransport()
            return .failure(.message("Fujifilm computer-control setup failed: \(error.localizedDescription)"))
        }

        var lastStartCode: UInt16 = 0
        for attempt in 1...8 {
            do {
                let command = openedTransport.buildCommand(code: PTP.initiateOpenCapture, parameters: [0, 0])
                let (_, response) = try openedTransport.sendPtpCommand(command)
                lastStartCode = openedTransport.responseCode(from: response)
                NSLog("[FujiUSB] InitiateOpenCapture attempt=%d response=0x%@", attempt, String(lastStartCode, radix: 16))
                if lastStartCode == PTP.ok {
                    liveViewOpen = true
                    break
                }
            } catch {
                NSLog("[FujiUSB] InitiateOpenCapture attempt=%d error=%@", attempt, error.localizedDescription)
            }
            Thread.sleep(forTimeInterval: 0.2)
        }

        guard liveViewOpen else {
            closeTransport()
            return .failure(.message("Fujifilm refused USB live view (0x\(String(lastStartCode, radix: 16)))"))
        }

        setRunning(true)
        onStatus?("Camera initialized")
        queue.async { [weak self] in self?.frameLoop() }
        return .success(())
    }

    func stop() {
        setRunning(false)
        queue.sync { [weak self] in self?.closeTransport() }
    }

    func requestAutofocus() {
        stateLock.lock()
        _autofocusRequested = true
        stateLock.unlock()
    }

    private func consumeAutofocusRequest() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        let requested = _autofocusRequested
        _autofocusRequested = false
        return requested
    }

    private func setRunning(_ value: Bool) {
        stateLock.lock()
        _running = value
        stateLock.unlock()
    }

    private func frameLoop() {
        var consecutiveEmptyFrames = 0
        while isRunning {
            autoreleasepool {
                if consumeAutofocusRequest() { performAutofocus() }
                do {
                    if let jpeg = try fetchOneFrame() {
                        consecutiveEmptyFrames = 0
                        onJpegFrame?(jpeg)
                    } else {
                        consecutiveEmptyFrames += 1
                        if consecutiveEmptyFrames == 120 {
                            onStatus?("Camera connected; waiting for live view")
                        }
                    }
                } catch {
                    if isRunning {
                        NSLog("[FujiUSB] frame error: %@", error.localizedDescription)
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                }
            }
        }
    }

    private func fetchOneFrame() throws -> Data? {
        guard let transport else { return nil }

        var objectReady = false
        for _ in 0..<40 {
            if !isRunning { return nil }
            let command = transport.buildCommand(code: PTP.getObjectInfo, parameters: [PTP.liveViewHandle])
            let (_, response) = try transport.sendPtpCommand(command)
            let code = transport.responseCode(from: response)
            if code == PTP.ok {
                objectReady = true
                break
            }
            if code == PTP.invalidObjectHandle || code == PTP.deviceBusy {
                Thread.sleep(forTimeInterval: 0.005)
                continue
            }
            NSLog("[FujiUSB] GetObjectInfo response=0x%@", String(code, radix: 16))
            return nil
        }
        guard objectReady else { return nil }

        var jpegData: Data?
        for _ in 0..<5 {
            if !isRunning { return nil }
            let command = transport.buildCommand(code: PTP.getObject, parameters: [PTP.liveViewHandle])
            let (data, response) = try transport.sendPtpCommand(command)
            let code = transport.responseCode(from: response)
            if code == PTP.ok, let data, !data.isEmpty {
                jpegData = data
                break
            }
            if code == PTP.deviceBusy || code == PTP.accessDenied {
                Thread.sleep(forTimeInterval: 0.002)
                continue
            }
            return nil
        }

        let deleteCommand = transport.buildCommand(code: PTP.deleteObject, parameters: [PTP.liveViewHandle, 0])
        _ = try? transport.sendPtpCommand(deleteCommand)

        guard let jpegData else { return nil }
        return extractJPEG(from: jpegData) ?? jpegData
    }

    private func performAutofocus() {
        guard let transport else { return }
        var payload = Data()
        payload.appendLE(PTP.autofocusTrigger)

        do {
            let set = transport.buildCommand(code: PTP.setProperty, parameters: [PTP.cameraAction])
            let (_, setResponse) = try transport.sendPtpCommand(set, outData: payload)
            guard transport.responseCode(from: setResponse) == PTP.ok else { return }

            let fire = transport.buildCommand(code: PTP.initiateCapture, parameters: [0, 0])
            _ = try transport.sendPtpCommand(fire)
        } catch {
            NSLog("[FujiUSB] autofocus error: %@", error.localizedDescription)
        }
    }

    private func readUInt16Property(_ property: UInt32) throws -> UInt16? {
        guard let transport else { return nil }
        let command = transport.buildCommand(code: PTP.getProperty, parameters: [property])
        let (data, response) = try transport.sendPtpCommand(command)
        let code = transport.responseCode(from: response)
        guard code == PTP.ok, let data, data.count >= 2 else {
            NSLog("[FujiUSB] GetProperty 0x%@ response=0x%@", String(property, radix: 16), String(code, radix: 16))
            return nil
        }
        return UInt16(data[0]) | (UInt16(data[1]) << 8)
    }

    private func writeUInt16Property(_ property: UInt32, value: UInt16) throws {
        guard let transport else { return }
        var payload = Data()
        payload.appendLE(value)
        let command = transport.buildCommand(code: PTP.setProperty, parameters: [property])
        let (_, response) = try transport.sendPtpCommand(command, outData: payload)
        let code = transport.responseCode(from: response)
        NSLog("[FujiUSB] SetProperty 0x%@=0x%04x response=0x%@", String(property, radix: 16), value, String(code, radix: 16))
        guard code == PTP.ok else {
            throw LiveViewError.message("property 0x\(String(property, radix: 16)) was refused (0x\(String(code, radix: 16)))")
        }
    }

    private func endOpenCapture() {
        guard let transport else { return }

        let terminate = transport.buildCommand(code: PTP.terminateOpenCapture, parameters: [0])
        if let (_, response) = try? transport.sendPtpCommand(terminate) {
            let code = transport.responseCode(from: response)
            NSLog("[FujiUSB] TerminateOpenCapture response=0x%@", String(code, radix: 16))
            if code == PTP.ok {
                return
            }
        }

        // Older Fuji bodies use the vendor cancel only when the standard
        // TerminateOpenCapture operation is unavailable or refused. Sending
        // both after a successful terminate can stall the X-S10 endpoint.
        let cancel = transport.buildCommand(code: PTP.cancelOpenCapture, parameters: [0])
        if let (_, response) = try? transport.sendPtpCommand(cancel) {
            NSLog("[FujiUSB] FujiCancelOpenCapture response=0x%@", String(transport.responseCode(from: response), radix: 16))
        }
    }

    private func clearLiveViewSlot() {
        guard let transport else { return }
        let delete = transport.buildCommand(code: PTP.deleteObject, parameters: [PTP.liveViewHandle, 0])
        if let (_, response) = try? transport.sendPtpCommand(delete) {
            NSLog("[FujiUSB] clear live-view slot response=0x%@", String(transport.responseCode(from: response), radix: 16))
        }
    }

    @discardableResult
    private func restoreCameraPriority(retries: Int) -> Bool {
        for attempt in 1...max(1, retries) {
            do {
                try writeUInt16Property(PTP.priorityMode, value: PTP.cameraPriority)
                if try readUInt16Property(PTP.priorityMode) == PTP.cameraPriority {
                    return true
                }
            } catch {
                NSLog("[FujiUSB] restore camera priority attempt=%d error=%@", attempt, error.localizedDescription)
            }
            clearLiveViewSlot()
            Thread.sleep(forTimeInterval: 0.25)
        }
        return false
    }

    private func closeTransport() {
        guard let transport else { return }

        if liveViewOpen {
            endOpenCapture()
            liveViewOpen = false
            Thread.sleep(forTimeInterval: 0.2)
            clearLiveViewSlot()
        }
        if sessionOpen {
            // Return the physical controls to the user. Fujifilm bodies keep
            // PC priority even after a session closes unless it is explicitly
            // restored.
            if !restoreCameraPriority(retries: 12) {
                NSLog("[FujiUSB] warning: camera priority could not be restored before closing")
            }
        }
        if sessionOpen {
            let close = transport.buildCommand(code: PTP.closeSession)
            _ = try? transport.sendPtpCommand(close)
            sessionOpen = false
        }
        transport.close()
        self.transport = nil
    }

    private func stopConflictingCameraProcesses() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["-9", "PTPCamera", "ptpcamerad", "icdd", "mscamerad-xpc"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()
    }

    private func extractJPEG(from data: Data) -> Data? {
        let startMarker = Data([0xFF, 0xD8])
        let endMarker = Data([0xFF, 0xD9])
        guard let start = data.range(of: startMarker)?.lowerBound else { return nil }
        guard let end = data.range(of: endMarker, in: start..<data.endIndex)?.upperBound else { return nil }
        return data.subdata(in: start..<end)
    }
}
