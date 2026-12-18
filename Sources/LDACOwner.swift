#if !ACOUPLET_PUBLIC_APIS_ONLY
import Darwin
import Foundation
import Security

private enum LDACOwnerCommand: Codable, Sendable {
    case claim(UUID, String, String, LDACSampleRate, requiresIdlePriority: Bool, expectedDefaultOutputUID: String?)
    case cancelStart
    case checkCapturePermission(LDACSampleRate)
    case configure(Int, ClosedRange<Int>, Bool)
    case priority
    case handoff
    case parkOutput
    case resumeParkedOutput
    case validate
    case reconnect
    case prepared
    case silence
    case start(UUID, LDACConfiguration, Bool, Bool)
    case stop(Bool)
    case recover(String)
    case verify(String)
    case allowHandoff
    case park
    case resumeParkedStream
    case allowParkedStart(UUID)
    case gain(Double)
    case equalizer(String)
    case configuration(LDACConfiguration)
    case release(disconnected: Bool, restoreHeadphoneOutput: Bool)
    case restore(LDACRouteRecovery, restoreHeadphoneOutput: Bool)
}

private struct LDACOwnerRequest: Codable, Sendable {
    let id: UUID?
    let command: LDACOwnerCommand
}

private enum LDACOwnerMessage: Codable, Sendable {
    case reply(UUID, LDACNativeVolume?, LDACOwnerError?)
    case controls(LDACNativeVolume)
    case outputFailure(LDACOwnerError, Bool)
    case session(UUID, LDACNativeSession.Event)
    case exited
    case recovery(LDACRouteRecovery)
}

struct LDACOwnerError: LocalizedError, Codable, Sendable {
    let message: String
    let diagnostic: LDACNativeSession.Diagnostic?
    let ownerID: UUID?
    var outputDeselected: Bool = false
    var noSafePhoneFallback: Bool = false
    let captureAccess: LDACAudioCaptureAccess?
    var errorDescription: String? { message }

    init(message: String, diagnostic: LDACNativeSession.Diagnostic? = nil, ownerID: UUID? = nil,
         captureAccess: LDACAudioCaptureAccess? = nil) {
        self.message = message
        self.diagnostic = diagnostic
        self.ownerID = ownerID
        self.captureAccess = captureAccess
    }

    @MainActor
    init(_ error: Error, ownerID: UUID? = nil) {
        self.init(message: error.localizedDescription,
                  diagnostic: .init(stage: "native output", detail: LDACNativeOutput.diagnosticDescription(error), isFailure: !(error is CancellationError)),
                  ownerID: ownerID)
        outputDeselected = error is LDACOutputDeselectedError
        noSafePhoneFallback = error is LDACPhoneFallbackUnavailableError
    }
}

private final class LDACOwnerChannel: @unchecked Sendable {
    private let child: LDACNativeChild
    private let lock = NSLock()
    private let exited = DispatchSemaphore(value: 0)
    private var replies: [UUID: (signal: DispatchSemaphore, message: LDACOwnerMessage?)] = [:]
    private var ended = false
    private var closing = false
    private var recovery: LDACRouteRecovery?
    private var shutdownDeadline: DispatchTime?
    private var cleanExit = false
    private var latestControls: LDACNativeVolume?

    var cleaned: Bool { lock.withLock { cleanExit } }
    var currentControls: LDACNativeVolume? { lock.withLock { latestControls } }

    var recoveryState: LDACRouteRecovery? { lock.withLock { recovery } }
    var hasEnded: Bool { lock.withLock { ended } }
    private let receive: @MainActor @Sendable (LDACOwnerMessage) -> Void

    init(receive: @escaping @MainActor @Sendable (LDACOwnerMessage) -> Void) throws {
        self.receive = receive
        guard let executable = Bundle.main.executableURL else {
            throw LDACOwnerError(message: String(localized: "LDAC playback is unavailable in this installation of Acouplet."))
        }
        child = try LDACNativeChild(executable: executable, arguments: ["--ldac-owner"], inheritedPCM: nil, mergeDiagnostics: false)
        DispatchQueue.global(qos: .userInitiated).async { self.read() }
    }

    func send(_ command: LDACOwnerCommand) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { throw LDACOwnerError(message: String(localized: "LDAC playback stopped unexpectedly. Try again.")) }
        try write(LDACOwnerRequest(id: nil, command: command))
        if case .stop = command, shutdownDeadline == nil { shutdownDeadline = .now() + 120 }
    }

    func request(_ command: LDACOwnerCommand, timeout: TimeInterval = 10) throws -> LDACNativeVolume? {
        let id = UUID()
        let signal = DispatchSemaphore(value: 0)
        lock.lock()
        guard !ended else {
            lock.unlock()
            throw LDACOwnerError(message: String(localized: "LDAC playback stopped unexpectedly. Try again."))
        }
        replies[id] = (signal, nil)
        do { try write(LDACOwnerRequest(id: id, command: command)) }
        catch { replies[id] = nil; lock.unlock(); throw error }
        lock.unlock()
        _ = signal.wait(timeout: .now() + timeout)
        lock.lock()
        defer { lock.unlock() }
        guard case let .reply(_, controls, error) = replies.removeValue(forKey: id)?.message else {
            shutdown()
            throw LDACOwnerError(message: String(localized: "LDAC did not stop completely."))
        }
        if let error { throw error }
        return controls
    }

    func finish(disconnected: Bool, restoreHeadphoneOutput: Bool) throws {
        lock.lock()
        closing = true
        lock.unlock()
        _ = try request(.release(disconnected: disconnected, restoreHeadphoneOutput: restoreHeadphoneOutput), timeout: 120)
        guard exited.wait(timeout: .now() + 3) == .success else {
            throw LDACOwnerError(message: String(localized: "LDAC did not stop completely."))
        }
    }

    func restore(_ recovery: LDACRouteRecovery, restoreHeadphoneOutput: Bool) throws {
        lock.withLock { closing = true }
        _ = try request(.restore(recovery, restoreHeadphoneOutput: restoreHeadphoneOutput), timeout: 65)
        guard exited.wait(timeout: .now() + 3) == .success else {
            throw LDACOwnerError(message: String(localized: "LDAC did not stop completely."))
        }
    }

    func close() {
        lock.lock()
        shutdown()
        lock.unlock()
    }

    private func shutdown() {
        child.closeInput()
        if shutdownDeadline == nil { shutdownDeadline = .now() + 120 }
    }

    private func write(_ request: LDACOwnerRequest) throws {
        let data = try JSONEncoder().encode(request)
        guard data.count <= 8192 else { throw LDACOwnerError(message: String(localized: "LDAC playback stopped unexpectedly. Try again.")) }
        try child.send(String(decoding: data, as: UTF8.self))
    }

    private func read() {
        var invalid = false
        while !child.finished {
            var descriptor = pollfd(fd: child.output, events: Int16(POLLIN), revents: 0)
            let result = poll(&descriptor, 1, 50)
            do {
                if result < 0 && errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                if result > 0 {
                    for line in try child.readLines() {
                        if invalid { continue }
                        let message = try JSONDecoder().decode(LDACOwnerMessage.self, from: Data(line.utf8))
                        if case let .recovery(state) = message {
                            lock.withLock { recovery = state }
                        } else if case let .reply(id, controls, _) = message {
                            lock.lock()
                            if let controls { latestControls = controls }
                            if let pending = replies[id] {
                                replies[id] = (pending.signal, message)
                                pending.signal.signal()
                            }
                            lock.unlock()
                        } else {
                            if case let .controls(controls) = message { lock.withLock { latestControls = controls } }
                            DispatchQueue.main.async { self.receive(message) }
                        }
                    }
                }
            } catch {
                invalid = true
                lock.withLock { shutdown() }
            }
            lock.lock()
            if child.outputEnded { shutdown() }
            let expired = shutdownDeadline.map { DispatchTime.now() >= $0 } ?? false
            lock.unlock()
            if expired { child.signal(SIGKILL) }
            child.reap()
            if child.outputEnded && !child.finished { Thread.sleep(forTimeInterval: 0.01) }
        }
        lock.lock()
        ended = true
        cleanExit = child.exitCode == 0 && !invalid
        let notify = !closing
        for pending in replies.values { pending.signal.signal() }
        exited.signal()
        lock.unlock()
        if notify { DispatchQueue.main.async { self.receive(.exited) } }
    }
}

@MainActor
final class LDACOwnerOutput {
    private let id: UUID
    private let changed: (Result<LDACNativeVolume, Error>) -> Void
    private var channel: LDACOwnerChannel?
    fileprivate var sessionReceiver: (UUID, (LDACNativeSession.Event) -> Void)?
    private(set) var controls = LDACNativeVolume(scalar: 0, muted: true)
    var savedDefaultOutputUID: String? { channel?.recoveryState?.defaultOutputUID }

    init(id: UUID, address: String, changed: @escaping (Result<LDACNativeVolume, Error>) -> Void) {
        self.id = id
        self.changed = changed
    }

    func claim(model: String, targetAddress: String, sampleRate: LDACSampleRate = .hz48000,
               requiresIdlePriority: Bool = false, expectedDefaultOutputUID: String? = nil) async throws {
        let channel = try LDACOwnerChannel { [weak self] message in self?.receive(message) }
        self.channel = channel
        do {
            let controls = try await withTaskCancellationHandler {
                try await Task.detached {
                    try channel.request(.claim(self.id, targetAddress, model, sampleRate, requiresIdlePriority: requiresIdlePriority,
                        expectedDefaultOutputUID: expectedDefaultOutputUID), timeout: 65)
                }.value
            } onCancel: {
                try? channel.send(.cancelStart)
            }
            if let controls { self.controls = controls }
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    func configure(volume: Int, range: ClosedRange<Int>, preservingUserChange: Bool = false) async throws {
        try await request(.configure(volume, range, preservingUserChange))
    }

    func checkCapturePermission(at sampleRate: LDACSampleRate) async throws {
        guard let channel else { throw LDACOwnerError(message: String(localized: "LDAC playback stopped unexpectedly. Try again.")) }
        try await withTaskCancellationHandler {
            do {
                _ = try await Task.detached { try channel.request(.checkCapturePermission(sampleRate), timeout: 100) }.value
            } catch {
                try Task.checkCancellation()
                throw error
            }
            try Task.checkCancellation()
        } onCancel: {
            try? channel.send(.cancelStart)
        }
    }

    func priorityControl() async throws { try await request(.priority) }
    func selectForHandoff() async throws { try await request(.handoff) }
    func parkForPhone() async throws -> Bool {
        do {
            try await request(.parkOutput)
            return true
        } catch let error as LDACOwnerError where error.noSafePhoneFallback {
            return false
        }
    }
    func resumeFromPhone() async throws { try await request(.resumeParkedOutput) }
    func validateForRecovery() async throws { try await request(.validate) }
    func prepareForReconnect() async throws { try await request(.reconnect) }
    func finishPreparation() async throws { try await request(.prepared) }

    func silence() {
        do { try channel?.send(.silence) }
        catch { changed(.failure(error)) }
    }

    func restoreAndRelease(targetDisconnected: Bool = false, restoreHeadphoneOutput: Bool = true) async -> String? {
        guard let channel else { return nil }
        defer { self.channel = nil }
        if channel.hasEnded && channel.cleaned { return nil }
        do {
            try await Task.detached {
                try channel.finish(disconnected: targetDisconnected, restoreHeadphoneOutput: restoreHeadphoneOutput)
            }.value
            return nil
        } catch {
            channel.close()
            if channel.hasEnded, let recovery = channel.recoveryState {
                do {
                    let replacement = try LDACOwnerChannel { _ in }
                    defer { replacement.close() }
                    try await Task.detached { try replacement.restore(recovery, restoreHeadphoneOutput: restoreHeadphoneOutput) }.value
                } catch { return error.localizedDescription }
            }
            return error.localizedDescription
        }
    }

    fileprivate func send(_ command: LDACOwnerCommand) {
        do { try channel?.send(command) }
        catch { changed(.failure(error)) }
    }

    private func request(_ command: LDACOwnerCommand) async throws {
        guard let channel else { throw LDACOwnerError(message: String(localized: "LDAC playback stopped unexpectedly. Try again.")) }
        let controls = try await Task.detached { try channel.request(command) }.value
        try Task.checkCancellation()
        if let controls = channel.currentControls ?? controls { self.controls = controls }
    }

    deinit { channel?.close() }

    #if DEBUG
    func simulateOutputFailure(_ error: Error, ownerID: UUID) throws {
        let data = try JSONEncoder().encode(LDACOwnerMessage.outputFailure(LDACOwnerError(error, ownerID: ownerID), false))
        receive(try JSONDecoder().decode(LDACOwnerMessage.self, from: data))
    }

    func simulateSessionEvent(_ event: LDACNativeSession.Event, id: UUID) throws {
        let data = try JSONEncoder().encode(LDACOwnerMessage.session(id, event))
        receive(try JSONDecoder().decode(LDACOwnerMessage.self, from: data))
    }
    #endif

    private func receive(_ message: LDACOwnerMessage) {
        switch message {
        case let .controls(controls):
            self.controls = channel?.currentControls ?? controls
            changed(.success(self.controls))
        case let .outputFailure(error, priority):
            guard error.ownerID == nil || error.ownerID == id else { return }
            if priority { changed(.failure(LDACPriorityCleanupError(message: error.message, diagnostic: error.diagnostic))) }
            else { changed(.failure(error)) }
        case let .session(id, event):
            if sessionReceiver?.0 == id { sessionReceiver?.1(event) }
        case .exited:
            if let receive = sessionReceiver?.1 {
                receive(.finished(LDACNativeSession.Completion(message: String(localized: "LDAC did not stop completely."),
                    canRetry: false, requiresAttention: true, targetDisconnected: false, waitForReconnect: false)))
            } else {
                changed(.failure(LDACOwnerError(message: String(localized: "LDAC playback stopped unexpectedly. Try again."))))
            }
        case .reply, .recovery: break
        }
    }
}

@MainActor
final class LDACOwnerSession {
    let id: UUID
    private let output: LDACOwnerOutput
    private let configuration: LDACConfiguration
    private let recoveryAttempt: Bool
    private let restoringOnly: Bool

    init(id: UUID, output: LDACOwnerOutput, configuration: LDACConfiguration, recoveryAttempt: Bool,
         restoringOnly: Bool, receive: @escaping (LDACNativeSession.Event) -> Void) {
        self.id = id
        self.output = output
        self.configuration = configuration
        self.recoveryAttempt = recoveryAttempt
        self.restoringOnly = restoringOnly
        output.sessionReceiver = (id, receive)
    }

    func start() { output.send(.start(id, configuration, recoveryAttempt, restoringOnly)) }
    func stop(restoreAudio: Bool) { output.send(.stop(restoreAudio)) }
    func recoverConnection(reason: String) { output.send(.recover(reason)) }
    func verifyConnectionLoss(reason: String) { output.send(.verify(reason)) }
    func allowHandoff() { output.send(.allowHandoff) }
    func park() { output.send(.park) }
    func resumeParkedStream() { output.send(.resumeParkedStream) }
    func allowParkedStart(_ authorization: UUID) { output.send(.allowParkedStart(authorization)) }
    func updateGain(_ gain: Double) { output.send(.gain(gain)) }
    func updateEqualizer(_ curve: String) { output.send(.equalizer(curve)) }
    func updateConfiguration(_ configuration: LDACConfiguration) { output.send(.configuration(configuration)) }
}

@MainActor
enum LDACOwnerWorker {
    private static var activeWorker: Worker?

    static func run() {
        var ownCode: SecCode?
        var staticCode: SecStaticCode?
        var parentCode: SecCode?
        var requirement: SecRequirement?
        let parent = getppid()
        guard parent > 1,
              SecCodeCopySelf([], &ownCode) == errSecSuccess, let ownCode,
              SecCodeCopyStaticCode(ownCode, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: parent] as CFDictionary, [], &parentCode) == errSecSuccess,
              let parentCode, SecCodeCheckValidity(parentCode, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else {
            exit(EXIT_FAILURE)
        }
        signal(SIGPIPE, SIG_IGN)
        let worker = Worker()
        activeWorker = worker
        worker.watchParent(parent)
        worker.readCommands()
        dispatchMain()
    }

    @MainActor
    private final class Worker {
        private var parentWatcher: DispatchSourceProcess?
        private var signalWatchers: [DispatchSourceSignal] = []
        private var output: LDACNativeOutput?
        private var outputID: UUID?
        private var priority: LDACPriorityControl?
        private var session: LDACNativeSession?
        private var claimTask: Task<Void, Never>?
        private var permissionCheck: LDACNativeSession?
        private var verifiedCaptureRate: LDACSampleRate?
        private var equalizerCurve = "off"
        private var startCancelled = false
        private var parentEnded = false
        private var releasing = false
        private var address: String?
        private var stoppingRestore = true
        private var restoreAfterSession = false
        private var targetDisconnected = false

        func watchParent(_ parent: pid_t) {
            for value in [SIGTERM, SIGINT] {
                signal(value, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: value, queue: .global(qos: .userInitiated))
                source.setEventHandler { @Sendable [weak self] in self?.scheduleParentExit() }
                signalWatchers.append(source)
                source.resume()
            }
            let watcher = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global(qos: .userInitiated))
            watcher.setEventHandler { @Sendable [weak self] in self?.scheduleParentExit() }
            parentWatcher = watcher
            watcher.resume()
            if getppid() != parent { scheduleParentExit() }
        }

        nonisolated private func scheduleParentExit() {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 120) { kill(getpid(), SIGKILL) }
            DispatchQueue.main.async { self.parentExited() }
        }

        func readCommands() {
            DispatchQueue.global(qos: .userInitiated).async {
                var pending = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                do {
                    while true {
                        let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                        if count == 0 { break }
                        if count < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        pending.append(contentsOf: buffer.prefix(count))
                        while let newline = pending.firstIndex(of: 0x0A) {
                            let data = pending.prefix(upTo: newline)
                            pending.removeSubrange(...newline)
                            guard data.count <= 8192 else { throw LDACOwnerError(message: String(localized: "LDAC playback stopped unexpectedly. Try again.")) }
                            let request = try JSONDecoder().decode(LDACOwnerRequest.self, from: data)
                            DispatchQueue.main.async { self.handle(request) }
                        }
                        guard pending.count <= 8192 else { throw LDACOwnerError(message: String(localized: "LDAC playback stopped unexpectedly. Try again.")) }
                    }
                } catch {}
                self.scheduleParentExit()
            }
        }

        private func send(_ message: LDACOwnerMessage) {
            do {
                var data = try JSONEncoder().encode(message)
                data.append(0x0A)
                try FileHandle.standardOutput.write(contentsOf: data)
            } catch { scheduleParentExit() }
        }

        private func reply(_ request: LDACOwnerRequest, error: String? = nil, diagnostic: LDACNativeSession.Diagnostic? = nil,
                           captureAccess: LDACAudioCaptureAccess? = nil) {
            if let output { send(.recovery(output.routeRecovery)) }
            let failure = error.map { LDACOwnerError(message: $0, diagnostic: diagnostic, ownerID: outputID, captureAccess: captureAccess) }
            if let id = request.id { send(.reply(id, output?.controls, failure)) }
            else if let failure { send(.outputFailure(failure, false)) }
        }

        private func reply(_ request: LDACOwnerRequest, failure: Error) {
            if let output { send(.recovery(output.routeRecovery)) }
            let error = LDACOwnerError(failure, ownerID: outputID)
            if let id = request.id { send(.reply(id, output?.controls, error)) }
            else { send(.outputFailure(error, false)) }
        }

        private func handle(_ request: LDACOwnerRequest) {
            guard !parentEnded, !releasing else { return }
            do {
                switch request.command {
                case let .claim(id, address, model, sampleRate, requiresIdlePriority, expectedDefaultOutputUID):
                    if startCancelled { throw CancellationError() }
                    guard output == nil else { throw LDACOwnerError(message: String(localized: "LDAC playback stopped unexpectedly. Try again.")) }
                    outputID = id
                    let output = LDACNativeOutput(id: id, address: address) { [weak self] result in
                        switch result {
                        case let .success(controls):
                            if let output = self?.output { self?.send(.recovery(output.routeRecovery)) }
                            self?.send(.controls(controls))
                        case let .failure(error): self?.send(.outputFailure(LDACOwnerError(error, ownerID: id), error is LDACPriorityCleanupError))
                        }
                    }
                    self.output = output
                    self.address = address
                    claimTask = Task {
                        do {
                            try await output.claim(model: model, targetAddress: address, sampleRate: sampleRate,
                                requiresIdlePriority: requiresIdlePriority, expectedDefaultOutputUID: expectedDefaultOutputUID)
                            try Task.checkCancellation()
                            reply(request)
                        } catch { reply(request, failure: error) }
                        claimTask = nil
                        if parentEnded { await restoreAfterParentExit() }
                    }
                    return
                case .cancelStart:
                    startCancelled = true
                    claimTask?.cancel()
                    permissionCheck?.stop(restoreAudio: false)
                case let .checkCapturePermission(rate):
                    if startCancelled { throw CancellationError() }
                    guard let output, let address, claimTask == nil, permissionCheck == nil, session == nil,
                          output.routeRecovery.sampleRate == rate else {
                        throw LDACOwnerError(message: String(localized: "System audio recording could not be checked. Try LDAC again."))
                    }
                    let id = UUID()
                    let probe = LDACNativeSession(id: id, address: address, helpers: .init(bundle: .main), gain: 0,
                        outputDeviceUID: LDACNativeOutput.uid, outputSampleRate: rate,
                        configuration: .init(sampleRate: rate), capturePermissionMode: .checkOnly) { [weak self] event in
                        guard let self, self.permissionCheck?.id == id, case let .finished(completion) = event else { return }
                        self.permissionCheck = nil
                        if self.startCancelled || self.parentEnded { self.reply(request, failure: CancellationError()) }
                        else if completion.captureAccess == .ready {
                            self.verifiedCaptureRate = rate
                            self.reply(request)
                        } else {
                            self.reply(request, error: completion.message ?? String(localized: "System audio recording could not be checked. Try LDAC again."),
                                       captureAccess: completion.captureAccess)
                        }
                        if self.parentEnded { Task { await self.restoreAfterParentExit() } }
                    }
                    permissionCheck = probe
                    probe.start()
                    return
                case let .configure(volume, range, preserve): try output?.configure(volume: volume, range: range, preservingUserChange: preserve)
                case .priority: priority = try output?.priorityControl()
                case .handoff:
                    if let output {
                        let state = output.routeRecovery
                        send(.recovery(.init(address: state.address, model: state.model, sampleRate: state.sampleRate,
                            defaults: state.defaults, controls: state.controls, selected: true)))
                        try output.selectForHandoff()
                    }
                case .validate: try output?.validateForRecovery()
                case .parkOutput:
                    guard let output else { throw LDACOutputDeselectedError() }
                    guard try output.parkForPhone() else { throw LDACPhoneFallbackUnavailableError() }
                case .resumeParkedOutput:
                    guard let output, output.isParkedForPhone, !output.routeRecovery.selected else { throw LDACOutputDeselectedError() }
                    try output.validateForRecovery()
                    let state = output.routeRecovery
                    send(.recovery(.init(address: state.address, model: state.model, sampleRate: state.sampleRate,
                        defaults: state.defaults, controls: state.controls, selected: true)))
                    try output.resumeFromPhone()
                case .reconnect: priority = try output?.prepareForReconnect()
                case .prepared: try output?.finishPreparation()
                case .silence: output?.silence()
                case let .start(id, configuration, recovery, restore):
                    guard session == nil, let address, claimTask == nil, permissionCheck == nil else { throw LDACOwnerError(message: String(localized: "LDAC did not stop completely.")) }
                    let capturePermissionMode: LDACNativeSession.CapturePermissionMode =
                        verifiedCaptureRate == configuration.sampleRate ? .verified : .check
                    verifiedCaptureRate = nil
                    let clock = restore ? nil : try output?.nativeClockControl()
                    let session = LDACNativeSession(id: id, address: address, helpers: .init(bundle: .main), gain: 0,
                        outputDeviceUID: LDACNativeOutput.uid, outputSampleRate: output?.routeRecovery.sampleRate, clock: clock,
                        priority: restore ? nil : priority, configuration: configuration,
                        recoveryAttempt: recovery, restoringOnly: restore, capturePermissionMode: capturePermissionMode,
                        equalizer: equalizerCurve) { [weak self] event in
                        guard let self, self.session?.id == id else { return }
                        if case .formatChanged = event, let output = self.output {
                            self.send(.recovery(output.routeRecovery))
                        }
                        if case let .finished(completion) = event {
                            self.session = nil
                            self.restoreAfterSession = completion.canRetry && !completion.waitForReconnect
                            self.targetDisconnected = completion.targetDisconnected
                        }
                        self.send(.session(id, event))
                        if self.parentEnded, self.session == nil { Task { await self.restoreAfterParentExit() } }
                    }
                    self.session = session
                    session.start()
                case let .stop(restore):
                    stoppingRestore = stoppingRestore && restore
                    session?.stop(restoreAudio: stoppingRestore && output?.isParkedForPhone != true)
                case let .recover(reason): session?.recoverConnection(reason: reason)
                case let .verify(reason): session?.verifyConnectionLoss(reason: reason)
                case .allowHandoff: session?.allowHandoff()
                case .park: session?.park()
                case .resumeParkedStream: session?.resumeParkedStream()
                case let .allowParkedStart(authorization): session?.allowParkedStart(authorization)
                case let .gain(gain): session?.updateGain(gain)
                case let .equalizer(curve):
                    equalizerCurve = curve
                    session?.updateEqualizer(curve)
                case let .configuration(configuration): session?.updateConfiguration(configuration)
                case let .restore(recovery, restoreHeadphoneOutput):
                    guard output == nil else { throw LDACOwnerError(message: String(localized: "LDAC did not stop completely.")) }
                    let output = LDACNativeOutput(id: UUID(), address: recovery.address) { _ in }
                    self.output = output
                    claimTask = Task {
                        var failure: String?
                        var diagnostic: LDACNativeSession.Diagnostic?
                        do {
                            try await output.claim(model: recovery.model, targetAddress: recovery.address,
                                sampleRate: recovery.sampleRate, recovering: recovery)
                        } catch {
                            failure = error.localizedDescription
                            diagnostic = LDACOwnerError(error).diagnostic
                        }
                        let restoreError = await output.restoreAndRelease(restoreHeadphoneOutput: restoreHeadphoneOutput)
                        reply(request, error: failure ?? restoreError, diagnostic: diagnostic)
                        exit(failure == nil && restoreError == nil ? EXIT_SUCCESS : EXIT_FAILURE)
                    }
                    return
                case let .release(disconnected, restoreHeadphoneOutput):
                    guard session == nil, claimTask == nil, permissionCheck == nil else { throw LDACOwnerError(message: String(localized: "LDAC did not stop completely.")) }
                    parentEnded = true
                    Task { await release(disconnected: disconnected, restoreHeadphoneOutput: restoreHeadphoneOutput, request: request) }
                    return
                }
                reply(request)
            } catch {
                if case let .start(id, _, _, _) = request.command {
                    send(.session(id, .finished(.init(message: String(localized: "LDAC did not stop completely."),
                        canRetry: false, requiresAttention: true, targetDisconnected: false, waitForReconnect: false))))
                } else { reply(request, failure: error) }
            }
        }

        private func parentExited() {
            guard !parentEnded else { return }
            parentEnded = true
            claimTask?.cancel()
            output?.silence()
            if let session { session.stop(restoreAudio: stoppingRestore && output?.isParkedForPhone != true) }
            else if let permissionCheck { permissionCheck.stop(restoreAudio: false) }
            else if claimTask == nil { Task { await restoreAfterParentExit() } }
        }

        private func restoreAfterParentExit() async {
            if restoreAfterSession, stoppingRestore, output?.isParkedForPhone != true, let address {
                restoreAfterSession = false
                let id = UUID()
                let session = LDACNativeSession(id: id, address: address, helpers: .init(bundle: .main), gain: 0,
                    restoringOnly: true) { [weak self] event in
                    guard let self, self.session?.id == id else { return }
                    if case let .finished(completion) = event {
                        self.session = nil
                        Task { await self.release(disconnected: completion.targetDisconnected) }
                    }
                }
                self.session = session
                session.start()
            } else { await release(disconnected: targetDisconnected) }
        }

        private func release(disconnected: Bool, restoreHeadphoneOutput: Bool = true, request: LDACOwnerRequest? = nil) async {
            guard !releasing else { return }
            releasing = true
            let error = await output?.restoreAndRelease(targetDisconnected: disconnected,
                restoreHeadphoneOutput: restoreHeadphoneOutput && stoppingRestore && !disconnected && output?.isParkedForPhone != true)
            if let request { reply(request, error: error) }
            exit(error == nil ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }
}
#endif
