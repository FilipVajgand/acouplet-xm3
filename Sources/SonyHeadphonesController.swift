import Combine
import CoreBluetooth
import Foundation
import OSLog
@preconcurrency import IOBluetooth

protocol SonyServiceRecord: AnyObject {
    func getRFCOMMChannelID(_ channelID: UnsafeMutablePointer<BluetoothRFCOMMChannelID>!) -> IOReturn
}

extension IOBluetoothSDPServiceRecord: SonyServiceRecord {}

protocol SonyBluetoothDevice: AnyObject where Self: NSObject {
    var name: String! { get }
    var addressString: String! { get }
    func isClassicConnected() -> Bool
    func isPaired() -> Bool
    func openConnection(_ target: Any!) -> IOReturn
    func sonyServiceRecord(for uuid: IOBluetoothSDPUUID) -> (any SonyServiceRecord)?
    func performSonySDPQuery(_ target: any SonyServiceDiscoveryDelegate) -> IOReturn
    func openSonyRFCOMMChannel(withChannelID channelID: BluetoothRFCOMMChannelID, delegate: Any) -> (IOReturn, (any RFCOMMChannel)?)
}

protocol SonyServiceDiscoveryDelegate: AnyObject {
    @MainActor func sonySDPQueryComplete(_ device: any SonyBluetoothDevice, status: IOReturn)
}

extension IOBluetoothDevice: SonyBluetoothDevice {
    func isClassicConnected() -> Bool {
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        if let connected = SonyBLEIdentity.classicConnectionState(for: self) { return connected }
        #endif
        return isConnected()
    }

    func sonyServiceRecord(for uuid: IOBluetoothSDPUUID) -> (any SonyServiceRecord)? {
        getServiceRecord(for: uuid)
    }

    func performSonySDPQuery(_ target: any SonyServiceDiscoveryDelegate) -> IOReturn {
        performSDPQuery(target)
    }

    func openSonyRFCOMMChannel(withChannelID channelID: BluetoothRFCOMMChannelID, delegate: Any) -> (IOReturn, (any RFCOMMChannel)?) {
        var openedChannel: IOBluetoothRFCOMMChannel?
        let result = openRFCOMMChannelAsync(&openedChannel, withChannelID: channelID, delegate: delegate)
        return (result, openedChannel)
    }
}

@MainActor
final class SonyHeadphonesController: NSObject, ObservableObject {
    enum LinkState: Equatable {
        case searching, disconnected, opening, handshaking, ready, controlBusy
        case failed(String)
    }

    enum PowerOffState: Equatable {
        case sending, acknowledged, disconnected, unconfirmed
    }

    enum Setting: Hashable {
        case dsee, soundLeakageReduction, voiceContents
        case legacySoundEffect(SonyLegacySoundEffect.Kind)
        case bassBoost, lrBalanceCorrection, turnKeyEQ, ultSoundEffectAssignment, customSoundEffect
        case soundEffect, customEQ
        case system(SonySystemFeature)
        case automaticPowerOff, voiceAssistant, sidetone, touchAssignments, touchCustomActions, speakToChatOptions
        case voiceGuidance, voiceGuidanceVolume, voiceGuidanceLanguage
        case voiceGuidanceTone(SonyVoiceGuidance.Tone)
        case soundPressureMode, musicHandover, microphoneOperation, adaptiveVolumeWithLimitation
        case maxVolumeEnabled, maxVolumePreset
        case batteryCare, autoPowerSave, powerSaveEffect, touchPanelBacklight, stamina, powerSavingMode, bluetoothStandby, autoStandby
        case speakerLighting(SonySpeakerLighting.Parameter)
        case speakerDJ
        case speakerKaraoke(SonyKaraoke.Setting)
        case auracastScan, auracastReception
        case leAudioStandby
        case tvSoundBooster
        case soundFieldOptimization
        case upmix(SonyUpmix.Variant)
        case backgroundMusic
        case listeningModeAssignments
        case equalizer, equalizerReadback, playbackVolume, callVolume, noiseControl, noiseToggle, noiseTest
    }

    private struct BatteryRead {
        var transmissionOrdinal: UInt64 = 0
        let id = UUID()
        var transmitted = false
        var isObsolete = false
        var timedOut = false
        var timeout: DispatchWorkItem?
    }

    private struct PowerRead {
        var transmissionOrdinal: UInt64 = 0
        let id = UUID()
        let features: SonyPowerFeatures
        var setting: Setting
        var requestID: UUID?
        var resolvesUnconfirmed = false
        var transmitted = false
        var isObsolete = false
        var isRetired = false
        var timedOut = false
        var timeout: DispatchWorkItem?
    }

    private struct PartyLightingDrag {
        enum Target: Equatable {
            case lighting(SonySpeakerLighting.PartyItem)
            case dj(SonyDJControl.Effect)
        }

        let target: Target
        var move: [UInt8]
        var started = false
        var ending = false

        func payload(operation: UInt8) -> [UInt8] {
            [move[0], move[1], operation] + move.dropFirst(3)
        }
    }

    private struct BluetoothStandbyChange {
        let requestID: UUID
        let session: UInt64
        var receivedAlert = false
        var confirmationID: UUID?
        var replyPayload: [UInt8]?
    }

    private struct NoiseControlRead {
        var transmissionOrdinal: UInt64 = 0
        let asmType: UInt8
        let requestID: UUID?
        let resolvesUnconfirmed: Bool
        var isObsolete = false
        var hasNewerNotification = false
        var hasReceivedResponse = false
        var timedOut = false
    }

    private struct LegacySettingRead {
        var transmissionOrdinal: UInt64 = 0
        let requestID: UUID?
        let resolvesUnconfirmed: Bool
        var isObsolete = false
    }

    private struct CodecSource: Equatable {
        let session: UInt64
        let generation: UInt64
        let connectionID: UInt8
    }

    private struct CodecRead {
        var transmissionOrdinal: UInt64?
        var source: (source: CodecSource, deadline: ContinuousClock.Instant)?
    }

    private struct SystemRead {
        var transmissionOrdinal: UInt64 = 0
        var id = UUID()
        var requestID: UUID?
        var errorSetting: Setting?
        var resolvesUnconfirmed = false
        var transmitted = false
        var isObsolete = false
        var isRetiredSidetoneRead = false
        var timedOut = false
        var timeout: DispatchWorkItem?
    }

    private struct EqualizerRead {
        var transmissionOrdinal: UInt64 = 0
        let id = UUID()
        let setting: Setting?
        let requestID: UUID?
        var unconfirmedRequestID: UUID?
        var transmitted = false
        var timedOut = false
    }

    private struct DiscoveryRead {
        var transmissionOrdinal: UInt64 = 0
        var id = UUID()
        var transmitted = false
        var retryTransmitted = false
        var retried = false
        var resolved = false
        var timeout: DispatchWorkItem?
    }

    private struct InventoryRead {
        var transmissionOrdinal: UInt64 = 0
        let id = UUID()
        let requestID: UUID?
        var transmitted = false
        var timedOut = false
        var isObsolete = false
    }

    private struct PlaybackRead {
        var transmissionOrdinal: UInt64 = 0
        let id = UUID()
        let sourceGeneration: UInt64
        let requestID: UUID?
        let resolvesUnconfirmed: Bool
        var timedOut = false
        var isObsolete = false
        var refreshRequested = false
    }

    private enum PlaybackRefresh: Hashable { case all, musicVolume, legacyMetadata }

    private struct InitialFeatureReadSequence {
        var groups: [[[UInt8]]] = []
        var transmissionOrdinal: UInt64?
        var queued = false
        var acknowledged = false
        var received = false

        var currentQuery: [UInt8]? { groups.first?.first }

        mutating func append(_ query: [UInt8]) {
            if let index = groups.firstIndex(where: { $0[0][0] & 0xF0 == query[0] & 0xF0 && $0[0][1] == query[1] }) {
                if !groups[index].contains(query) { groups[index].append(query) }
            } else {
                groups.append([query])
            }
        }

        func contains(_ query: [UInt8]) -> Bool { groups.contains { $0.contains(query) } }

        mutating func prepare(_ query: [UInt8]) {
            guard currentQuery == query else { return }
            transmissionOrdinal = nil
            queued = true
            acknowledged = false
            received = false
        }

        mutating func acknowledge(_ query: [UInt8]) -> Bool {
            guard currentQuery == query, transmissionOrdinal != nil else { return false }
            acknowledged = true
            return received
        }

        mutating func advance(skippingFeature: Bool = false) {
            if skippingFeature { groups.removeFirst() }
            else {
                groups[0].removeFirst()
                if groups[0].isEmpty { groups.removeFirst() }
            }
            transmissionOrdinal = nil
            queued = false
            acknowledged = false
            received = false
        }
    }

    private struct SoundPressureRead {
        var transmissionOrdinal: UInt64 = 0
        let id = UUID()
        let generation: UInt64
        var transmitted = false
        var timedOut = false
    }

    private struct ExposureRead {
        let id = UUID()
        let current: Bool
        let deadline = DispatchTime.now() + 120
        var transmissionOrdinal: UInt64?
        var history: SonyExposureHistory
    }

    private struct WearingStatusRead {
        var transmissionOrdinal: UInt64 = 0
        let id = UUID()
        let generation: UInt64
        var transmitted = false
        var timedOut = false
    }

    private struct ClassicWrite {
        let data: NSMutableData
        let channel: any RFCOMMChannel
        let session: UInt64
        let waitsForResponse: Bool
        var hasStarted = false
        let timeout: DispatchWorkItem
        let completion: () -> Void
    }

    private struct MultipointConnection {
        let device: (any SonyBluetoothDevice)?
        let address: String
        let model: SonyDeviceModel
        let hash: String?
        let peripheralID: UUID?
        let usesBLE: Bool
        let controlAddresses: Set<String>
    }

    @Published private(set) var deviceName = String(localized: "Sony headphones")
    @Published private(set) var address = ""
    @Published private(set) var isDeviceConnected = false
    /// When the headphones closed the control link while their Bluetooth connection stayed up.
    /// They do this, together with closing their audio stream, when they are switched off.
    private(set) var controlLinkClosedByHeadphonesAt: Date?
    /// The error shown after the headphones closed the control link. It no longer applies once the
    /// headphones have disconnected, as switched-off headphones do moments later.
    private var controlLinkLossMessage: String?
    @Published private(set) var linkState: LinkState = .searching {
        didSet {
            guard oldValue != linkState else { return }
            if case let .failed(message) = linkState {
                recordDiagnostic("state=failed; \(message)", failure: true)
            } else {
                recordDiagnostic("state=\(linkState)")
            }
        }
    }
    @Published private(set) var powerOffState: PowerOffState?
    @Published private(set) var noiseControlMode: NoiseControlMode?
    @Published private(set) var ambientLevel = 10
    @Published private(set) var focusOnVoice = false
    @Published private(set) var noiseControl: SonyNoiseControl?
    @Published private(set) var noiseToggle: SonyNoiseToggle?
    @Published private(set) var noiseTest: SonyNoiseTest?
    @Published private(set) var noiseControlDisplayState: SonyNoiseControl.State?
    let noiseModeChanges = PassthroughSubject<SonyNoiseModeChange, Never>()
    let audioSourceChanges = PassthroughSubject<SonyMultipointDevice, Never>()
    #if !ACOUPLET_PUBLIC_APIS_ONLY
    let musicSourceConfirmations = PassthroughSubject<SonyMultipointDevice?, Never>()
    #endif
    @Published private(set) var batteries = SonyBatteries()
    @Published private(set) var isChargingInCase = false
    private var chargingCaseTimeout: DispatchWorkItem?
    private var caseBatteryObservedAt: Date?
    private var batteryReports: [UInt8: [UInt8]] = [:]
    #if !ACOUPLET_PUBLIC_APIS_ONLY
    @Published private(set) var nativeBatterySnapshot: SonyNativeBatterySnapshot?
    private(set) var lastReadyMenuBarControls: MenuBarHeadphoneControls?
    #endif
    @Published private(set) var lowBatteryReadings: [SonyLowBatteryPolicy.Reading] = []
    #if !ACOUPLET_PUBLIC_APIS_ONLY
    private let nativeAppearanceRefresh: SonyNativeAppearanceRefresh?
    #endif

    var notificationSession: UInt64 { controlSession }
    var lowBatteryNotificationDeviceID: String? {
        guard !isSimulated, isReady, isDeviceConnected, deviceModel != .unknown else { return nil }
        return SonyBLEIdentity.normalizedAddress(address)
    }

    #if !ACOUPLET_PUBLIC_APIS_ONLY
    private var nativeBatteryIdentifier: UUID? {
        guard !isSimulated, isReady, isDeviceConnected, deviceModel.isEarbuds,
              let device, device.isPaired(), Self.normalizedAddress(device.addressString ?? "") == address else { return nil }
        return SonyBLEIdentity.classicPeripheralIdentifier(for: device)
    }

    func nativeBatteryPublication(at date: Date) -> SonyNativeBatteryPublication? {
        guard let identifier = nativeBatteryIdentifier, let snapshot = nativeBatterySnapshot,
              device?.isClassicConnected() == true, snapshot.identifier == identifier else { return nil }
        return SonyNativeBatteryPublication(address: address, controlSession: controlSession, snapshot: snapshot, at: date)
    }

    func nativeCaseBatteryPublication(at date: Date) -> SonyNativeCaseBatteryPublication? {
        guard let identifier = nativeBatteryIdentifier, let snapshot = nativeBatterySnapshot,
              device?.isClassicConnected() == true, snapshot.identifier == identifier else { return nil }
        return SonyNativeCaseBatteryPublication(address: address, controlSession: controlSession, snapshot: snapshot, at: date)
    }
    #endif
    @Published private(set) var availableNoiseModes: [NoiseControlMode] = [.off, .anc, .ambient]
    @Published private(set) var isApplyingChange = false
    @Published private(set) var equalizer = SonyEqualizer()
    var equalizerPreset: EqualizerPreset? { equalizer.presetID.flatMap(EqualizerPreset.init(rawValue:)) }
    @Published private(set) var customEqualizer = EqualizerSettings.flat
    /// While Acouplet streams LDAC to headphones that switch their own equalizer off for LDAC, the
    /// selection Acouplet applies to the audio instead, as the headphones would report it: the preset,
    /// the level count, then the levels.
    @Published private var ldacEqualizerReport: [UInt8]?
    @Published private(set) var isStreamingLDAC = false
    #if !ACOUPLET_PUBLIC_APIS_ONLY
    /// The graphic equalizer's curve while it is on. During LDAC it replaces the headphones' own selection.
    @Published var graphicEqualizerCommand: String?
    /// Sent when a preset or curve of the headphones is chosen during LDAC, which takes over from the
    /// graphic equalizer.
    let headphoneEqualizerChoices = PassthroughSubject<Void, Never>()
    #endif
    private var learnedEqualizerLevels: [UInt8: [UInt8]] = [:]
    private var pendingEqualizerRestore: [UInt8]?
    private var pendingManualEqualizerRestore: [UInt8]?
    private var equalizerRestoreWork: DispatchWorkItem?
    var ldacEqualizerRestoreDelay: TimeInterval = 2
    @Published private(set) var equalizerReadbackID: UUID?
    @Published private var requestedEqualizerPayload: [UInt8]?
    private var requestedEqualizerULTModeChange = false
    @Published private(set) var firmwareVersion: String?
    @Published private(set) var displayFirmwareVersion: String?
    var firmwareVersionLabel: String? { displayFirmwareVersion ?? firmwareVersion }
    @Published private(set) var firmwareUpdateIdentity: SonyFirmwareUpdateIdentity?
    @Published private(set) var protocolVersion: UInt32?
    @Published private(set) var protocolInformation: SonyProtocolInfo?
    @Published private(set) var legacyControls: SonyLegacyControls?
    @Published private(set) var legacySurround = SonyLegacySoundEffect(kind: .surround)
    @Published private(set) var legacySoundPosition = SonyLegacySoundEffect(kind: .soundPosition)
    @Published private(set) var legacyOptimizer = SonyLegacyOptimizer()
    @Published private(set) var legacyIndicators = SonyLegacyIndicators()
    @Published private(set) var legacyOptimizerTransition: SonyLegacyOptimizerTransition?
    @Published private(set) var deviceInformation = SonyDeviceInformation()
    @Published private(set) var audioFeatures = SonyAudioFeatures()
    @Published private(set) var systemFeatures = SonySystemFeatures()
    @Published private(set) var powerFeatures = SonyPowerFeatures()
    @Published private(set) var speakerLighting = SonySpeakerLighting()
    @Published private(set) var djControl = SonyDJControl()
    @Published private(set) var karaoke = SonyKaraoke()
    @Published private(set) var auracast = SonyAuracast()
    @Published private(set) var lightingModeAlert: SonyConnectionAlert?
    @Published private(set) var bluetoothStandbyAlert: SonyConnectionAlert?
    @Published private(set) var turnKeyImportAlert: SonyConnectionAlert?
    @Published private var turnKeyImportJudged = false
    private var turnKeyImportReply: [UInt8]?
    private var ultAssignmentBaseline: SonyULTSoundEffectAssignment?
    private var customSoundEffectBaseline: SonyCustomSoundEffect?
    private var soundEffectSelectionBeforeWrite: UInt8?
    private var customEQBeforeWrite: SonyCustomEQ?
    @Published private(set) var touchAssignments = SonyTouchAssignments()
    @Published private(set) var voiceGuidance = SonyVoiceGuidance()
    @Published private(set) var earTipFit = SonyEarTipFit()
    @Published private(set) var earTipFitTransition: SonyEarTipFitTransition?
    @Published private(set) var wearingPosition = SonyWearingPosition()
    @Published private(set) var checkingWearingPosition = false
    @Published private(set) var wearingPositionResult: SonyWearingPosition.Result?
    @Published private(set) var wearingPositionTimedOut = false
    @Published private(set) var headGesturePractice = SonyHeadGesturePractice()
    @Published private(set) var headGesturePracticeTransition: SonyHeadGesturePracticeTransition?
    @Published private(set) var earbudFinder: EarbudFinderController?
    private var earbudFinderObservation: AnyCancellable?
    @Published private(set) var soundPressure = SonySoundPressure()
    @Published private(set) var volumeProtection = SonyVolumeProtection()
    @Published private(set) var usbProtection = SonyUSBProtection()
    @Published private(set) var soundPressureReadError: String?
    @Published private(set) var soundPressureAutomaticRefreshSuspended = false
    @Published private var soundPressureRead: SoundPressureRead?
    @Published private(set) var exposureHistory: SonyExposureHistory?
    @Published private(set) var currentExposure: SonyExposureHistory?
    @Published private(set) var exposureReadError: String?
    @Published private var exposureRequest: UUID?
    @Published private var exposureRequiresReconnect = false
    @Published private(set) var wearingStatus = SonyWearingStatus()
    @Published private(set) var wearingStatusReadID: UUID?
    @Published private(set) var playback = SonyPlayback()
    @Published private var table2CapabilitiesSession: UInt64?
    #if !ACOUPLET_PUBLIC_APIS_ONLY
    @Published private(set) var musicVolumeReadbackID: UUID?
    @Published private(set) var musicStatusReadbackID: UUID?
    #endif
    @Published private(set) var pendingPlaybackCommand: SonyPlaybackCommand?
    @Published private(set) var playbackReadError: String?
    @Published private(set) var multipoint = SonyMultipoint()
    @Published private(set) var linkAutoSwitch = SonyLinkAutoSwitch()
    @Published private(set) var microphoneOperation = SonyMicrophoneOperation()
    @Published private(set) var adaptiveVolumeWithLimitation = SonyAdaptiveVolumeWithLimitation()
    @Published private(set) var adaptiveVolumeCaution: SonyConnectionAlert?
    @Published private(set) var voiceAssistantSideAlert: SonyVoiceAssistantSideAlert?
    @Published private(set) var voiceAssistantSetupOptions: [SonyVoiceAssistantOption]?
    @Published private(set) var leAudioRestrictions = SonyLEAudioRestrictions()
    @Published private(set) var leAudioStandby = SonyLEAudioStandby()
    @Published private(set) var leAudioCapabilities = SonyLEAudioCapabilities()
    @Published private(set) var sourceTransition: SonySourceTransition? {
        didSet {
            if let sourceTransition, sourceTransition.requestID != oldValue?.requestID {
                invalidateCodecSource()
            }
        }
    }
    private var sourceSelectionAuthorization: (requestID: UUID, payload: [UInt8], isCurrent: () -> Bool)?
    @Published private(set) var deviceActionTransition: SonyDeviceActionTransition?
    @Published private(set) var multipointTransition: SonyMultipointTransition?
    @Published private var inventoryRead: InventoryRead?
    @Published private(set) var legacyPairingModeRequest: Bool?
    @Published private(set) var legacyPairingModeError: String?
    @Published private(set) var lastConnectionAlert: SonyConnectionAlert?
    @Published private(set) var connectionTransition: SonyConnectionTransition?
    @Published private(set) var connectionModeError: String?
    @Published private(set) var pendingChanges: [Setting: [UInt8]] = [:]
    @Published private(set) var settingErrors: [Setting: String] = [:] {
        didSet {
            for (setting, message) in settingErrors where oldValue[setting] != message {
                recordDiagnostic("setting=\(setting) failed; \(message)", failure: true)
            }
        }
    }
    @Published private(set) var supportedFunctions: Set<UInt8> = []
    @Published private(set) var supportedFunctions2: Set<UInt8> = []
    @Published private(set) var controlChannelID: Int?
    @Published private(set) var usesBluetoothLE = false
    @Published private(set) var isPreparingBluetoothLE = false
    @Published private(set) var controlPeripheralID: UUID?
    @Published private(set) var bluetoothLEError: String?
    private var bluetoothLEDiagnosticError: String?
    @Published private(set) var bluetoothLEHash: String?
    @Published private(set) var retrySecondsRemaining: Int?
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var lastErrorMessage: String?

    var displayColor: SonyDeviceColor? {
        if let color = deviceInformation.color { return color }
        guard let address = SonyBLEIdentity.normalizedAddress(address), let appearance = savedAppearances[address],
              appearance.model == deviceModel else { return nil }
        return appearance.color
    }

    var deviceModel: SonyDeviceModel {
        let advertisedModel = SonyDeviceModel(name: deviceName)
        if let reportedModel = deviceInformation.model {
            let reportedName = deviceInformation.modelName?.uppercased()
            if reportedName == "WH-CH530 SERIES", advertisedModel == .whCH535 { return advertisedModel }
            if reportedName == "WH-CH730N SERIES", advertisedModel == .whCH735N { return advertisedModel }
            return reportedModel
        }
        if advertisedModel == .unknown, let savedIdentity, savedIdentity.classicAddress == address {
            return savedIdentity.model
        }
        return advertisedModel
    }
    private var artworkColor: SonyDeviceColor? {
        #if DEBUG
        if let simulatedArtworkColor { return simulatedArtworkColor }
        #endif
        return displayColor
    }
    var productArtwork: SonyProductArtwork? { deviceModel.productArtwork(for: artworkColor) }
    var usesProductArtwork: Bool { productArtwork != nil }
    var productArtworkSuffix: String {
        deviceModel.artworkSuffix(for: artworkColor) ?? ""
    }
    var supportsCodecStatus: Bool {
        protocolInformation?.generation == .v1 ? legacyIndicators.supportsCodecStatus : audioFeatures.supportsCodecStatus
    }
    var audioCodec: SonyAudioCodec? {
        protocolInformation?.generation == .v1 ? legacyIndicators.codec : audioFeatures.codec
    }
    var supportsConnectionStatus: Bool {
        protocolInformation?.generation == .v1 ? legacyIndicators.supportsConnectionStatus : audioFeatures.supportsConnectionStatus
    }
    var leftConnected: Bool? {
        protocolInformation?.generation == .v1 ? legacyIndicators.leftConnected : audioFeatures.leftConnected
    }
    var rightConnected: Bool? {
        protocolInformation?.generation == .v1 ? legacyIndicators.rightConnected : audioFeatures.rightConnected
    }
    var supportsUpscalingStatus: Bool {
        protocolInformation?.generation == .v1 ? legacyIndicators.supportsUpscalingStatus : audioFeatures.supportsUpscalingStatus
    }
    var upscalingIndicatorType: SonyDSEEType? {
        protocolInformation?.generation == .v1 ? legacyIndicators.upscalingType : audioFeatures.upscalingType
    }
    var upscalingIndicatorStatus: SonyUpscalingStatus? {
        protocolInformation?.generation == .v1 ? legacyIndicators.upscalingStatus : audioFeatures.upscalingStatus
    }
    var supportsDSEE: Bool { legacyControls?.dsee.isSupported ?? audioFeatures.supportsDSEE }
    var dseeType: SonyDSEEType? { legacyControls == nil ? audioFeatures.dseeType : legacyControls?.dsee.type }
    var dseeMode: SonyDSEEMode? { legacyControls == nil ? audioFeatures.dseeMode : legacyControls?.dsee.mode }
    var dseeAvailable: Bool? { legacyControls == nil ? audioFeatures.dseeAvailable : legacyControls?.dsee.available }
    var canSetDSEE: Bool {
        guard isReady, !listeningModeExcludesDSEE,
              pendingChanges[.dsee] == nil, unconfirmedChanges[.dsee] == nil else { return false }
        return legacyControls?.dsee.canSet ?? audioFeatures.canSetDSEE
    }

    func legacySoundEffect(_ kind: SonyLegacySoundEffect.Kind) -> SonyLegacySoundEffect {
        kind == .surround ? legacySurround : legacySoundPosition
    }

    func canSetLegacySoundEffect(_ kind: SonyLegacySoundEffect.Kind) -> Bool {
        isReady && protocolInformation?.generation == .v1 && powerOffState == nil && !isRunningHeadphoneTest
            && connectionTransition?.isFinished != false && sourceTransition?.isFinished != false
            && deviceActionTransition?.isFinished != false && multipointTransition?.isFinished != false
            && pendingChanges[.legacySoundEffect(kind)] == nil && unconfirmedChanges[.legacySoundEffect(kind)] == nil
            && legacySoundEffect(kind).canSet
    }

    func standaloneNoiseControl(_ inquiry: UInt8) -> SonyLegacyNoiseControl? {
        switch inquiry {
        case 1: legacyControls?.standaloneNoiseCancel
        case 3: legacyControls?.standaloneAmbient
        default: nil
        }
    }

    func canSetStandaloneNoiseControl(_ inquiry: UInt8) -> Bool {
        isReady && powerOffState == nil && !isRunningHeadphoneTest
            && connectionTransition?.isFinished != false && sourceTransition?.isFinished != false
            && deviceActionTransition?.isFinished != false && multipointTransition?.isFinished != false
            && pendingChanges[.noiseControl] == nil && unconfirmedChanges[.noiseControl] == nil
            && standaloneNoiseControl(inquiry)?.canSet == true
    }

    func setStandaloneNoiseControl(_ inquiry: UInt8, enabled: Bool, focusOnVoice: Bool? = nil) {
        guard canSetStandaloneNoiseControl(inquiry),
              let payload = standaloneNoiseControl(inquiry)?.setPayload(enabled: enabled, focusOnVoice: focusOnVoice) else { return }
        sendSetting(payload, setting: .noiseControl)
    }
    var showsMenuBarIcon: Bool { (isDeviceConnected || powerOffState != nil || earTipFitTransition != nil || headGesturePracticeTransition != nil || legacyOptimizerTransition != nil || earbudFinder?.isBusy == true || earbudFinder?.mayBeRinging == true || classicConnectionID != nil || hasPendingManualBLEConnection) && deviceModel != .unknown }
    var batteryLevel: Int? { batteries.level }
    var isCharging: Bool { batteries.isCharging }
    var isReady: Bool { linkState == .ready }
    var isBluetoothAccessDenied: Bool { bluetoothAuthorization == .denied || bluetoothAuthorization == .restricted }
    var hasOpenControlTransport: Bool {
        #if DEBUG
        if isSimulated { return isReady }
        if bleTransport?.isReady == true { return true }
        #endif
        return channel?.isOpen() == true
    }
    var hasPendingManualBLEConnection: Bool {
        #if DEBUG
        isPreparingBluetoothLE || (bleTransport.map { !$0.isReady && !$0.shouldCancelAutomaticConnection } ?? false)
        #else
        false
        #endif
    }
    var isCheckingEarTipFit: Bool { earTipFitTransition?.blocksCommands == true }
    var isPracticingHeadGestures: Bool { headGesturePracticeTransition?.blocksCommands == true }
    var isRunningHeadphoneTest: Bool { noiseTestMayBeActive || pendingChanges[.noiseTest] != nil || unconfirmedChanges[.noiseTest] != nil || isCheckingEarTipFit || checkingWearingPosition || isPracticingHeadGestures || legacyOptimizerTransition?.blocksCommands == true || earbudFinder?.blocksCommands == true }
    var headphoneTestNeedsRecovery: Bool {
        earTipFitTransition?.phase == .interrupted || headGesturePracticeTransition?.phase == .interrupted || legacyOptimizerTransition?.phase == .interrupted
    }
    var isPoweringOff: Bool { powerOffState == .sending }
    var supportsPowerOff: Bool { powerOffPayload != nil }
    private var powerOffPayload: [UInt8]? {
        let generation = protocolInformation?.generation
        let functions = generation == .v1 ? legacyControls?.supportedFunctions ?? [] : supportedFunctions
        return SonyPowerOffCommand.payload(generation: generation, supportedFunctions: functions)
    }
    var canPowerOff: Bool { powerOffUnavailableReason == nil }
    var powerOffSession: UInt64? { canPowerOff ? controlSession : nil }
    var powerOffUnavailableReason: String? {
        guard !isRunningHeadphoneTest else { return String(localized: "Finish the current headphone test first.") }
        guard powerOffState == nil else { return String(localized: "Connect the headphones to send another command.") }
        guard isReady else { return String(localized: "Connect the headphones first.") }
        guard supportsPowerOff else { return String(localized: "These headphones do not report power-off support.") }
        guard connectionTransition?.isFinished != false, sourceTransition?.isFinished != false,
              deviceActionTransition?.isFinished != false, multipointTransition?.isFinished != false else {
            return String(localized: "Finish the current connection change first.")
        }
        guard pendingChanges.isEmpty, pendingPlaybackCommand == nil, !isEqualizerUpdatePending,
              !isApplyingChange, ambientWorkItem == nil, commandQueue.pending == nil else {
            return String(localized: "Wait for the current headphone command to finish.")
        }
        return nil
    }
    var canControlPlayback: Bool {
        canSendPlaybackChanges && playback.canControl
    }
    var canControlMusicVolume: Bool {
        canSendPlaybackChanges && playback.canControlMusicVolume
            && playbackReads[playback.musicVolumeQueryPayload]?.timedOut != true
    }
    var canControlCallVolume: Bool {
        guard let query = playback.callVolumeQueryPayload else { return false }
        return canSendPlaybackChanges && playback.canControlCallVolume
            && playbackReads[query]?.timedOut != true
    }
    #if !ACOUPLET_PUBLIC_APIS_ONLY
    var hasCurrentMusicVolumeRead: Bool {
        canSendPlaybackChanges && playback.isSupported && playback.hasKnownStatus
            && (!playback.supportsCallVolume || playback.musicCallStatus == 0) && playback.volume != nil
            && [playback.capabilityQueryPayload, playback.statusQueryPayload, playback.musicVolumeQueryPayload]
                .allSatisfy { playbackFreshQueries.contains($0) && playbackReads[$0]?.timedOut != true }
    }
    var hasFreshReadableMusicVolumeReadback: Bool {
        hasCurrentMusicVolumeRead && musicVolumeReadbackID != nil && musicStatusReadbackID != nil
            && pendingPlaybackRefresh.isEmpty
            && [playback.capabilityQueryPayload, playback.statusQueryPayload, playback.musicVolumeQueryPayload]
                .allSatisfy { playbackReads[$0] == nil && !queuedPlaybackQueries.contains($0)
                    && playbackReadSequence?.queries.contains($0) != true }
    }
    var hasCurrentMusicVolumeControl: Bool {
        playbackControlContextIsAvailable && playback.canControlMusicVolume
            && [playback.capabilityQueryPayload, playback.statusQueryPayload, playback.musicVolumeQueryPayload]
                .allSatisfy { playbackFreshQueries.contains($0) }
    }
    var hasFreshMusicVolumeReadback: Bool {
        hasCurrentMusicVolumeControl && canControlMusicVolume && musicVolumeReadbackID != nil
            && pendingPlaybackRefresh.isEmpty
            && [playback.statusQueryPayload, playback.musicVolumeQueryPayload]
                .allSatisfy { playbackReads[$0] == nil && !queuedPlaybackQueries.contains($0)
                    && playbackReadSequence?.queries.contains($0) != true }
    }
    func recoverMusicVolumeIfNeeded() -> Bool {
        guard expiredLegacyCapabilities.contains(playback.capabilityQueryPayload)
            || [playback.capabilityQueryPayload, playback.statusQueryPayload, playback.musicVolumeQueryPayload]
                .contains(where: { playbackReads[$0]?.timedOut == true }) else { return false }
        return reconnectExpiredControlReads()
    }
    /// Reopens the control link when the music volume stays unusable although no read timed out.
    /// The WH-1000XM3 sometimes answers the first control session after connecting without ever
    /// making its volume controllable; a second session fixes that within a couple of seconds.
    func reopenControlsForUnusableVolume() -> Bool {
        guard !hasFreshMusicVolumeReadback, playbackReads.isEmpty, queuedPlaybackQueries.isEmpty,
              playbackReadSequence == nil, pendingPlaybackRefresh.isEmpty else { return false }
        return reconnectExpiredControlReads(requiringExpiredRead: false)
    }
    func hasCurrentMusicSourceContext(for localAddress: @autoclosure () -> String?) -> Bool {
        guard hasCurrentTable2Capabilities else { return false }
        guard multipoint.supportsInventory else { return true }
        guard !multipoint.inventoryIsStale, let selected = multipoint.selectedSource, selected.isConnected,
              let localAddress = localAddress(),
              let localAddress = SonyBLEIdentity.normalizedAddress(localAddress) else { return false }
        return SonyBLEIdentity.normalizedAddress(selected.address) == localAddress
    }

    enum LDACPreparationIssue: Equatable {
        case readingMultipoint, readingSources, unknownLocalAddress, selectMac(SonyMultipointDevice?)

        var message: String {
            switch self {
            case .readingMultipoint: String(localized: "Waiting for the headphone setting. Reconnect the headphones if it does not arrive.")
            case .readingSources: String(localized: "Reading connected devices…")
            case .unknownLocalAddress: String(localized: "Sync the headphone identity first.")
            case .selectMac: String(localized: "Select this Mac as the headphones’ audio source before starting LDAC.")
            }
        }
    }

    func ldacPreparationIssue(for localAddress: @autoclosure () -> String?) -> LDACPreparationIssue? {
        if (systemFeatures.multipointDisablesLDAC ?? deviceModel.offersLDACOnlyWithoutMultipoint),
           systemFeatures.multipoint?.enabled == nil,
           systemFeatures.multipointSlot != nil || !systemFeatures.generalSettingsAreIdentified {
            return .readingMultipoint
        }
        guard hasCurrentTable2Capabilities else { return .readingSources }
        guard multipoint.supportsInventory else { return nil }
        guard let inventory = multipoint.inventory, !multipoint.inventoryIsStale else { return .readingSources }
        guard inventory.playbackRightID != 0 else { return nil }
        guard let selected = inventory.selectedSource, selected.isConnected else { return .readingSources }
        guard let localAddress = localAddress().flatMap(SonyBLEIdentity.normalizedAddress) else { return .unknownLocalAddress }
        guard selected.address != localAddress else { return nil }
        guard multipoint.supportsSourceControl,
              let mac = multipoint.devices.first(where: { $0.address == localAddress && $0.isConnected }) else {
            return .selectMac(nil)
        }
        guard multipoint.keeping != nil, multipoint.pairingMode != nil, multipoint.available != nil else { return .readingSources }
        return .selectMac(multipoint.keeping == false && multipoint.canControlSources ? mac : nil)
    }
    #endif

    @discardableResult
    func refreshMusicVolume() -> Bool {
        guard isReady, playback.isSupported, powerOffState == nil, !isRunningHeadphoneTest,
              connectionTransition?.isFinished != false, multipointTransition?.isFinished != false,
              sourceTransition?.isFinished != false, deviceActionTransition?.isFinished != false,
              !multipoint.inventoryIsStale else { return false }
        return requestPlayback(.musicVolume)
    }

    private var canSendPlaybackChanges: Bool {
        playbackControlContextIsAvailable && !isRunningHeadphoneTest && pendingPlaybackCommand == nil
            && pendingChanges[.playbackVolume] == nil && pendingChanges[.callVolume] == nil
    }
    private var playbackControlContextIsAvailable: Bool {
        powerOffState == nil && isReady
            && [playback.capabilityQueryPayload, playback.statusQueryPayload]
                .allSatisfy { playbackReads[$0]?.timedOut != true }
            && connectionTransition?.isFinished != false && multipointTransition?.isFinished != false
            && sourceTransition?.isFinished != false && deviceActionTransition?.isFinished != false && !multipoint.inventoryIsStale
    }
    var canRefreshSoundPressure: Bool {
        powerOffState == nil && !isRunningHeadphoneTest && isReady && soundPressure.isSupported && soundPressure.available == true
            && !soundPressure.isStopped && soundPressureRead == nil && exposureRequest == nil && commandQueue.pending == nil
            && connectionTransition?.isFinished != false && multipointTransition?.isFinished != false
            && sourceTransition?.isFinished != false && deviceActionTransition?.isFinished != false
    }
    var isReadingSoundPressure: Bool { soundPressureRead != nil && soundPressureRead?.timedOut == false }
    var canReadExposure: Bool {
        systemControlContextIsAvailable && soundPressure.isSupported && !exposureRequiresReconnect && exposureRequest == nil
            && soundPressureRead == nil && pendingChanges[.soundPressureMode] == nil && commandQueue.pending == nil
    }
    var isReadingExposure: Bool { exposureRequest != nil }
    var canChangeSoundPressureMode: Bool {
        systemControlContextIsAvailable && soundPressure.available == true && exposureRequest == nil
            && soundPressureRead == nil && pendingChanges[.soundPressureMode] == nil && commandQueue.pending == nil
    }
    var canConfigureMaxVolume: Bool {
        systemControlContextIsAvailable && hasCurrentTable2Capabilities && commandQueue.pending == nil
            && pendingChanges[.maxVolumeEnabled] == nil && pendingChanges[.maxVolumePreset] == nil
    }
    var isEqualizerUpdatePending: Bool { requestedEqualizerPayload != nil || pendingChanges[.equalizer] != nil }
    var isULTEqualizerSelectionPending: Bool {
        equalizer.supportsULT && ((isEqualizerUpdatePending && requestedEqualizerULTModeChange)
            || pendingChanges[.equalizer]?.count == 2)
    }
    var earTipFitUnavailableReason: String? {
        guard earTipFit.isSupported else { return String(localized: "These earbuds do not report fit-test support.") }
        if let read = systemReads[SonyEarTipFit.selectionQueryPayload] {
            return read.timedOut ? String(localized: "Fit information was not received. Reconnect the headphones to try again.")
                : String(localized: "Checking headphones…")
        }
        return headphoneTestUnavailableReason
    }
    var headGesturePracticeUnavailableReason: String? {
        guard headGesturePractice.isSupported else { return String(localized: "These headphones do not report head-gesture practice support.") }
        guard systemFeatures[.headGestures]?.available != false else { return String(localized: "Head gestures are currently unavailable.") }
        return headphoneTestUnavailableReason
    }
    var canStartHeadGesturePractice: Bool {
        isReady && headGesturePracticeTransition?.phase == .ready && commandQueue.pending == nil
            && headGesturePractice.available == true && headGesturePractice.mode != .in
            && systemFeatures[.headGestures]?.available != false
    }
    var legacyOptimizerUnavailableReason: String? {
        guard legacyOptimizer.isSupported else { return String(localized: "These headphones do not report NC Optimizer support.") }
        return headphoneTestUnavailableReason
    }
    var canStartLegacyOptimizer: Bool {
        isReady && legacyOptimizerTransition?.phase == .ready && commandQueue.pending == nil && legacyOptimizer.canStart
    }
    private var headphoneTestUnavailableReason: String? {
        guard isReady, powerOffState == nil else { return String(localized: "Connect the headphones first.") }
        guard !noiseTestMayBeActive, pendingChanges[.noiseTest] == nil, unconfirmedChanges[.noiseTest] == nil,
              earTipFitTransition == nil, headGesturePracticeTransition == nil, legacyOptimizerTransition == nil,
              earbudFinder?.blocksCommands != true, earbudFinder?.mayBeRinging != true else { return String(localized: "Finish the current headphone test first.") }
        guard connectionTransition?.isFinished != false, sourceTransition?.isFinished != false,
              multipointTransition?.isFinished != false, deviceActionTransition?.isFinished != false else {
            return String(localized: "Finish the current connection change first.")
        }
        guard pendingChanges.isEmpty, pendingPlaybackCommand == nil, !isEqualizerUpdatePending,
              !isApplyingChange, ambientWorkItem == nil else {
            return String(localized: "Wait for the current headphone change to finish.")
        }
        return nil
    }
    var canStartEarTipFit: Bool {
        isReady && earTipFitTransition?.phase == .ready && commandQueue.pending == nil
            && earTipFit.status?.available == true && earTipFit.status?.mode == .out
            && earTipFit.status?.result == .noError && earTipFit.operation?.state != .started
            && earTipFit.measurementSeries != nil
    }
    var supportsConnectionMode: Bool {
        legacyControls?.connectionQuality.isSupported ?? audioFeatures.supportsConnectionMode
    }
    var supportedConnectionModes: [SonyConnectionMode]? {
        legacyControls.map { $0.connectionQuality.supportedModes } ?? audioFeatures.supportedConnectionModes
    }
    var connectionMode: SonyConnectionMode? {
        legacyControls.map { $0.connectionQuality.mode } ?? audioFeatures.connectionMode
    }
    var canChangeConnectionMode: Bool {
        supportedConnectionModes?.contains {
            $0 != connectionMode && connectionModeUnavailableReason($0) == nil
        } == true
    }

    func connectionModeUnavailableReason(_ mode: SonyConnectionMode) -> String? {
        guard connectionTransition?.isFinished != false else { return String(localized: "Finish the current connection change first.") }
        guard connectionTransition?.generation != .v1 || connectionTransition?.phase != .failed else {
            return String(localized: "Check the connection mode before changing it again.")
        }
        return connectionModePrerequisiteIssue(mode)
    }

    var sourceControlUnavailableReason: String? {
        guard !isRunningHeadphoneTest else { return String(localized: "Finish the current headphone test first.") }
        guard powerOffState == nil else { return String(localized: "Connect the headphones to change settings.") }
        guard isReady else { return String(localized: "Connect the headphones first.") }
        guard deviceActionTransition?.isFinished != false else { return String(localized: "Finish changing the device connection first.") }
        guard pendingPlaybackCommand == nil, pendingChanges[.playbackVolume] == nil, pendingChanges[.callVolume] == nil else { return String(localized: "Wait for the playback change to finish.") }
        guard connectionTransition?.isFinished != false else { return String(localized: "Finish the current connection change first.") }
        guard sourceTransition?.isFinished != false else { return String(localized: "Changing the audio source…") }
        guard multipointTransition?.isFinished != false else { return String(localized: "Finish changing device connections first.") }
        if let inventoryRead, inventoryRead.timedOut || inventoryRead.requestID != nil {
            return inventoryRead.timedOut ? String(localized: "The device list was not received. Reconnect the headphones to try again.") : String(localized: "Reading connected devices…")
        }
        guard multipoint.canControlSources else { return String(localized: "Audio source controls are currently unavailable.") }
        return nil
    }

    func leAudioUnavailableReason(_ feature: SonyLEAudioRestrictions.Feature) -> String? {
        leAudioRestrictions.restricts(feature, codec: audioFeatures.codec)
            ? String(localized: "Unavailable with LE Audio.") : nil
    }

    var canRefreshDevices: Bool {
        powerOffState == nil && !isRunningHeadphoneTest && isReady && inventoryRead == nil && sourceTransition?.isFinished != false && connectionTransition?.isFinished != false
            && multipointTransition?.isFinished != false && deviceActionTransition?.isFinished != false && legacyPairingModeRequest == nil
    }

    func deviceActionUnavailableReason(_ action: SonyPeripheralAction, device: SonyMultipointDevice) -> String? {
        guard !isRunningHeadphoneTest else { return String(localized: "Finish the current headphone test first.") }
        guard powerOffState == nil else { return String(localized: "Connect the headphones to change settings.") }
        guard isReady else { return String(localized: "Connect the headphones first.") }
        guard deviceActionTransition?.isFinished != false, sourceTransition?.isFinished != false,
              connectionTransition?.isFinished != false, multipointTransition?.isFinished != false, legacyPairingModeRequest == nil else {
            return String(localized: "Finish the current connection change first.")
        }
        if inventoryRead?.timedOut == true {
            return String(localized: "The device list was not received. Reconnect the headphones to try again.")
        }
        guard pendingChanges.isEmpty, pendingPlaybackCommand == nil, !isEqualizerUpdatePending, !isApplyingChange,
              ambientWorkItem == nil else { return String(localized: "Wait for the current headphone change to finish.") }
        if let reason = leAudioUnavailableReason(.pairedDevices) { return reason }
        guard action != .unpair || multipoint.supportsLegacyInventory, multipoint.canManageDevices else {
            return String(localized: "Device connection controls are currently unavailable.")
        }
        if action == .connect {
            guard let maximum = multipoint.maxConnectedDevices else { return String(localized: "Refresh the device list to read the connection limit.") }
            guard multipoint.devices.filter(\.isConnected).count < Int(maximum) else { return String(localized: "Disconnect a device before connecting another.") }
        }
        guard multipoint.peripheralActionPayload(action, address: device.address) != nil else { return String(localized: "The device connection changed. Refresh the device list.") }
        return nil
    }

    var ldacRequiresMultipointOff: Bool {
        systemFeatures.multipoint?.enabled == true
            && (systemFeatures.multipointDisablesLDAC ?? deviceModel.offersLDACOnlyWithoutMultipoint)
    }

    var multipointUnavailableReason: String? {
        guard !isRunningHeadphoneTest else { return String(localized: "Finish the current headphone test first.") }
        guard powerOffState == nil else { return String(localized: "Connect the headphones to change settings.") }
        guard isReady else { return String(localized: "Connect the headphones first.") }
        guard deviceActionTransition?.isFinished != false else { return String(localized: "Finish changing the device connection first.") }
        guard connectionTransition?.isFinished != false, sourceTransition?.isFinished != false,
              multipointTransition?.isFinished != false else { return String(localized: "Finish the current connection change first.") }
        guard pendingChanges.isEmpty, pendingPlaybackCommand == nil, !isEqualizerUpdatePending, !isApplyingChange else { return String(localized: "Wait for the current headphone change to finish.") }
        guard multipointReadbacks.isEmpty, multipointQueuedReadSlot == nil else { return String(localized: "Waiting for the headphone setting. Reconnect the headphones if it does not arrive.") }
        guard fixedAlertsEnabled else { return String(localized: "Preparing connection controls…") }
        guard systemFeatures.multipointSlot != nil, systemFeatures.multipoint?.available == true,
              systemFeatures.multipoint?.enabled != nil else { return String(localized: "This setting is currently unavailable.") }
        guard !address.isEmpty, !usesBluetoothLE || (bluetoothLEHash != nil && controlPeripheralID != nil) else {
            return String(localized: "Sync the headphone identity first.")
        }
        return nil
    }

    private func connectionModePrerequisiteIssue(_ mode: SonyConnectionMode) -> String? {
        guard !isRunningHeadphoneTest else { return String(localized: "Finish the current headphone test first.") }
        guard powerOffState == nil else { return String(localized: "Connect the headphones to change settings.") }
        guard deviceActionTransition?.isFinished != false else { return String(localized: "Finish changing the device connection first.") }
        guard pendingPlaybackCommand == nil, pendingChanges[.playbackVolume] == nil, pendingChanges[.callVolume] == nil else { return String(localized: "Wait for the playback change to finish.") }
        guard sourceTransition?.isFinished != false else { return String(localized: "Finish changing the audio source first.") }
        guard multipointTransition?.isFinished != false else { return String(localized: "Finish changing device connections first.") }
        guard isReady else { return String(localized: "Connect the headphones first.") }
        guard mode.sonyValue != nil, supportedConnectionModes?.contains(mode) == true else {
            return String(localized: "This mode is unavailable.")
        }
        if let reason = leAudioUnavailableReason(.connectionPreference) { return reason }
        #if !DEBUG
        guard mode != .lowLatency else { return String(localized: "Bluetooth LE controls are unavailable in this version.") }
        #endif
        guard let current = connectionMode, current.sonyValue != nil else { return String(localized: "Connection mode is unavailable.") }
        if let quality = legacyControls?.connectionQuality {
            guard quality.setPayload(mode) != nil else { return String(localized: "Connection mode is unavailable.") }
            guard pendingChanges.isEmpty, unconfirmedChanges.isEmpty, !isEqualizerUpdatePending,
                  !isApplyingChange, ambientWorkItem == nil else { return String(localized: "Wait for the current headphone change to finish.") }
            guard protocolVersion.map({ $0 < 0x4000 }) == true || fixedAlertsEnabled else { return String(localized: "Preparing connection controls…") }
        } else {
            guard audioFeatures.connectionModeAvailable == true else { return String(localized: "Connection mode is unavailable.") }
            guard fixedAlertsEnabled else { return String(localized: "Preparing connection controls…") }
        }
        if audioFeatures.connectionModeInquiryType == 0x05, (current == .lowLatency) != (mode == .lowLatency) {
            guard audioFeatures.leftConnected == true, audioFeatures.rightConnected == true else {
                return String(localized: "Connect both earbuds first.")
            }
            guard bluetoothLEHash != nil, !address.isEmpty, isSimulated || device != nil else {
                return String(localized: "Sync the headphone identity first.")
            }
        }
        return nil
    }
    var controlProtocol: String {
        guard let protocolInformation else { return String(localized: "Unknown") }
        let version = protocolInformation.generation == .v1 ? "MDR v1" : "MDR v2"
        return usesBluetoothLE ? "\(version) · Bluetooth LE" : controlChannelID.map { "\(version) · RFCOMM \($0)" } ?? version
    }
    var statusText: String {
        switch linkState {
        case .searching: bluetoothAuthorization == .notDetermined ? String(localized: "Waiting for Bluetooth permission…") : String(localized: "Searching…")
        case .disconnected: String(localized: "Disconnected")
        case .opening: String(localized: "Connecting…")
        case .handshaking: String(localized: "Syncing…")
        case .ready: String(localized: "Connected")
        case .controlBusy: String(localized: "Controls busy")
        case .failed(let message): message
        }
    }

    var diagnosticReport: String {
        let lastIssue = lastErrorMessage != nil && lastErrorMessage == bluetoothLEError
            ? bluetoothLEDiagnosticError ?? bluetoothLEError ?? "None" : lastErrorMessage ?? "None"
        let controlState: String
        if case .failed = linkState { controlState = lastIssue } else { controlState = statusText }
        var lines = [
            "Acouplet diagnostics",
            "Current headphone snapshot:",
            "Device model: \(deviceModel.name)",
            "Bluetooth address: \(address.isEmpty ? "Not found" : "Available; omitted")",
            "Bluetooth device: \(isDeviceConnected ? "Connected" : "Disconnected")",
            "Sony control: \(controlState)",
            "Sony control session: \(controlSession)",
            "Protocol: \(controlProtocol)",
            "Protocol version: \(protocolVersion.map { String(format: "%08X", $0) } ?? "Unknown")",
            "LE peripheral: \(controlPeripheralID == nil ? "Not connected" : "Connected; identifier omitted")",
            "Sony BLE identity: \(bluetoothLEHash == nil ? "Unknown" : "Available; omitted")",
            "Last LE connection issue: \(bluetoothLEDiagnosticError ?? bluetoothLEError ?? "None")",
            "Firmware: \(firmwareVersion ?? "Unknown")",
            "Firmware update service: \(firmwareUpdateIdentity?.key ?? "Unknown")",
            "Battery: \(batteryLevel.map { "\($0)%" } ?? "Unknown")",
            "Left: \(batteries.left.map { "\($0.level)%" } ?? "Not reported")",
            "Right: \(batteries.right.map { "\($0.level)%" } ?? "Not reported")",
            "Case: \(batteries.caseBattery.map { "\($0.level)% (last reported)" } ?? "Not reported")",
            "Battery replies (raw): \(batteryReports.keys.sorted().map { batteryReports[$0]!.map { String(format: "%02X", $0) }.joined(separator: " ") }.joined(separator: "; "))",
            "Left charging: \(batteries.left?.chargingState.title ?? "Unknown")",
            "Right charging: \(batteries.right?.chargingState.title ?? "Unknown")",
            "Case charging (last reported): \(batteries.caseBattery?.chargingState.title ?? "Unknown")",
            "Battery thresholds (raw; single/left/right/case): \([batteries.single, batteries.left, batteries.right, batteries.caseBattery].map { $0?.lowBatteryThreshold.map(String.init) ?? "Not reported" }.joined(separator: "/"))",
            "Noise control: \(noiseControlDisplayState?.isNoiseCancellingSS == true ? "NCSS" : noiseControlMode?.title ?? "Unknown")",
            "Equalizer: \(equalizerPreset?.title ?? "Unknown")",
            "Headphone codec: \(audioCodec?.title ?? "Unknown")",
            "Ear-tip fit workflow: \(earTipFitTransition.map { String(describing: $0.phase) } ?? "Not open")",
            "Ear-tip fit issue: \(earTipFitTransition?.message ?? "None")",
            "Head-gesture practice: \(headGesturePracticeTransition.map { String(describing: $0.phase) } ?? "Not open")",
            "Head-gesture practice issue: \(headGesturePracticeTransition?.message ?? "None")",
            "Listening level: \(soundPressure.reading.map { String(describing: $0) } ?? "Unknown")",
            "Listening level available: \(soundPressure.available.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Listening level interval: \(soundPressure.intervalSeconds.map { "\($0) s" } ?? "Unknown")",
            "Last listening level issue: \(soundPressureReadError ?? "None")",
            "Selected headphone source connection: \(multipoint.selectedSource.map { String($0.connectionID) } ?? "Unknown")",
            "Keep audio source: \(multipoint.keeping.map { $0 ? "On" : "Off" } ?? "Unknown")",
            "Multipoint enabled: \(systemFeatures.multipoint?.enabled.map { $0 ? "On" : "Off" } ?? "Unknown")",
            "Multipoint change: \(multipointTransition.map { String(describing: $0.phase) } ?? "None")",
            "Paired source count: \(multipoint.devices.count), stale: \(multipoint.inventoryIsStale)",
            "Source change: \(sourceTransition.map { String(describing: $0.phase) } ?? "None")",
            "Device connection change: \(deviceActionTransition.map { String(describing: $0.phase) } ?? "None")",
            "Connection preference: \(connectionMode?.title ?? "Unknown")",
            "Connection preference change: \(connectionTransition.map { String(describing: $0.phase) } ?? "None")",
            "Requested connection preference: \(connectionTransition?.targetMode.title ?? "None")",
            "Connection preference confirmed: \(connectionTransition.map { $0.preferenceConfirmed ? "Yes" : "No" } ?? "Unknown")",
            "Connection preference issue: \(connectionModeError ?? "None")",
            "Supported connection modes: \(supportedConnectionModes.map { $0.map(\.title).joined(separator: ", ") } ?? "Unknown")",
            "Connection mode available: \((legacyControls.map { $0.connectionQuality.available } ?? audioFeatures.connectionModeAvailable).map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Headphone LE Audio standby: \(leAudioStandby.enabled.map { $0 ? "On" : "Off" } ?? "Unknown"), setting available: \(leAudioStandby.available.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Left connected: \(leftConnected.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Right connected: \(rightConnected.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Connection mode status: \(audioFeatures.connectionModeStatus.map(String.init) ?? "Unknown"), \(audioFeatures.connectionModeAdditionalStatus.map(String.init) ?? "Unknown")",
            "LDAC exclusions: \(audioFeatures.connectionModeLDACExclusions.map { String(describing: $0) } ?? "Unknown")",
            "Connection alert: \(lastConnectionAlert.map { "format=\($0.format.rawValue) message=\($0.messageID) action=\($0.actionType)" } ?? "None")",
            "DSEE: \(dseeMode?.title ?? "Unknown")",
            "DSEE available: \(dseeAvailable.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Automatic power-off: \(automaticPowerOff?.knownCurrent?.title ?? "Unknown")",
            "Remembered power-off timer: \(automaticPowerOff?.hasKnownParameter == true ? automaticPowerOff?.last?.title ?? "Unknown" : "Unknown")",
            "Automatic power-off available: \(automaticPowerOff?.available.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Power saving mode: \(powerFeatures.powerSavingMode?.enabled.map { $0 ? "On" : "Off" } ?? "Unknown")",
            "Power saving mode available: \(powerFeatures.powerSavingMode?.available.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Bluetooth Standby: \(powerFeatures.bluetoothStandby?.enabled.map { $0 ? "On" : "Off" } ?? "Unknown")",
            "Bluetooth Standby available: \(powerFeatures.bluetoothStandby?.available.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Auto Standby: \(powerFeatures.autoStandby?.enabled.map { $0 ? "On" : "Off" } ?? "Unknown")",
            "Auto Standby available: \(powerFeatures.autoStandby?.available.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Auto Standby candidate: \(powerFeatures.autoStandby?.candidate.map(String.init) ?? "Unknown")",
            "Charge in use supported: \(powerFeatures.supportsChargeInUse ? "Yes" : "No")",
            "Sidetone: \(systemFeatures.sidetone?.enabled.map { $0 ? "On" : "Off" } ?? "Unknown")",
            "Sidetone available: \(systemFeatures.sidetone?.available.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Speech sensitivity: \(systemFeatures.speakToChatOptions?.sensitivity?.title ?? "Unknown")",
            "Speak-to-Chat delay: \(systemFeatures.speakToChatOptions?.delay?.title ?? "Unknown")",
            "Touch assignments: \(touchAssignments.selectedPresets.map { $0.map { String(format: "%02X", $0) }.joined(separator: " ") } ?? "Unknown")",
            "Voice guidance: \(voiceGuidance.enabled.map { $0 ? "On" : "Off" } ?? "Unknown")",
            "Voice guidance volume: \(voiceGuidance.volume.map(String.init) ?? "Unknown")",
            "Playback state: \(playback.state.map { String(describing: $0) } ?? "Unknown")",
            "Playback available: \(playback.available.map { $0 ? "Yes" : "No" } ?? "Unknown")",
            "Headphone music volume: \(playback.volume.map(String.init) ?? "Unknown")",
            "Headphone music volume range: \(playback.musicVolumeRange.map { "\($0.lowerBound)...\($0.upperBound)" } ?? "Unknown")",
            "Headphone music volume controllable: \(canControlMusicVolume ? "Yes" : "No")",
            "Playback music/call status: \(playback.musicCallStatus.map(String.init) ?? "Unknown")",
            "Playback inquiry: \(playback.playbackInquiryType); mute reporting: \(playback.supportsMute)",
            "Headphone music muted: \(playback.musicMuted.map(String.init) ?? "Unknown")",
            "Headphone call muted: \(playback.callMuted.map(String.init) ?? "Unknown")",
            "Capabilities: \(supportedFunctions.count) table 1, \(supportedFunctions2.count) table 2",
            "Table 1 functions: \(supportedFunctions.sorted().map { String(format: "%02X", $0) }.joined(separator: " "))",
            "Table 2 functions: \(supportedFunctions2.sorted().map { String(format: "%02X", $0) }.joined(separator: " "))",
            "Last sync: \(lastSyncDate?.formatted(date: .numeric, time: .standard) ?? "Never")",
            "Last error: \(lastIssue)",
        ]
        if let status = systemFeatures.callSettings?.status {
            lines.append("Call settings available: \(status.available ? "Yes" : "No"), setting mode active: \(status.inSettingMode ? "Yes" : "No"), test sound enabled: \(status.testSoundEnabled ? "Yes" : "No"), device in call: \(status.inCall ? "Yes" : "No")")
        }
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        lines.insert("Native device appearance: \(nativeAppearanceRefresh?.diagnosticDescription ?? "Disabled")", at: 10)
        lines.insert("Native battery observations: \(nativeBatterySnapshot?.diagnosticDescription(at: Date()) ?? "Unavailable")", at: 21)
        #endif
        return lines.map { DiagnosticHistory.line($0, redacting: diagnosticPrivateNames) }.joined(separator: "\n")
            + "\nHeadphone codec observed with selected source: \(diagnosticSelectedSourceCodec ?? "Unavailable")"
            + "\n\nHeadphone control history\n" + diagnosticHistory.report
    }

    var diagnosticPrivateNames: [String] { [deviceName == deviceModel.name ? "" : deviceName] + multipoint.devices.map(\.name) }

    private var currentCodecSource: CodecSource? {
        guard protocolInformation?.generation == .v2, audioFeatures.supportsCodecStatus, isDeviceConnected, systemControlContextIsAvailable,
              hasCurrentTable2Capabilities, !multipoint.inventoryIsStale,
              let source = multipoint.selectedSource, source.isConnected else { return nil }
        return CodecSource(session: controlSession, generation: playbackSourceGeneration, connectionID: source.connectionID)
    }

    private var diagnosticSelectedSourceCodec: String? {
        guard let observation = selectedSourceCodec, observation.source == currentCodecSource,
              let source = multipoint.selectedSource else { return nil }
        let label = (source.classOfDevice >> 8) & 0x1F == 2 ? "Phone connection" : "Source connection"
        return "\(label) \(source.connectionID). Headphones report \(observation.codec.title)."
    }

    private func invalidateCodecSource() {
        codecSource = nil
        selectedSourceCodec = nil
        attemptedCodecSourceRead = false
        codecRead?.source = nil
    }

    private func requestCodecForCurrentSource() {
        guard let codecSource, codecSource.source == currentCodecSource, ContinuousClock.now < codecSource.deadline,
              !attemptedCodecSourceRead, !codecRepliesAreAmbiguous, codecRead == nil else { return }
        send(SonyAudioFeatures.codecQueryPayload)
    }

    private func observeCodecInventory(fresh: Bool, readback: Bool) {
        let current = currentCodecSource
        if current == nil || codecSource?.source != current { invalidateCodecSource() }
        guard fresh, let current else { return }
        codecSource = (current, ContinuousClock.now.advanced(by: .seconds(8)))
        if readback { requestCodecForCurrentSource() }
    }

    private func observeCodecReport(_ payload: [UInt8]) {
        let codec = payload.count == 3 ? SonyAudioCodec(rawValue: payload[2]) : nil
        if codec != selectedSourceCodec?.codec { selectedSourceCodec = nil }
        guard let read = codecRead, receivedAfter(read.transmissionOrdinal) else { return }
        if payload[0] == 0x15 {
            if codec == nil || codec != audioFeatures.codec { codecRead?.source = nil }
            return
        }
        guard let codec else { return }
        codecRead = nil
        if let sample = read.source, ContinuousClock.now < sample.deadline, sample.source == currentCodecSource {
            switch codec {
            case .sbc, .aac, .ldac, .aptX, .aptXHD, .lc3: selectedSourceCodec = (sample.source, codec)
            default: break
            }
        }
        requestCodecForCurrentSource()
    }

    private func beginCodecRead() {
        codecRead?.transmissionOrdinal = completedTransmissionOrdinal
        if !codecRepliesAreAmbiguous, let codecSource, ContinuousClock.now < codecSource.deadline, codecSource.source == currentCodecSource {
            codecRead?.source = codecSource
            attemptedCodecSourceRead = true
        }
    }

    private var diagnosticHistory = DiagnosticHistory()

    private func recordDiagnostic(_ message: String, failure: Bool = false) {
        diagnosticHistory.record("session=\(controlSession) \(message)", failure: failure, redacting: diagnosticPrivateNames)
    }

    private func recordDiagnosticCommand(_ event: String, frame: SonyFrame) {
        let opcode = frame.payload.first.map { String(format: "%02X", $0) } ?? "none"
        recordDiagnostic("\(event) type=\(String(format: "%02X", frame.type)) opcode=\(opcode) sequence=\(frame.sequence)")
    }

    /// Launch with `--trace-control-frames` to log every control frame's bytes, for protocol debugging.
    private static let tracesControlFrames = CommandLine.arguments.contains("--trace-control-frames")

    private static func traceFrame(_ direction: String, _ frame: SonyFrame) {
        let bytes = frame.payload.map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.notice("Frame \(direction, privacy: .public) type=\(String(format: "%02X", frame.type), privacy: .public) sequence=\(frame.sequence) payload=\(bytes, privacy: .public)")
    }

    private var recordsDiagnosticCommands: Bool {
        stage != .ready || !pendingChanges.isEmpty || pendingPlaybackCommand != nil || powerOffState != nil
            || connectionTransition?.isFinished == false || sourceTransition?.isFinished == false
            || deviceActionTransition?.isFinished == false || multipointTransition?.isFinished == false
            || isRunningHeadphoneTest
    }

    private enum Stage { case idle, protocolInfo, supportFunctions, bleIdentity, noiseControl, ready, unsupported }
    private static let sonyUUIDBytes: [[UInt8]] = [
        [0x95, 0x6C, 0x7B, 0x26, 0xD4, 0x9A, 0x4B, 0xA8,
         0xB0, 0x3F, 0xB1, 0x7D, 0x39, 0x3C, 0xB6, 0xE2],
        [0x96, 0xCC, 0x20, 0x3E, 0x50, 0x68, 0x46, 0xAD,
         0xB3, 0x2D, 0xE3, 0x16, 0xF5, 0xE0, 0x69, 0xBA],
    ]

    private static let asmByFunction: [(function: UInt8, type: UInt8)] = [
        (0x6D, 0x19), (0x6C, 0x18), (0x6B, 0x17), (0x6A, 0x16), (0x68, 0x15),
        (0x65, 0x14), (0x64, 0x13), (0x63, 0x12), (0x62, 0x11), (0x61, 0x01), (0x67, 0x22), (0x66, 0x21),
    ]
    private static let logger = Logger(subsystem: "dev.baglayan.Acouplet", category: "SonyBluetooth")

    private let identityDefaults: UserDefaults?
    private var capabilityCache: SonyCapabilityCache
    private var capabilityCacheKey: SonyCapabilityCache.Key?
    private var legacyCapabilityReads: InitialFeatureReadSequence?
    private var legacyCapabilityTimeout: DispatchWorkItem?
    private var expiredLegacyCapabilities: Set<[UInt8]> = []
    private var legacyCapabilityQueries: Set<[UInt8]> = []
    private var deferredCapabilityCommands: [(payload: [UInt8], type: UInt8, retryingDiscovery: Bool)] = []
    private let displayOnly: Bool
    let pinnedAddress: String?
    private var savedIdentity: SonyBLEIdentity.VerifiedDevice?
    private var savedAppearances: [String: SonyBLEIdentity.Appearance]
    private var device: (any SonyBluetoothDevice)?
    private var classicConnectionID: UUID?
    private var classicConnections: [UUID: ClassicConnection] = [:]
    private var serviceDiscoveryID: UUID?
    private var serviceDiscoveries: [UUID: ServiceDiscovery] = [:]
    private var cachedServiceOpenIsAutomatic: Bool?
    var pairedDeviceInventory: [any SonyBluetoothDevice]?
    private var channel: (any RFCOMMChannel)?
    private var channelIO: RFCOMMChannelIO?
    private var retiringChannelIO: [ObjectIdentifier: RFCOMMChannelIO] = [:]
    private var classicWrites: [UInt: ClassicWrite] = [:]
    private var nextClassicWriteID: UInt = 0
    let rfcommCloseCompletion = DispatchGroup()
    private var pendingClassicOpenID: UUID?
    private var classicIncomingData: [(data: Data, transmissionID: UUID?, transmissionOrdinal: UInt64)] = []
    private var classicIncomingDataLength = 0
    #if DEBUG
    private var bleTransport: SonyBLETransport?
    private var preparingBLETransport: SonyBLETransport?
    #endif
    private var expectedBLEIdentity: SonyBLEIdentity.ConnectionTarget?
    private var bluetoothLEIdentityReadOrdinal: UInt64?
    private var controlSession: UInt64 = 0 {
        didSet { invalidateCodecSource() }
    }
    var preferencePaneSession: UInt64 { controlSession }
    @Published private var fixedAlertsEnabled = false
    private var transmittedFrame: SonyFrame?
    private var connectionRequestID: UUID?
    private var connectionTransmissionOrdinal: UInt64?
    private(set) var lastConnectionModeChangeID: UUID?
    private var connectionModeTimeout: DispatchWorkItem?
    private var modeReadbacks: [(request: UUID?, transmissionOrdinal: UInt64)] = []
    private var pendingInboundAcknowledgments = 0
    private var transitionDevice: (any SonyBluetoothDevice)?
    private var transitionAddress: String?
    private var transitionHash: String?
    private var transitionPeripheralID: UUID?
    private var transitionModel = SonyDeviceModel.unknown
    private var controlAddresses: Set<String> = []
    private var transitionControlAddresses: Set<String> = []
    private var recoveryUsesBLE: Bool?
    private var recoveryClassicAddress: String?
    private var commonConnectionRecoveryAddress: String?
    private var commonConnectionBLETarget: SonyBLEIdentity.ConnectionTarget?
    private var commonConnectionHoldAddress: String?
    private var commonConnectionFailureWasConnected: Bool?
    private var refreshTimer: Timer?
    @Published private var bluetoothAuthorization: CBManagerAuthorization?
    private var isInitializingBluetooth = false
    private var refreshAfterBluetoothInitialization = false
    private var bluetoothInitializationID: UUID?
    private var isBluetoothInitialized = false
    private var isSystemSleeping = false
    private(set) var isTerminating = false
    var terminationDrainTimeout: TimeInterval = 1.5
    private var terminationDrain: (id: UUID, completion: @MainActor () -> Void)?
    private var terminationDrainExpired = false
    private var retryWorkItem: DispatchWorkItem?
    private var ambientWorkItem: DispatchWorkItem?
    private var commandTimeoutWorkItem: DispatchWorkItem?
    private var handshakeTimeoutWorkItem: DispatchWorkItem?
    private var handshakeID: UUID?
    private var equalizerWorkItem: DispatchWorkItem?
    private var equalizerDebounceID: UUID?
    private var equalizerRead: EqualizerRead?
    private var equalizerReadTimeout: DispatchWorkItem?
    private var inventoryReadTimeout: DispatchWorkItem?
    private var sourceTimeout: DispatchWorkItem?
    private var deviceActionTimeout: DispatchWorkItem?
    private var deviceActionTransmissionOrdinal: UInt64?
    private var legacyPairingModeTransmissionOrdinal: UInt64?
    private var legacyPairingModeTimeout: DispatchWorkItem?
    private var legacyPeripheralReads: [[UInt8]: SystemRead] = [:]
    private var multipointTimeout: DispatchWorkItem?
    private var multipointTimeoutID: UUID?
    private var multipointTimeoutPhase: SonyMultipointTransition.Phase?
    @Published private var multipointReadbacks: [(slot: UInt8, request: UUID?, transmissionOrdinal: UInt64)] = []
    @Published private var multipointQueuedReadSlot: UInt8?
    private var multipointConnection: MultipointConnection?
    private var multipointTransmissionOrdinal: UInt64?
    private var multipointRecoveryAttempts = 0
    private var musicHandoverReadOrdinal: UInt64?
    private var unconfirmedEqualizerRequestID: UUID?
    private var acknowledgmentTimeout: DispatchWorkItem?
    private var transmissionID: UUID?
    private var transmissionOrdinal: UInt64 = 0
    private var completedTransmissionOrdinal: UInt64 = 0
    private var receivedTransmissionOrdinal: UInt64?
    private var connectionTimeSyncSession: UInt64?
    private var connectionTimeAcknowledgment: (ordinal: UInt64, deadline: DispatchTime)?
    private var commandQueue = SonyCommandQueue() {
        willSet {
            if (commandQueue.pending == nil) != (newValue.pending == nil) {
                objectWillChange.send()
            }
        }
    }
    private var settingTimeouts: [Setting: DispatchWorkItem] = [:]
    private var settingRefreshes: [Setting: DispatchWorkItem] = [:]
    private var settingRequests: [Setting: UUID] = [:]
    private var settingTransmissionOrdinals: [Setting: UInt64] = [:]
    private var unconfirmedChanges: [Setting: [UInt8]] = [:]
    private var queuedSpeakToChatOptions: SonySpeakToChatOptions?
    private var queuedTouchChange: (key: UInt8, selection: [UInt8], sharedKeys: Set<UInt8>)?
    private var systemReads: [[UInt8]: SystemRead] = [:]
    private var tvSoundBoosterWriteBaseline: [UInt8]?
    private var backgroundMusicWriteBaseline: [UInt8]?
    private var listeningModeAssignmentWrite: (item: SonyListeningModeAssignments.Item, baseline: [UInt8])?
    private var microphoneOperationWriteBaseline: [UInt8]?
    private var voiceGuidanceReads: [[UInt8]: SystemRead] = [:]
    private var queuedPlaybackSource: String?
    private var queuedVolumeSource: String?
    private var queuedMusicVolumeIsCurrent: (() -> Bool)?
    private var soundPressureGeneration: UInt64 = 0
    private var soundPressureReadTimeout: DispatchWorkItem?
    private var exposureRead: ExposureRead?
    private var exposureReadTimeout: DispatchWorkItem?
    private var exposureTimeoutDeadline = DispatchTime.distantFuture
    private var wearingStatusGeneration: UInt64 = 0
    private var wearingStatusRead: WearingStatusRead?
    private var wearingStatusReadTimeout: DispatchWorkItem?
    private var lastSoundPressureRequest: ContinuousClock.Instant?
    private(set) var playbackSourceGeneration: UInt64 = 0
    private var codecRead: CodecRead?
    private var codecRepliesAreAmbiguous = false
    private var codecSource: (source: CodecSource, deadline: ContinuousClock.Instant)?
    private var attemptedCodecSourceRead = false
    private var selectedSourceCodec: (source: CodecSource, codec: SonyAudioCodec)?
    private var announcedAudioSourceAddress: String?
    private var playbackFreshQueries: Set<[UInt8]> = []
    private var playbackReads: [[UInt8]: PlaybackRead] = [:]
    private var queuedPlaybackQueries: Set<[UInt8]> = []
    private var playbackReadTimeouts: [[UInt8]: DispatchWorkItem] = [:]
    private var playbackReadSequence: SonyPlaybackReadSequence?
    private var pendingPlaybackRefresh: Set<PlaybackRefresh> = []
    private var initialFeatureReads: InitialFeatureReadSequence?
    private var initialFeatureReadTimeout: DispatchWorkItem?
    private var stream = SonyFrameStream()
    private var lastReceivedSequence: UInt8?
    private var stage: Stage = .idle {
        didSet {
            if oldValue != stage { recordDiagnostic("stage=\(stage)") }
        }
    }
    private var asmType: UInt8?
    private var noiseControlRead: NoiseControlRead?
    private var noiseControlReadSequence: InitialFeatureReadSequence?
    private var acknowledgedNoiseSettings: Set<Setting> = []
    private var noiseSettingConfirmations: [Setting: [UInt8]] = [:]
    private var noiseTestMayBeActive = false
    private var noiseTestCompletion: (mode: NoiseControlMode?, noiseCancellingSS: Bool)?
    private var queuedNoiseControlRead = false
    private var noiseControlRefresh: (id: UUID, work: DispatchWorkItem)?
    private var noiseControlRefreshAttempted = false
    private var noiseControlSawValidChanging = false
    private var requestedNoiseControlPayload: [UInt8]?
    private var requestedNoiseControlPreservesAdaptation = true
    private var noiseControlWriteState: SonyNoiseControl.State?
    private var noiseToggleWriteKey: UInt8?
    private var settingIntent: (setting: Setting, requestID: UUID, continuation: CheckedContinuation<Void, Error>)?
    private var noiseMetadataReads: [[UInt8]: UInt64] = [:]
    private var noiseReadTimeouts: [[UInt8]: (id: UUID, work: DispatchWorkItem?)] = [:]
    private var noiseAvailabilityReadObsolete = false
    private var reconnectAutomatically = true
    private var legacyOptimizerTimeout: DispatchWorkItem?
    private var legacyOptimizerTimeoutPhase: SonyLegacyOptimizerTransition.Phase?
    private var headGesturePracticeTimeout: DispatchWorkItem?
    private var headGesturePracticeTimeoutPhase: SonyHeadGesturePracticeTransition.Phase?
    private var earTipFitTimeout: DispatchWorkItem?
    private var earTipFitTimeoutPhase: SonyEarTipFitTransition.Phase?
    private var wearingPositionOrdinal: UInt64?
    private var wearingPositionTimeout: DispatchWorkItem?
    private var powerOffRequestSession: UInt64?
    private var batteryReads: [[UInt8]: BatteryRead] = [:]
    private var powerReads: [[UInt8]: PowerRead] = [:]
    private var lightingReads: [[UInt8]: SystemRead] = [:]
    private var karaokeControlsBeforeWrite: [UInt8]?
    private var lightingModeAlertReply: (payload: [UInt8], requestID: UUID)?
    private var adaptiveVolumeCautionReply: (payload: [UInt8], requestID: UUID)?
    private var adaptiveVolumeCautionSeen = false
    private var voiceAssistantSideReply: (payload: [UInt8], requestID: UUID)?
    private var voiceAssistantSideAlertSeen = false
    private var lightingModeAlertSeen = false
    private var partyLightingDrag: PartyLightingDrag?
    private var partyLightingClock: Task<Void, Never>?
    private var lightingColorPreview: SonySpeakerLighting.RGB?
    private var lightingColorPreviewClock: Task<Void, Never>?
    private var isPreviewingLightingColor = false
    private var lightingColorPreviewWasSent = false
    private var powerRequestIDs: [Setting: UUID] = [:]
    private var staminaChange: SonyStaminaChange?
    private var bluetoothStandbyChange: BluetoothStandbyChange?
    private var isSimulated = false
    private var lastReadyTransportWasBluetoothLE = false
    #if DEBUG
    private var simulatesSettingReplies = false
    #endif
    private var retryAttempt = 0
    private var deviceActionRecoveryAttempts = 0
    private var nextRetryDate: Date?
    private var syncPollCount = 0
    private var supportsTable2 = false
    private var supportFunctionsReadOrdinal: UInt64?
    @Published private var discoveryReads: [[UInt8]: DiscoveryRead] = [:]
    private var firmwareUpdateQueries: [[UInt8]: UInt64] = [:]
    private var legacyFirmwareUpdateValues: [UInt8: String] = [:]
    private var legacyReads: [[UInt8]: UInt64] = [:]
    private var queuedLegacyReads: Set<[UInt8]> = []
    private var legacyOptionalReadTimeouts: [[UInt8]: (id: UUID, work: DispatchWorkItem?)] = [:]
    private var obsoleteLegacyBatteryReads: Set<[UInt8]> = []
    private var obsoleteLegacyIndicatorReads: Set<[UInt8]> = []
    private var legacyDSEERead: LegacySettingRead?
    private var legacyDSEEAvailabilityReadObsolete = false
    private var legacyDSEEReadTimeouts: [[UInt8]: (id: UUID, work: DispatchWorkItem?)] = [:]
    private var legacySoundEffectReads: [[UInt8]: LegacySettingRead] = [:]
    private var legacySoundEffectReadTimeouts: [[UInt8]: (id: UUID, work: DispatchWorkItem?)] = [:]

    private var timedOutLegacyReads: Set<[UInt8]> {
        Set(legacyDSEEReadTimeouts.compactMap { $0.value.work == nil ? $0.key : nil })
            .union(legacySoundEffectReadTimeouts.compactMap { $0.value.work == nil ? $0.key : nil })
            .union(legacyOptionalReadTimeouts.compactMap { $0.value.work == nil ? $0.key : nil })
            .union(noiseReadTimeouts.compactMap { $0.value.work == nil ? $0.key : nil })
    }

    private var hasExpiredControlRead: Bool {
        !expiredLegacyCapabilities.subtracting([SonyCapabilityIdentity.queryPayload]).isEmpty
            || !timedOutLegacyReads.isEmpty
            || batteryReads.values.contains(where: { $0.timedOut })
            || equalizerRead?.timedOut == true
            || noiseControlRead?.timedOut == true
            || systemReads.values.contains(where: { $0.timedOut })
            || powerReads.values.contains(where: { $0.timedOut })
            || lightingReads.values.contains(where: { $0.timedOut })
            || voiceGuidanceReads.values.contains(where: { $0.transmitted && $0.isObsolete && $0.timeout == nil })
            || playbackReads.values.contains(where: { $0.timedOut })
            || soundPressureRead?.timedOut == true
            || inventoryRead?.timedOut == true
            || wearingStatusRead?.timedOut == true
    }

    init(startAutomatically: Bool = true, simulated: Bool = false, simulatedReady: Bool = false, identityDefaults: UserDefaults? = nil,
         pinnedAddress: String? = nil, advertisedName: String? = nil, displayOnly: Bool = false,
         nativeAppearanceRefreshEnabled: Bool = false) {
        precondition(pinnedAddress == nil || SonyBLEIdentity.normalizedAddress(pinnedAddress!) != nil)
        self.pinnedAddress = pinnedAddress.flatMap(SonyBLEIdentity.normalizedAddress)
        self.identityDefaults = identityDefaults
        capabilityCache = SonyCapabilityCache(defaults: identityDefaults)
        self.displayOnly = displayOnly
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        nativeAppearanceRefresh = nativeAppearanceRefreshEnabled && !simulated && !simulatedReady && !displayOnly
            ? SonyNativeAppearanceRefresh() : nil
        #endif
        let identities = identityDefaults.map(SonyBLEIdentity.savedDevices) ?? [:]
        savedIdentity = self.pinnedAddress.flatMap { identities[$0] } ?? (self.pinnedAddress == nil && identities.count == 1 ? identities.values.first : nil)
        savedAppearances = identityDefaults.map(SonyBLEIdentity.savedAppearances) ?? [:]
        super.init()
        address = self.pinnedAddress ?? ""
        if let advertisedName { deviceName = advertisedName }
        guard !displayOnly else {
            linkState = .disconnected
            return
        }
        #if DEBUG
        isSimulated = simulated || simulatedReady
        simulatesSettingReplies = simulatedReady || CommandLine.arguments.contains("-ui-testing")
        if isSimulated, !simulatedReady {
            linkState = .disconnected
            return
        }
        if simulatedReady {
            simulateDeviceConnection(named: CommandLine.arguments.contains("--wh-device") ? "WH-1000XM5" : "WF-1000XM5")
            return
        }
        #endif
        guard startAutomatically else {
            linkState = .disconnected
            return
        }
        start()
    }

    private func rememberDeviceAppearance() {
        guard let address = SonyBLEIdentity.normalizedAddress(address), deviceInformation.model != nil else { return }
        if let appearance = savedAppearances[address], appearance.model != deviceModel {
            savedAppearances[address] = nil
            if let identityDefaults { SonyBLEIdentity.removeAppearance(for: address, in: identityDefaults) }
        }
        guard let color = deviceInformation.color,
              let appearance = SonyBLEIdentity.Appearance(classicAddress: address, model: deviceModel, color: color),
              savedAppearances[address] != appearance else { return }
        savedAppearances[address] = appearance
        if let identityDefaults { SonyBLEIdentity.save(appearance, in: identityDefaults) }
    }

    #if DEBUG
    var simulatedPendingFrame: SonyFrame? { isSimulated ? commandQueue.pending : nil }
    var simulatedControlSession: UInt64 { controlSession }
    var simulatedControlAddresses: Set<String> { controlAddresses }
    var simulatedReconnectAutomatically: Bool { reconnectAutomatically }
    var simulatedHandshakeTimeoutPending: Bool { handshakeTimeoutWorkItem != nil }
    private(set) var simulatedHandshakeTimeoutDeadline: DispatchTime?
    private(set) var simulatedAcknowledgmentTimeoutDeadline: DispatchTime?
    var simulatedEarTipFitTimeoutPending: Bool { earTipFitTimeout != nil }
    var simulatedHeadGesturePracticeTimeoutPending: Bool { headGesturePracticeTimeout != nil }
    func simulateAcknowledgmentTimeout() { acknowledgmentTimeout?.perform() }
    func simulateNoiseReadTimeout(_ query: [UInt8]) { noiseReadTimeouts[query]?.work?.perform() }
    func simulatedNoiseReadTimeoutID(_ query: [UInt8]) -> UUID? {
        guard noiseReadTimeouts[query]?.work != nil else { return nil }
        return noiseReadTimeouts[query]?.id
    }
    func simulateSystemReadTimeout(_ query: [UInt8]) { systemReads[query]?.timeout?.perform() }
    func simulateVoiceGuidanceReadTimeout(_ query: [UInt8]) { voiceGuidanceReads[query]?.timeout?.perform() }
    func simulatePowerReadTimeout(_ query: [UInt8], type: UInt8 = 0x0C) { powerReads[[type] + query]?.timeout?.perform() }
    func simulatePartyLightingTick() { flushPartyLightingMove() }
    func simulateLightingColorPreviewTick() { _ = flushLightingColorPreview() }
    func simulateBatteryReadTimeout(_ query: [UInt8]) { batteryReads[query]?.timeout?.perform() }
    func simulateBatteryRefresh() { requestBattery() }
    func simulatePlaybackReadTimeout(_ query: [UInt8]) { playbackReadTimeouts[query]?.perform() }
    func simulateInitialFeatureReadTimeout() { initialFeatureReadTimeout?.perform() }
    func simulateLegacyCapabilityReadTimeout() { legacyCapabilityTimeout?.perform() }
    var simulatedLegacyCapabilityQuery: [UInt8]? { legacyCapabilityReads?.currentQuery }
    func simulateSoundPressureReadTimeout() { soundPressureReadTimeout?.perform() }
    func simulateInventoryReadTimeout() { inventoryReadTimeout?.perform() }
    func simulateDiscoveryReadTimeout(_ query: [UInt8], type: UInt8 = 0x0C) { discoveryReads[[type] + query]?.timeout?.perform() }
    func simulatedDiscoveryReadTimeoutID(_ query: [UInt8], type: UInt8 = 0x0C) -> UUID? {
        guard let read = discoveryReads[[type] + query], read.timeout != nil else { return nil }
        return read.id
    }
    func simulatedDiscoveryReadTimeoutWork(_ query: [UInt8], type: UInt8 = 0x0C) -> DispatchWorkItem? {
        discoveryReads[[type] + query]?.timeout
    }
    func simulateWearingStatusReadTimeout() { wearingStatusReadTimeout?.perform() }
    func simulateChargingCaseTimeout() { chargingCaseTimeout?.perform() }
    func simulateCaseBatteryExpiry(at date: Date) { expireCaseBattery(at: date) }

    func simulateTouchReadTimeout(_ query: [UInt8]) { simulateSystemReadTimeout(query) }

    func simulateOptionalReadUITest(_ action: String) {
        guard isSimulated, CommandLine.arguments.contains("-ui-testing"),
              CommandLine.arguments.contains("--optional-read-timeout") else { return }
        let legacy = CommandLine.arguments.contains("whXM3")
        switch action {
        case "begin":
            simulatesSettingReplies = false
            if legacy {
                send([0xE6, 2])
                send([0x46, 1])
            } else if CommandLine.arguments.contains("--optional-system-read-timeout") {
                send([0xF6, 1])
            } else {
                touchAssignments.invalidateRead([0xF0, 3])
                send([0xF0, 3])
            }
            acknowledgeOptionalReadUITestCommands()
            simulatesSettingReplies = true
        case "expire":
            if legacy {
                simulateLegacyDSEEReadTimeout([0xE6, 2])
                simulateLegacySoundEffectReadTimeout([0x46, 1])
            } else if CommandLine.arguments.contains("--optional-system-read-timeout") {
                simulateSystemReadTimeout([0xF6, 1])
            } else {
                simulateTouchReadTimeout([0xF0, 3])
            }
        case "rehandshake":
            simulatesSettingReplies = false
            simulateSameTransportHandshake()
            completeOptionalReadUITestHandshake(legacy: legacy)
            simulatesSettingReplies = true
        case "recover":
            if !isReady { completeOptionalReadUITestHandshake(legacy: legacy) }
            if legacy {
                simulateProtocolMessage([0xE9, 2, 0, 1])
                simulateProtocolMessage([0x49, 1, 2])
            } else {
                let capability: [UInt8] = [0xF1, 3, 2,
                    0, 0, 0x35, 1, 0x35, 1, 0, 0, 1,
                    1, 0, 0x20, 1, 0x20, 1, 0, 0, 0x20]
                for _ in 0..<2 {
                    simulateProtocolMessage(capability)
                    simulateProtocolMessage([0xF7, 1, 0])
                    acknowledgeOptionalReadUITestCommands()
                }
                simulateProtocolMessage([0xF3, 3, 2, 0, 0])
                simulateProtocolMessage([0xF7, 3, 2, 0x35, 0x20])
            }
            simulatesSettingReplies = true
        default:
            preconditionFailure("Choose an optional-read UI test action.")
        }
    }

    private func completeOptionalReadUITestHandshake(legacy: Bool) {
        let name = Array((legacy ? "WH-1000XM3" : "WF-1000XM5").utf8)
        let replies: [[UInt8]] = legacy ? [
            [0x01, 0, 2, 0x10], [0x05, 1, UInt8(name.count)] + name,
            [0x05, 3, 0x20, 0], [0x07, 0, 4, 0x62, 0xE2, 0x41, 0x42],
            [0x61, 2, 2, 3, 1, 2, 0, 20, 1, 15], [0x63, 2, 0],
            [0x67, 2, 1, 2, 0, 1, 0, 12], [0xE1, 2, 0, 0], [0xE3, 2, 0],
            [0x41, 1, 3, 0, 0, 2, 0, 3, 0], [0x43, 1, 0],
            [0x41, 2, 1], [0x43, 2, 0], [0x47, 2, 0],
        ] : [
            [0x01, 0, 3, 0, 0x30, 0x18, 0, 0], [0x05, 1, UInt8(name.count)] + name,
            [0x05, 3, 0, 1], [0x07, 0, 3, 0x6B, 1, 0xF3, 1, 0xF1, 1],
            [0x61, 0x17, 1, 0, 1, 20, 1], [0x63, 0x17, 0],
            [0x67, 0x17, 1, 1, 1, 0, 8], [0xF3, 1, 0],
        ]
        acknowledgeOptionalReadUITestCommands()
        for reply in replies {
            simulateProtocolMessage(reply)
            acknowledgeOptionalReadUITestCommands()
        }
    }

    private func acknowledgeOptionalReadUITestCommands() {
        for _ in 0..<100 {
            guard let frame = simulatedPendingFrame else { return }
            simulateProtocolData(SonyFrameCodec.encode(type: 0x01, sequence: 1 - frame.sequence, payload: []))
        }
        preconditionFailure("The optional-read UI test command queue did not drain.")
    }

    func simulateLegacyDSEEReadTimeout(_ query: [UInt8]) { legacyDSEEReadTimeouts[query]?.work?.perform() }
    func simulateLegacyOptionalReadTimeout(_ query: [UInt8]) { legacyOptionalReadTimeouts[query]?.work?.perform() }
    func simulatedLegacyOptionalReadTimeoutID(_ query: [UInt8]) -> UUID? {
        guard let timeout = legacyOptionalReadTimeouts[query], timeout.work != nil else { return nil }
        return timeout.id
    }
    func simulateSettingTimeout(_ setting: Setting) { settingTimeouts[setting]?.perform() }
    func simulatedSettingTimeoutWork(_ setting: Setting) -> DispatchWorkItem? { settingTimeouts[setting] }
    func simulateEqualizerReadTimeout() { equalizerReadTimeout?.perform() }
    func simulateLegacySoundEffectReadTimeout(_ query: [UInt8]) { legacySoundEffectReadTimeouts[query]?.work?.perform() }
    func simulateLegacySoundEffectSettingTimeout(_ kind: SonyLegacySoundEffect.Kind) { settingTimeouts[.legacySoundEffect(kind)]?.perform() }

    var simulatedLegacyOptimizerTimeoutPending: Bool { legacyOptimizerTimeout != nil }
    var simulatedConnectionModeTimeoutPending: Bool { connectionModeTimeout != nil }
    var simulatedModeReadbackCount: Int { modeReadbacks.count }
    var simulatedInventoryReadPending: Bool { inventoryRead != nil }
    var simulatedDeviceActionTimeoutPending: Bool { deviceActionTimeout != nil }
    var simulatedSourceTimeoutPending: Bool { sourceTimeout != nil }
    var simulatedBLEWaitsForConnection: Bool { bleTransport?.shouldCancelAutomaticConnection == true }
    var simulatedBLETransport: SonyBLETransport? { bleTransport }
    var simulatedPreparingBLETransport: SonyBLETransport? { preparingBLETransport }
    var simulatedRecoveryAddress: String? { transitionAddress }
    var simulatedRecoveryHash: String? { transitionHash }
    var simulatedRecoveryPeripheralID: UUID? { transitionPeripheralID }
    var simulatedSavedIdentity: SonyBLEIdentity.VerifiedDevice? { savedIdentity }
    var simulatedBLEIdentityTarget: SonyBLEIdentity.ConnectionTarget? { expectedBLEIdentity }
    private(set) var simulatedTransmittedFrames: [SonyFrame] = []
    var defersSimulatedWrites = false
    private var simulatedWriteCompletions: [() -> Void] = []
    private var simulatedMode = SonyConnectionMode.soundQuality
    private var simulatedArtworkColor: SonyDeviceColor?
    private var simulatedSourceID: UInt8 = 1
    private var simulatedDeviceConnections: [String: UInt8] = [:]
    private var simulatedMultipointEnabled = true
    private var simulatedEarTipFitResultCount = 0

    var simulatedMultipointTimeoutPending: Bool { multipointTimeoutID != nil }
    var simulatedMultipointRecoveryUsesBLE: Bool? { multipointConnection?.usesBLE }

    func simulateLegacyOptimizerTimeout() {
        guard isSimulated else { return }
        finishLegacyOptimizerTimeout()
    }

    func simulateHeadGesturePracticeTimeout() {
        guard isSimulated else { return }
        finishHeadGesturePracticeTimeout()
    }

    func simulateEarTipFitTimeout() {
        guard isSimulated else { return }
        finishEarTipFitTimeout()
    }

    func simulateMultipointTimeout() {
        guard isSimulated else { return }
        multipointTimeout?.cancel()
        multipointTimeout = nil
        multipointTimeoutID = nil
        if multipointTransition?.phase == .recovering {
            finishMultipointRecovery(String(localized: "Controls could not reconnect to check the multipoint setting."))
        } else {
            if multipointTransition?.timeout() == true { advanceMultipointTransition() }
        }
    }

    private func simulatedMultipointInventory(selected: UInt8) -> [UInt8] {
        let inquiryType = multipoint.inventoryInquiryType!
        var devices: [(String, UInt8, UInt32, String)] = [("02:00:00:00:00:01", 1, 0x2A410C, "MacBook Pro"), ("02:00:00:00:00:02", 2, 0x5A020C, "Phone")]
        if CommandLine.arguments.contains("-ui-testing") {
            devices.append(("02:00:00:00:00:03", 0, 0x2A4114, "Tablet"))
            if CommandLine.arguments.contains("--four-source-devices") {
                devices += [("02:00:00:00:00:04", 3, 0x04043C, "TV"), ("02:00:00:00:00:05", 4, 0x2A4104, "Desktop")]
            }
        }
        let entries: [UInt8] = devices.flatMap { address, id, deviceClass, name in
            let classBytes: [UInt8] = inquiryType == 0x02
                ? [UInt8((deviceClass >> 16) & 0xFF), UInt8((deviceClass >> 8) & 0xFF), UInt8(deviceClass & 0xFF)] : []
            let details: [UInt8] = [simulatedDeviceConnections[address] ?? id] + classBytes + [UInt8(name.utf8.count)]
            return Array(address.utf8) + details + Array(name.utf8)
        }
        return [0x37, inquiryType, UInt8(devices.count)] + entries + [selected]
    }

    func simulateSourceTimeout() {
        guard isSimulated else { return }
        sourceTimeout?.cancel()
        sourceTimeout = nil
        sourceTransition?.timeout()
    }

    func simulateDeviceActionTimeout() {
        guard isSimulated else { return }
        finishDeviceActionTimeout()
    }

    func completeSimulatedWrite() {
        guard isSimulated, !simulatedWriteCompletions.isEmpty else { return }
        simulatedWriteCompletions.removeFirst()()
    }

    func simulateControlLoss(deviceConnected: Bool? = nil) {
        guard isSimulated else { return }
        closeSonyLink()
        if let deviceConnected { isDeviceConnected = deviceConnected }
        linkState = .disconnected
    }

    func simulateClassicConnection(recovering: Bool = false) -> ((IOReturn, Bool) -> Void)? {
        guard isSimulated, let connection = beginClassicConnection(recovering: recovering) else { return nil }
        return connection.complete
    }

    func simulateSonyLink(to device: any SonyBluetoothDevice) {
        guard isSimulated else { return }
        self.device = device
        isDeviceConnected = device.isClassicConnected()
        openSonyLink()
    }

    func simulateSelectedDevice(_ device: any SonyBluetoothDevice) {
        guard isSimulated else { return }
        self.device = device
        isDeviceConnected = device.isClassicConnected()
        if let name = device.name { deviceName = name }
        if let address = device.addressString { self.address = Self.normalizedAddress(address) }
    }

    func simulateInventoryRefresh(_ devices: [any SonyBluetoothDevice], shouldOpenLink: Bool) {
        guard isSimulated else { return }
        isBluetoothInitialized = true
        pairedDeviceInventory = devices
        if stage == .idle, lastErrorMessage == nil { linkState = .searching }
        refresh(shouldOpenLink: shouldOpenLink)
    }

    func simulatePairedBluetoothLE(automatically: Bool) -> Bool {
        guard isSimulated, let device else { return false }
        return openPairedBluetoothLE(for: device, automatically: automatically)
    }

    func simulateBluetoothLEReady(identifier: UUID, name: String?) {
        guard isSimulated else { return }
        bleTransport?.onReady?(identifier, name)
    }

    func simulateRetryDeadlineReached() {
        guard isSimulated else { return }
        nextRetryDate = .distantPast
        updateRetryCountdown()
    }

    func simulateHandshakeTimeout() { handshakeTimeoutWorkItem?.perform() }

    func simulateSameTransportHandshake() {
        guard isSimulated else { return }
        beginHandshake(reusingConnection: true)
    }

    var simulatedClassicWritesPending: Bool { !classicWrites.isEmpty }

    func simulateClassicTransport(_ channel: any RFCOMMChannel) {
        guard isSimulated else { return }
        self.channel = channel
        channelIO = RFCOMMChannelIO(channel: channel)
    }

    func simulateClassicWriteTimeout() {
        guard isSimulated else { return }
        classicWrites.values.first(where: { $0.session == controlSession })?.timeout.perform()
    }

    func simulateConnectionModeTimeout() {
        guard isSimulated else { return }
        connectionModeTimeout?.cancel()
        connectionModeTimeout = nil
        finishConnectionModeTimeout()
    }

    func simulateAutomaticRefresh(deviceConnected: Bool? = nil) {
        guard isSimulated else { return }
        if let deviceConnected, isDeviceConnected != deviceConnected { isDeviceConnected = deviceConnected }
        poll()
    }

    @discardableResult
    func simulateBLEReconnectWait(automatic: Bool, priorBluetoothLE: Bool, classicConnected: Bool, retryAttempt: Int = 0) -> Bool {
        guard isSimulated else { return false }
        lastReadyTransportWasBluetoothLE = priorBluetoothLE
        isDeviceConnected = classicConnected
        self.retryAttempt = retryAttempt
        return openBluetoothLE(target: .verified(hash: "ABCDEF12", peripheralIdentifier: nil), model: deviceModel, automatically: automatic)
    }

    func simulateBLEDisconnect(_ message: String?, error: Error? = nil) {
        guard isSimulated else { return }
        if let error { bleTransport?.simulateFailure(error) }
        else if let message { bleTransport?.simulateFailure(message) }
        else { bleTransport?.onDisconnect?(nil) }
    }

    func simulateBluetoothInitialization() {
        guard isSimulated else { return }
        finishBluetoothInitialization(authorization: .allowedAlways)
    }

    func simulateScheduledRetry() {
        guard isSimulated else { return }
        retryWorkItem = DispatchWorkItem {}
        nextRetryDate = Date().addingTimeInterval(1)
        retrySecondsRemaining = 1
    }

    func simulateRecoveryFailure() {
        guard isSimulated else { return }
        finishConnectionRecoveryFailure()
    }

    func simulatedCommonConnectionRetry() -> (() -> Void)? {
        guard isSimulated, commonConnectionRecoveryAddress != nil, let retryWorkItem else { return nil }
        return { retryWorkItem.perform() }
    }

    func simulateClassicRecovery() {
        guard isSimulated else { return }
        recoverClassicConnection()
    }

    func simulateDeviceConnection(named name: String?, controlBusy: Bool = false, peripheralIdentifier: UUID? = nil,
                                  supportsEarpieceSelection: Bool = false, simulatedAddress: String? = nil,
                                  galleryModel: SonyDeviceModel? = nil, galleryColor: UInt8? = nil,
                                  simulatedTable2Functions: Set<UInt8>? = nil) {
        guard isSimulated else { return }
        let nextAddress = simulatedAddress ?? pinnedAddress ?? "02:53:4F:4E:59:01"
        guard acceptsDeviceAddress(nextAddress) else { return }
        simulatedArtworkColor = nil
        closeSonyLink()
        deviceName = name ?? String(localized: "Sony headphones")
        address = name == nil ? pinnedAddress ?? "" : Self.normalizedAddress(nextAddress)
        isDeviceConnected = name != nil
        linkState = name == nil ? .disconnected : controlBusy ? .controlBusy : .ready
        guard isReady else { return }
        let includesBassBoost = CommandLine.arguments.contains("--bass-boost")
        let includesCallVibration = CommandLine.arguments.contains("--call-vibration")
        defer {
            if let inquiry = equalizer.bassBoost.inquiryType {
                equalizer.bassBoost.update([0x51, inquiry, 0xF8, 12])
                equalizer.bassBoost.update([0x53, inquiry, 0])
                equalizer.bassBoost.update([0x57, inquiry, 0])
            }
        }
        noiseControlMode = .ambient
        ambientLevel = 12
        if deviceModel.isEarbuds {
            let charging: UInt8 = CommandLine.arguments.contains("--charging-in-case") ? 1 : 0
            batteries.update([0x23, 0x09, 78, charging, 82, charging, 20, 20])
            batteries.update([0x23, 0x0A, 64, 0, 20])
            updateChargingCasePresence()
        } else {
            batteries.update([0x23, 0x00, 78, 0])
        }
        firmwareVersion = "2.5.1"
        protocolVersion = 0x03003018
        protocolInformation = SonyProtocolInfo(payload: [0x01, 0, 0x03, 0, 0x30, 0x18, 0, 0])
        if let galleryModel {
            let name = Array(galleryModel.name.utf8)
            deviceInformation.update([0x05, 0x01, UInt8(name.count)] + name)
            if let galleryColor { deviceInformation.update([0x05, 0x03, 0, galleryColor]) }
            firmwareVersion = nil
        } else {
            deviceInformation.update([0x05, 0x03, 0, 0x01])
        }
        fixedAlertsEnabled = true
        bluetoothLEHash = "ABCDEF12"
        controlPeripheralID = peripheralIdentifier
        simulatedMode = .soundQuality
        controlChannelID = 9
        lastSyncDate = Date()
        stage = .ready
        let modernNoiseSettings = galleryModel == nil && CommandLine.arguments.contains("-ui-testing")
            && CommandLine.arguments.contains("--modern-noise-settings")
        let noiseInquiry: UInt8 = modernNoiseSettings ? 0x18 : galleryModel == nil ? 0x19 : 0x17
        asmType = noiseInquiry
        noiseControl = SonyNoiseControl(inquiryType: noiseInquiry)
        for payload: [UInt8] in [
            [0x61, noiseInquiry, 2, 0, 1, 20, 1, 1, 1, 20, 1], [0x63, noiseInquiry, 0],
            [0x67, noiseInquiry, 1, 1, 1, 0, 12] + (noiseInquiry == 0x19 ? [0, 0] : []),
        ] { noiseControl?.update(payload) }
        noiseControlDisplayState = noiseControl?.state
        if modernNoiseSettings {
            noiseToggle = SonyNoiseToggle()
            for payload: [UInt8] in [[0x61, 0x30, 2], [0x63, 0x30, 0], [0x67, 0x30, 1]] { noiseToggle?.update(payload) }
            noiseTest = SonyNoiseTest()
            noiseTestMayBeActive = CommandLine.arguments.contains("--modern-noise-test-active")
            noiseTest?.update([0x63, 0x40, noiseTestMayBeActive ? 0 : 1])
        }
        if let galleryModel, [.wfXM4, .wfXM3, .whXM4, .whXM3].contains(galleryModel) {
            noiseControl = nil
            noiseControlDisplayState = nil
            protocolInformation = SonyProtocolInfo(payload: [0x01, 0, 1, 0])
            protocolVersion = protocolInformation?.version
            supportsTable2 = false
            supportedFunctions = []
            supportedFunctions2 = []
            var functions: [UInt8] = [0x51, 0x62, 0xE2] + (galleryModel.isEarbuds ? [0x15, 0x18] : [0x11, 0x81])
                + (includesBassBoost ? [0x52] : [])
                + (galleryModel == .whXM3 ? [0x41, 0x42] : [])
                + (CommandLine.arguments.contains("--legacy-wearing") ? [0xF3] : [])
                + (CommandLine.arguments.contains("--legacy-power") ? [0xF4] : [])
                + (CommandLine.arguments.contains("--legacy-assignments") ? [0xF6] : [])
                + (CommandLine.arguments.contains("--legacy-connection-quality") ? [0xE1] : [])
            if includesCallVibration { functions.append(0xF1) }
            var controls = SonyLegacyControls(supportPayload: [0x07, 0, UInt8(functions.count)] + functions)!
            let dsee: UInt8 = [.wfXM3, .whXM3].contains(galleryModel) ? 0 : 2
            for payload: [UInt8] in [
                [0x61, 0x02, 0, 2, 1, 2, 0, 20, 1, 20], [0x63, 0x02, 0],
                [0x67, 0x02, 1, 0, 0, 1, 0, 12],
                [0xE1, 0x02, dsee, 0], [0xE3, 0x02, 0], [0xE7, 0x02, 0, 1],
                [0x11, 0, 78, 0], [0x11, 1, 78, 0, 82, 0], [0x11, 2, 64, 0],
            ] { controls.update(payload) }
            if CommandLine.arguments.contains("--legacy-connection-quality") {
                protocolInformation = SonyProtocolInfo(payload: [0x01, 0, 0x40, 0])
                protocolVersion = protocolInformation?.version
                for payload: [UInt8] in [[0xE1, 1, 0], [0xE3, 1, 0], [0xE7, 1, 0, 0]] { controls.update(payload) }
            }
            if CommandLine.arguments.contains("--legacy-wearing") {
                for payload: [UInt8] in [[0xF1, 0x03, 0], [0xF3, 0x03, 0], [0xF7, 0x03, 0, 0]] {
                    controls.update(payload)
                }
            }
            if CommandLine.arguments.contains("--legacy-power") {
                for payload: [UInt8] in [[0xF1, 0x04, 6, 0x10, 0x11, 0, 1, 2, 3], [0xF3, 0x04, 0], [0xF7, 0x04, 1, 0x10, 0]] {
                    controls.update(payload)
                }
            }
            if CommandLine.arguments.contains("--legacy-assignments") {
                touchAssignments = SonyTouchAssignments(supportedFunctions: controls.supportedFunctions, generation: .v1)
                let capability: [UInt8] = galleryModel.isEarbuds ? [
                    0xF1, 0x06, 2,
                    0, 0, 0, 3, 0, 2, 0, 1, 0x10, 0x10, 0x10, 2, 0, 0x11, 1, 0x12, 0xFF, 1, 0, 0,
                    1, 0, 0x20, 3, 0x20, 3, 0, 0x20, 1, 0x21, 2, 0x22, 0x31, 2, 0, 0x32, 0x10, 0x36, 0xFF, 1, 0, 0,
                ] : [0xF1, 0x06, 1, 2, 1, 0, 3, 0, 2, 0, 1, 0x10, 2, 0x31, 2, 0, 0x32, 0x10, 0x36, 0xFF, 1, 0, 0]
                touchAssignments.update(capability)
                let selected: [UInt8] = galleryModel.isEarbuds ? [0, 0x20] : [0]
                touchAssignments.update([0xF3, 0x06, UInt8(selected.count)] + Array(repeating: 0, count: selected.count))
                touchAssignments.update([0xF7, 0x06, UInt8(selected.count)] + selected)
            }
            legacyControls = controls
            if includesCallVibration {
                systemFeatures = SonySystemFeatures(legacyGeneralSettings: controls.supportedFunctions)
                for payload: [UInt8] in [[0xF1, 1, 0], [0xF3, 1, 0], [0xF7, 1, 0, 0]] { systemFeatures.update(payload) }
            }
            legacyOptimizer = SonyLegacyOptimizer(supportedFunctions: controls.supportedFunctions)
            legacyIndicators = SonyLegacyIndicators(supportedFunctions: controls.supportedFunctions)
            legacySurround = SonyLegacySoundEffect(kind: .surround, supportedFunctions: controls.supportedFunctions)
            legacySoundPosition = SonyLegacySoundEffect(kind: .soundPosition, supportedFunctions: controls.supportedFunctions)
            if galleryModel == .whXM3 {
                for payload: [UInt8] in [[0x41, 1, 5, 0, 0, 1, 0, 2, 0, 3, 0, 4, 0], [0x43, 1, 0], [0x47, 1, 0]] {
                    legacySurround.update(payload)
                }
                for payload: [UInt8] in [[0x41, 2, 1], [0x43, 2, 0], [0x47, 2, 0]] {
                    legacySoundPosition.update(payload)
                }
            }
            batteries = controls.batteries
            equalizer = SonyEqualizer(supportedFunctions: controls.supportedFunctions, generation: .v1)
            let presets: [UInt8] = [0, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0xA0]
            equalizer.update([0x51, 1, 6, 21, UInt8(presets.count)] + presets.flatMap { [$0, 0] })
            let bands: [UInt8] = SonyEqualizerBand.legacy.flatMap {
                [$0.informationType, UInt8($0.value >> 8), UInt8($0.value & 0xFF)]
            }
            equalizer.update([0x5B, 1, 6] + bands)
            equalizer.update([0x53, 1, 0])
            equalizer.update([0x57, 1, 0x16, 0])
            customEqualizer = equalizer.flatSettings!
            asmType = 0x02
            availableNoiseModes = controls.noiseCapability!.modes
            bluetoothLEHash = nil
            return
        }
        supportedFunctions = [0x11, 0x12, 0x14, 0x23, 0x25, 0x40, 0x44, 0x90, 0xA1, 0xD1, 0xD2, 0xE2, 0xE7, 0xF1, 0xF3, 0xFF, 0xFC]
        supportedFunctions.insert(0x50)
        if includesBassBoost { supportedFunctions.insert(0x51) }
        if CommandLine.arguments.contains("--adaptive-volume") { supportedFunctions.insert(SonySystemFeature.adaptiveVolume.function) }
        if includesCallVibration { supportedFunctions.insert(SonySystemFeature.incomingCallVibration.function) }
        let needsLRBalanceSetup = CommandLine.arguments.contains("--lr-balance-needs-setup")
        if needsLRBalanceSetup || CommandLine.arguments.contains("--lr-balance-saved") {
            supportedFunctions.insert(SonyLRBalanceCorrection.function)
        }
        supportedFunctions.insert(modernNoiseSettings ? 0x6C : galleryModel == nil ? 0x6D : 0x6B)
        if modernNoiseSettings { supportedFunctions.insert(0x69) }
        supportedFunctions.formUnion(deviceModel.isEarbuds ? [0x29, 0x2A] : [0x20])
        if let galleryModel {
            if ![.wfXM5, .wfXM6, .whXM6, .wh1000XX].contains(galleryModel) { supportedFunctions.remove(0xFF) }
            if !galleryModel.isEarbuds { supportedFunctions.remove(0xF3) }
            if galleryModel == .whCH720N { supportedFunctions.subtract([0xF1, 0xFC, 0xD1, 0x25]); supportedFunctions.insert(0x24) }
            if galleryModel == .whULT900N { supportedFunctions.remove(0xFC) }
            if galleryModel == .whXM5 { supportedFunctions.remove(0xD1) }
            if galleryModel == .wfXM6 { supportedFunctions.remove(0xD2) }
            if [.whULT900N, .wh1000XX].contains(galleryModel) { supportedFunctions.remove(0x50) }
            if galleryModel == .whULT900N { supportedFunctions.insert(0x53) }
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--modern-optimizer"),
           let variant = CommandLine.arguments.dropFirst(flag + 1).first,
           let function = ["combined": UInt8(0x80), "personal": 0x81, "barometric": 0x82][variant] {
            supportedFunctions.insert(function)
        }
        equalizer = SonyEqualizer(supportedFunctions: supportedFunctions)
        if equalizer.lrBalanceCorrection.isSupported {
            equalizer.lrBalanceCorrection.update([0x51, 0x51, 7, 0, 32])
            equalizer.lrBalanceCorrection.update([0x53, 0x50, 0])
            equalizer.lrBalanceCorrection.update([0x53, 0x51, 0])
            equalizer.lrBalanceCorrection.update([0x57, 0x50, needsLRBalanceSetup ? 2 : 1])
        }
        legacyOptimizer = SonyLegacyOptimizer(supportedFunctions: supportedFunctions, generation: .v2)
        let tenBandEqualizer = galleryModel.map { [.wfXM6, .whXM6].contains($0) }
            ?? CommandLine.arguments.contains("--ten-band-equalizer")
        if tenBandEqualizer, galleryModel == nil { deviceName = SonyDeviceModel.wfXM6.name }
        let presets: [UInt8] = tenBandEqualizer
            ? [0x00, 0x30, 0x31, 0x32, 0x33, 0xA0, 0xA1, 0xA2]
            : [0x00, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0xA0]
        equalizer.update([0x51, 0x00, tenBandEqualizer ? 10 : 6, tenBandEqualizer ? 13 : 21, UInt8(presets.count)]
                         + presets.flatMap { [$0, 0] })
        let frequencies = tenBandEqualizer
            ? [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
            : [400, 1000, 2500, 6300, 16000]
        let bands: [UInt8] = (tenBandEqualizer ? [] : [0x10, 0, 1])
            + frequencies.flatMap { [UInt8(1), UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        if equalizer.supportsULT {
            equalizer.update([0x51, 3, 6, 21, 4, UInt8(presets.count)] + presets.flatMap { [$0, 0] })
            equalizer.update([0x5B, 3, UInt8(bands.count / 3)] + bands)
            equalizer.update([0x53, 3, 0])
            equalizer.update([0x57, 3, 0x16, 1, 6] + Array(repeating: 10, count: 6))
        } else {
            equalizer.update([0x5B, 0x00, UInt8(bands.count / 3)] + bands)
            equalizer.update([0x53, 0x00, 0])
            equalizer.update(tenBandEqualizer ? [0x57, 0, 0x30, 10] + Array(repeating: 6, count: 10) : [0x57, 0, 0x16, 0])
        }
        if galleryModel == nil, CommandLine.arguments.contains("--wide-equalizer") || CommandLine.arguments.contains("--wrapped-equalizer") {
            let frequencies = CommandLine.arguments.contains("--wrapped-equalizer") ? (0..<32).map { 25 + $0 * 100 }
                : [25, 40, 63, 100, 160, 250, 400, 630, 1_000, 1_600, 2_500, 4_000, 6_300, 10_000, 16_000, 20_000]
            let count = UInt8(frequencies.count)
            equalizer.update([0x51, 0, count, 12, 2, 0, 0, 0xA0, 0])
            equalizer.update([0x5B, 0, count] + frequencies.flatMap { [UInt8(1), UInt8($0 >> 8), UInt8($0 & 0xFF)] })
            equalizer.update([0x57, 0, 0xA0, count] + Array(repeating: 5, count: frequencies.count))
        }
        customEqualizer = equalizer.flatSettings ?? .flat
        if deviceModel == .wfXM5 || galleryModel == .wfXM6 { supportedFunctions.insert(0xF6) }
        if supportsEarpieceSelection { supportedFunctions.insert(0xF7) }
        earTipFit = SonyEarTipFit(supportedFunctions: supportedFunctions)
        headGesturePractice = SonyHeadGesturePractice(supportedFunctions: supportedFunctions)
        audioFeatures = SonyAudioFeatures(supportedFunctions: supportedFunctions)
        playback = SonyPlayback(supportedFunctions: supportedFunctions)
        playback.update([0xA1, 0x01, 31, 16])
        playback.update([0xA3, 0x01, 0x00, 0x02, CommandLine.arguments.contains("--call-active") ? 1 : 0])
        playback.update([0xA7, 0x20, 12])
        playback.update([0xA7, 0x21, 7])
        playback.update([0xA7, 0x01, 1, 0, 1, 0, 1, 0, 1, 0])
        let unknownConnections = CommandLine.arguments.contains("--unknown-bud-connections")
        let leftConnection: UInt8 = unknownConnections ? 0xFF : CommandLine.arguments.contains("--left-disconnected") ? 0 : 1
        let rightConnection: UInt8 = unknownConnections ? 0xFF : CommandLine.arguments.contains("--right-disconnected") ? 0 : 1
        for payload: [UInt8] in [
            [0x13, 0x01, leftConnection, rightConnection],
            [0x13, 0x02, 0x02], [0xE1, 0x01, 0x02], [0xE3, 0x01, 0x00], [0xE7, 0x01, 0x01],
            [0xE1, 0x05, 0x03, 0x00, 0x01, 0x02, 0x01, 0x00],
            [0xE3, 0x05, 0x00, 0x00], [0xE7, 0x05, 0x00],
        ] {
            audioFeatures.update(payload)
        }
        if let galleryModel {
            let dsee: UInt8 = galleryModel == .wh1000XX ? 3 : [.whCH720N, .whULT900N].contains(galleryModel) ? 1 : 2
            audioFeatures.update([0xE1, 0x01, dsee])
            if ![.wfXM5, .wfXM6, .whXM6, .wh1000XX].contains(galleryModel) {
                audioFeatures.update([0xE1, 0x05, 2, 0, 1, 0])
            }
        }
        if CommandLine.arguments.contains("--voice-assistant") || CommandLine.arguments.contains("--voice-assistant-invisible") {
            supportedFunctions.insert(0xF5)
        }
        if CommandLine.arguments.contains("--assistant-selection") || CommandLine.arguments.contains("--assistant-selection-unknown") {
            supportedFunctions.insert(0xF4)
        }
        let supportsCallSettings = CommandLine.arguments.contains("--call-settings")
        if supportsCallSettings { supportedFunctions.insert(SonyCallSettings.function) }
        systemFeatures = SonySystemFeatures(supportedFunctions: supportedFunctions)
        for feature in SonySystemFeature.allCases {
            let suffix: [UInt8] = feature == .speakToChat ? [0x01] : []
            systemFeatures.update([0xF3, feature.rawValue, 0x00] + suffix)
            systemFeatures.update([0xF7, feature.rawValue, feature == .pauseOnRemoval ? 0x00 : 0x01] + suffix)
        }
        if CommandLine.arguments.contains("--voice-assistant-invisible") { systemFeatures.update([0xF5, 0x05, 2]) }
        if supportedFunctions.contains(0xF4) {
            systemFeatures.update([0xF1, 0x04, 0x03, 4, 0x30, 0x31, 0x32, 0x33])
            systemFeatures.update([0xF3, 0x04, 0])
            systemFeatures.update([0xF7, 0x04, CommandLine.arguments.contains("--assistant-selection-unknown") ? 0xFE : 0x30])
        }
        if supportsCallSettings {
            systemFeatures.update([0xF1, 8, 2, 2])
            systemFeatures.update([0xF3, 8, 0, 0, 1, 1])
            systemFeatures.update([0xF7, 8, 0, 0, 0])
        }
        systemFeatures.update([0xFB, 0x0C, 0x00, 0x01])
        for payload: [UInt8] in [[0x21, 0x05, 2, 0x10, 0x11], [0x23, 0x05, 0], [0x27, 0x05, 0x10, 0]] {
            systemFeatures.update(payload)
        }
        if galleryModel == .whCH720N {
            for payload: [UInt8] in [[0x21, 0x04, 2, 0, 0x11], [0x23, 0x04, 0], [0x27, 0x04, 0, 0]] {
                systemFeatures.update(payload)
            }
        }
        let sidetoneTitle = Array("SIDETONE_SETTING".utf8)
        let sidetoneSummary = Array("SIDETONE_SETTING_SUMMARY".utf8)
        systemFeatures.update([0xD1, 0xD1, 0, 1, UInt8(sidetoneTitle.count)] + sidetoneTitle + [UInt8(sidetoneSummary.count)] + sidetoneSummary)
        systemFeatures.update([0xD3, 0xD1, 0])
        systemFeatures.update([0xD7, 0xD1, 0, 1])
        let multipointTitle = Array("MULTIPOINT_SETTING".utf8)
        systemFeatures.update([0xD1, 0xD2, 0, 1, UInt8(multipointTitle.count)] + multipointTitle + [0])
        systemFeatures.update([0xD3, 0xD2, 0])
        systemFeatures.update([0xD7, 0xD2, 0, 0])
        simulatedMultipointEnabled = true
        touchAssignments = SonyTouchAssignments(supportedFunctions: supportedFunctions)
        touchAssignments.update([0xF1, 0x03, 0x02,
            0x00, 0x00, 0x35, 0x03,
            0x35, 0x02, 0x00, 0x00, 0x01, 0x10, 0x10,
            0x20, 0x04, 0x00, 0x00, 0x20, 0x01, 0x21, 0x02, 0x22, 0x10, 0x30,
            0x43, 0x02, 0x00, 0x00, 0x01, 0x10, 0x10,
            0x01, 0x00, 0x20, 0x02,
            0x35, 0x02, 0x00, 0x00, 0x01, 0x10, 0x10,
            0x20, 0x04, 0x00, 0x00, 0x20, 0x01, 0x21, 0x02, 0x22, 0x10, 0x30,
        ])
        touchAssignments.update([0xF3, 0x03, 0x02, 0x00, 0x00])
        touchAssignments.update([0xF7, 0x03, 0x02, 0x35, 0x20])
        if CommandLine.arguments.contains("--touch-customization") {
            touchAssignments.update([0xF1, 0x03, 0x02,
                0x00, 0x00, 0x35, 0x02,
                0x35, 0x01, 0x01, 0x10, 0x10, 0x00, 0x02, 0x04, 0x01, 0x02, 0x03, 0x04,
                0x20, 0x04, 0x00, 0x00, 0x20, 0x01, 0x21, 0x02, 0x22, 0x10, 0x30,
                0x01, 0x00, 0x20, 0x02,
                0x35, 0x01, 0x01, 0x10, 0x10, 0x00, 0x02, 0x04, 0x01, 0x02, 0x03, 0x04,
                0x20, 0x04, 0x00, 0x00, 0x20, 0x01, 0x21, 0x02, 0x22, 0x10, 0x30,
            ])
            touchAssignments.update([0xFB, 0x03, 0x01, 0x35, 0x01, 0x00, 0x02])
        }
        supportedFunctions2 = simulatedTable2Functions ?? [0x31, 0x32, 0x42, 0x53]
        if CommandLine.arguments.contains("--wearing-position") { supportedFunctions2.insert(0xFF) }
        if CommandLine.arguments.contains("--adaptive-volume-limited") { supportedFunctions2.insert(SonyAdaptiveVolumeWithLimitation.function) }
        if CommandLine.arguments.contains("--microphone-operation") { supportedFunctions2.insert(SonyMicrophoneOperation.capability) }
        table2CapabilitiesSession = controlSession
        if galleryModel == .whCH720N || galleryModel == .wh1000XX { supportedFunctions2.remove(0x53) }
        supportsTable2 = true
        if galleryModel.map({ [.wfXM6, .wh1000XX].contains($0) }) ?? CommandLine.arguments.contains("--power-settings") {
            if galleryModel == nil {
                deviceName = "Power settings test device"
                supportedFunctions.formUnion([0x26, 0x2D])
                supportedFunctions2.formUnion([0x20, 0x21])
            }
            if galleryModel != .wh1000XX { supportedFunctions.insert(0x2B) }
            supportedFunctions2.insert(0x22)
            powerFeatures = SonyPowerFeatures(supportedFunctions: supportedFunctions, supportedFunctions2: supportedFunctions2)
            for payload: [UInt8] in [[0x21, 1, 85], [0x23, 1, 0, 1], [0x27, 1, 0]] {
                powerFeatures.update(payload, frameType: 0x0E)
            }
            for payload: [UInt8] in [[0x21, 0x0B, 20, 1, 0xE2, 0], [0x27, 0x0B, 0, 0]] {
                powerFeatures.update(payload, frameType: 0x0C)
            }
            if galleryModel == nil {
                for payload: [UInt8] in [[0x23, 0x06, 0], [0x27, 0x06, 1], [0x23, 0x0D, 0], [0x27, 0x0D, 1]] {
                    powerFeatures.update(payload, frameType: 0x0C)
                }
                for payload: [UInt8] in [[0x21, 0, 0], [0x23, 0, 0], [0x27, 0, 1]] {
                    powerFeatures.update(payload, frameType: 0x0E)
                }
            }
        }
        simulatedSourceID = 1
        simulatedDeviceConnections = [:]
        multipoint = SonyMultipoint(supportedFunctions: supportedFunctions2)
        linkAutoSwitch = SonyLinkAutoSwitch(supportedFunctions2: supportedFunctions2)
        microphoneOperation = SonyMicrophoneOperation(supportedFunctions2: supportedFunctions2)
        wearingPosition = SonyWearingPosition(supportedFunctions2: supportedFunctions2)
        if wearingPosition.isSupported {
            wearingPosition.update([0xF1, 7, 0, 5])
            wearingPosition.update([0xF3, 8, 0])
        }
        adaptiveVolumeWithLimitation = SonyAdaptiveVolumeWithLimitation(supportedFunctions2: supportedFunctions2)
        if adaptiveVolumeWithLimitation.isSupported {
            adaptiveVolumeWithLimitation.update([0xF3, 0x04, 0])
            adaptiveVolumeWithLimitation.update([0xF7, 0x04, 1, 1, 0])
        }
        if microphoneOperation.isSupported {
            microphoneOperation.update([0xF1, 0x0B, deviceModel.isEarbuds ? 0 : 1])
            microphoneOperation.update([0xF3, 0x0B, 0])
            microphoneOperation.update([0xF7, 0x0B, 1, 1])
        }
        let maximumConnections: UInt8 = CommandLine.arguments.contains("-ui-testing") && CommandLine.arguments.contains("--four-source-devices") ? 4 : 2
        if let inquiryType = multipoint.inventoryInquiryType {
            multipoint.update([0x31, inquiryType, 8, maximumConnections, 0])
            multipoint.update([0x33, inquiryType, 0, 0])
            multipoint.update(simulatedMultipointInventory(selected: 1))
        }
        multipoint.update([0x37, 0x01, 1])
        soundPressure = SonySoundPressure(supportedFunctions: supportedFunctions2)
        volumeProtection = SonyVolumeProtection(supportedFunctions: supportedFunctions2)
        usbProtection = SonyUSBProtection(supportedFunctions: supportedFunctions2)
        wearingStatus = SonyWearingStatus(supportedFunctions: supportedFunctions2)
        if let inquiryType = soundPressure.inquiryType {
            soundPressure.update([0x51, inquiryType, 1, 0, 0, 0, 0, 5, 16])
            soundPressure.update([0x57, inquiryType, 0])
        }
        voiceGuidance = SonyVoiceGuidance(supportedFunctions: supportedFunctions2)
        for payload: [UInt8] in [
            [0x41, 0x01, 0, 0, 0, 0, 1, 2, 1, 0x10],
            [0x43, 0x01, 0, 0], [0x47, 0x01, 0, 1],
            [0x47, 0x20, 0],
        ] {
            voiceGuidance.update(payload)
        }
    }

    func simulateGalleryDevice(model: SonyDeviceModel, color: UInt8? = nil, noiseMode: NoiseControlMode = .ambient,
                               visualFinish: String? = nil) {
        guard isSimulated else { return }
        precondition(model != .unknown && noiseMode != .wind)
        simulateDeviceConnection(named: model.name, galleryModel: model, galleryColor: color)
        if let visualFinish {
            precondition(color == nil, "A visual finish must not fabricate a reported color.")
            guard let color = model.galleryArtworkColor(for: visualFinish) else {
                preconditionFailure("Choose an official finish for this gallery model.")
            }
            simulatedArtworkColor = color
        }
        noiseControlMode = noiseMode
        if let payload = legacyControls?.noiseControlPayload(mode: noiseMode, ambientLevel: ambientLevel, focusOnVoice: false) {
            legacyControls?.update([0x69, payload[1], payload[2] == 0 ? 0 : 1] + payload.dropFirst(3))
        }
        if CommandLine.arguments.contains("--gallery-control-timeout") { fail(String(localized: "The headphones did not respond.")) }
        if model == .wfXM5, CommandLine.arguments.contains("--finder-worn") || CommandLine.arguments.contains("--finder-no-wear-sensor") {
            firmwareVersion = "6.1.0"
            if CommandLine.arguments.contains("--finder-worn") {
                wearingStatus = SonyWearingStatus(supportedFunctions: [0xF0])
            }
        }
    }

    func simulateProtocolData(_ data: Data, beginConnection: Bool = false, expectedBLEHash: String? = nil,
                              pairedPeripheralID: UUID? = nil, connectedPeripheralID: UUID? = nil, session: UInt64? = nil) {
        guard isSimulated, session == nil || session == controlSession else { return }
        if beginConnection {
            closeSonyLink()
            expectedBLEIdentity = expectedBLEHash.map { .verified(hash: $0, peripheralIdentifier: nil) }
                ?? pairedPeripheralID.map { .paired(peripheralIdentifier: $0) }
            controlPeripheralID = connectedPeripheralID
            usesBluetoothLE = expectedBLEIdentity != nil
            beginHandshake()
        }
        receive(data)
    }

    func simulateProtocolMessage(_ payload: [UInt8], type: UInt8 = 0x0C, beginConnection: Bool = false,
                                 expectedBLEHash: String? = nil, pairedPeripheralID: UUID? = nil,
                                 connectedPeripheralID: UUID? = nil, session: UInt64? = nil) {
        let sequence: UInt8 = beginConnection ? 0 : lastReceivedSequence.map { 1 - $0 } ?? 0
        simulateProtocolData(SonyFrameCodec.encode(type: type, sequence: sequence, payload: payload),
                             beginConnection: beginConnection, expectedBLEHash: expectedBLEHash,
                             pairedPeripheralID: pairedPeripheralID, connectedPeripheralID: connectedPeripheralID, session: session)
    }
    #endif

    func start(authorization: @escaping @Sendable () -> CBManagerAuthorization = { CBManager.authorization },
               initializeBluetooth: @escaping @Sendable () -> Void = { _ = IOBluetoothDevice.pairedDevices() }) {
        guard !displayOnly, !isSystemSleeping, !isSimulated, refreshTimer == nil, !isInitializingBluetooth else { return }
        isInitializingBluetooth = true
        bluetoothAuthorization = authorization()
        linkState = .searching
        Self.logger.info("Initializing Bluetooth coordinator")
        let identifier = UUID()
        bluetoothInitializationID = identifier
        Self.initializeBluetooth(authorization: authorization, initialize: initializeBluetooth) { [weak self] authorization in
            guard let self, self.bluetoothInitializationID == identifier else { return }
            self.bluetoothInitializationID = nil
            self.finishBluetoothInitialization(authorization: authorization)
        }
    }

    static func initializeBluetooth(authorization: @escaping @Sendable () -> CBManagerAuthorization,
                                    initialize: @escaping @Sendable () -> Void,
                                    completion: @escaping @MainActor @Sendable (CBManagerAuthorization) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            initialize()
            Task { @MainActor in completion(authorization()) }
        }
    }

    func stop() {
        bluetoothInitializationID = nil
        isInitializingBluetooth = false
        isBluetoothInitialized = false
        refreshAfterBluetoothInitialization = false
        refreshTimer?.invalidate()
        refreshTimer = nil
        systemWillSleep()
    }

    func reportBluetoothAuthorization(_ authorization: CBManagerAuthorization) {
        bluetoothAuthorization = authorization
        if authorization != .allowedAlways, authorization != .notDetermined {
            linkState = .failed(String(localized: "Bluetooth access is not allowed."))
            lastErrorMessage = String(localized: "Bluetooth access is not allowed.")
        } else if displayOnly {
            linkState = authorization == .notDetermined ? .searching : .disconnected
            lastErrorMessage = nil
        }
    }

    private func finishBluetoothInitialization(authorization: CBManagerAuthorization) {
        isInitializingBluetooth = false
        let manuallyRequested = refreshAfterBluetoothInitialization
        refreshAfterBluetoothInitialization = false
        reportBluetoothAuthorization(authorization)
        guard bluetoothAuthorization == .allowedAlways else { return }
        isBluetoothInitialized = true
        Self.logger.info("Bluetooth coordinator initialized")
        if manuallyRequested { refresh() }
        else { refresh(shouldOpenLink: reconnectAutomatically) }
        guard !isSimulated else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    func setReconnectAutomatically(_ enabled: Bool) {
        reconnectAutomatically = enabled
        guard !isSystemSleeping, isBluetoothInitialized, connectionTransition?.isFinished != false,
              multipointTransition?.isFinished != false, recoveryUsesBLE == nil else { return }
        if enabled {
            cancelScheduledRetry(resetAttempts: true)
            refresh(shouldOpenLink: true)
            requestCurrentSettings()
        } else {
            #if DEBUG
            if bleTransport?.shouldCancelAutomaticConnection == true {
                closeSonyLink()
                linkState = .disconnected
            }
            #endif
            retryWorkItem?.cancel()
            retryWorkItem = nil
            nextRetryDate = nil
            retrySecondsRemaining = nil
        }
    }

    func refresh() {
        guard !isSystemSleeping, !isTerminating, connectionTransition?.isFinished != false, multipointTransition?.isFinished != false,
              recoveryUsesBLE == nil || commonConnectionRecoveryAddress != nil else { return }
        clearCommonConnectionRecovery()
        if reconnectExpiredControlReads() { return }
        cancelScheduledRetry(resetAttempts: true)
        refresh(shouldOpenLink: true, automatically: false)
        requestCurrentSettings()
    }

    private func reconnectExpiredControlReads(requiringExpiredRead: Bool = true) -> Bool {
        guard !isSystemSleeping, !isTerminating, connectionTransition?.isFinished != false, multipointTransition?.isFinished != false,
              recoveryUsesBLE == nil, isReady, !requiringExpiredRead || hasExpiredControlRead, powerOffState == nil, !isRunningHeadphoneTest,
              earbudFinder?.isBusy != true, earbudFinder?.mayBeRinging != true,
              sourceTransition?.isFinished != false, deviceActionTransition?.isFinished != false,
              pendingChanges.isEmpty, pendingPlaybackCommand == nil, !isEqualizerUpdatePending,
              !isApplyingChange, ambientWorkItem == nil, requestedNoiseControlPayload == nil else { return false }
        cancelScheduledRetry(resetAttempts: true)
        #if DEBUG
        let bleTarget = usesBluetoothLE ? expectedBLEIdentity : nil
        let model = deviceModel
        #endif
        closeSonyLink()
        linkState = .disconnected
        #if DEBUG
        if let bleTarget {
            openBluetoothLE(target: bleTarget, model: model)
            return true
        }
        #endif
        refresh(shouldOpenLink: true, automatically: false)
        requestCurrentSettings()
        return true
    }

    func retryControlsIfNeeded(forColdLDAC: Bool = false) -> Bool {
        guard !displayOnly, !isSystemSleeping, !isTerminating, isBluetoothInitialized,
              forColdLDAC || (reconnectAutomatically && isDeviceConnected),
              powerOffState == nil, !isRunningHeadphoneTest,
              stage == .idle, channel == nil, classicConnectionID == nil,
              serviceDiscoveries.isEmpty, recoveryUsesBLE == nil, commonConnectionHoldAddress != address,
              connectionTransition?.isFinished != false, connectionTransition?.phase != .failed,
              multipointTransition?.isFinished != false,
              !(multipointTransition?.phase == .failed && multipointConnection != nil),
              sourceTransition?.isFinished != false,
              deviceActionTransition?.isFinished != false, canRecoverDeviceAction,
              nextRetryDate.map({ $0 <= Date() }) ?? true,
              let device, device.isClassicConnected() else { return false }
        #if DEBUG
        guard bleTransport == nil, preparingBLETransport == nil else { return false }
        #endif
        let cachedChannel: BluetoothRFCOMMChannelID?
        if forColdLDAC {
            guard linkState == .disconnected || linkState == .controlBusy, commonConnectionRecoveryAddress == nil,
                  rfcommCloseCompletion.wait(timeout: .now()) == .success,
                  let channel = cachedSonyRFCOMMChannel(for: device) else { return false }
            cachedChannel = channel
        } else {
            cachedChannel = nil
        }
        cancelScheduledRetry(resetAttempts: false)
        openSonyLink(automatically: !forColdLDAC, discoverServices: !forColdLDAC, cachedChannel: cachedChannel)
        return true
    }

    func beginTermination() { isTerminating = true }

    func cancelTermination() {
        isTerminating = false
        terminationDrain = nil
        terminationDrainExpired = false
    }

    func drainRFCOMMForTermination(completion: @escaping @MainActor () -> Void) -> Bool {
        beginTermination()
        guard terminationDrain == nil else { return true }
        guard !terminationDrainExpired else { return false }
        guard channel != nil || rfcommCloseCompletion.wait(timeout: .now()) != .success
        else { return false }
        let identifier = UUID()
        terminationDrain = (identifier, completion)
        handshakeTimeoutWorkItem?.cancel()
        handshakeTimeoutWorkItem = nil
        handshakeID = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + terminationDrainTimeout) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.terminationDrain?.id == identifier else { return }
                self.terminationDrainExpired = true
                self.finishTerminationDrain(id: identifier)
            }
        }
        if channel != nil { closeSonyLink() }
        rfcommCloseCompletion.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.finishTerminationDrain(id: identifier) }
        }
        return true
    }

    private func finishTerminationDrain(id: UUID) {
        guard let drain = terminationDrain, drain.id == id else { return }
        terminationDrain = nil
        drain.completion()
    }

    func systemWillSleep() {
        guard !isSystemSleeping else { return }
        isSystemSleeping = true
        refreshAfterBluetoothInitialization = false
        pairedDeviceInventory = nil
        if connectionTransition?.isFinished == true, connectionTransition?.phase != .failed {
            clearFinishedConnectionChange()
        }
        closeSonyLink()
        linkState = .disconnected
    }

    func systemDidWake() {
        guard isSystemSleeping else { return }
        isSystemSleeping = false
        if multipointTransition?.phase == .recovering || connectionTransition?.phase == .recovering || recoveryUsesBLE != nil {
            retryAttempt = 0
            multipointRecoveryAttempts = 0
            scheduleRetry()
        } else {
            refresh(shouldOpenLink: reconnectAutomatically)
        }
    }

    func refreshEqualizer(trackConfirmation: Bool = false) {
        guard powerOffState == nil, !isRunningHeadphoneTest, stage == .ready, deviceActionTransition?.isFinished != false else { return }
        guard let query = equalizer.parameterQueryPayload else { return }
        if trackConfirmation {
            guard connectionTransition?.isFinished != false, !isEqualizerUpdatePending,
                  pendingChanges[.equalizerReadback] == nil else { return }
        }
        for payload in equalizer.queryPayloads where payload != query {
            if payload.first == 0x50, equalizer.capabilities != nil { continue }
            if !equalizer.supportsULT {
                if payload.first == 0x52, equalizer.status != nil { continue }
                if payload.first == 0x5A, equalizer.bandInformation != nil { continue }
            }
            send(payload)
        }
        if trackConfirmation {
            sendSetting(query, setting: .equalizerReadback)
        } else {
            send(query)
        }
    }

    private func poll() {
        guard !isSystemSleeping else { return }
        expireCaseBattery(at: Date())
        updateRetryCountdown()
        refresh(shouldOpenLink: reconnectAutomatically)
        guard stage == .ready else { return }
        syncPollCount += 1
        if syncPollCount >= 5 {
            syncPollCount = 0
            requestCurrentSettings()
        }
    }

    func requestCurrentSettings() {
        guard powerOffState == nil, !isRunningHeadphoneTest, stage == .ready, connectionTransition?.isFinished != false, sourceTransition?.isFinished != false,
              multipointTransition?.isFinished != false, deviceActionTransition?.isFinished != false else { return }
        retryDiscoveryReads()
        if let asmType {
            if protocolInformation?.generation == .v1 { send([0x62, 0x02]) }
            requestNoiseControl(asmType)
        }
        requestBattery()
        refreshEqualizer()
        if firmwareVersion == nil { send([0x04, 0x02]) }
        requestAudioFeatures()
    }

    private func retryDiscoveryReads() {
        for (key, read) in discoveryReads where read.transmitted && !read.resolved && !read.retried && read.timeout == nil {
            send(Array(key.dropFirst()), type: key[0], retryingDiscovery: true)
        }
    }

    private func beginDiscoveryRead(_ query: [UInt8], type: UInt8) {
        let key = [type] + query
        guard var read = discoveryReads[key] else { return }
        if read.transmitted { read.retryTransmitted = true }
        else { read.transmissionOrdinal = completedTransmissionOrdinal }
        read.transmitted = true
        if read.resolved {
            discoveryReads[key] = read
            return
        }
        read.timeout?.cancel()
        let id = UUID()
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session,
                      let current = self.discoveryReads[key], current.id == id, current.timeout != nil else { return }
                self.discoveryReads[key]?.timeout?.cancel()
                self.discoveryReads[key]?.timeout = nil
                if !current.retried, self.protocolInformation?.generation != .v1 || self.stage == .ready {
                    self.send(query, type: type, retryingDiscovery: true)
                }
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        read.id = id
        read.timeout = timeout
        discoveryReads[key] = read
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func consumeDiscoveryRead(_ query: [UInt8], type: UInt8) -> Bool {
        let key = [type] + query
        guard var read = discoveryReads[key], read.transmitted, receivedAfter(read.transmissionOrdinal) else { return false }
        let shouldApply = !read.resolved
        read.resolved = true
        read.timeout?.cancel()
        read.timeout = nil
        discoveryReads[key] = read
        return shouldApply
    }

    private func resetDiscoveryReads() {
        for read in discoveryReads.values { read.timeout?.cancel() }
        discoveryReads = [:]
        voiceAssistantSetupOptions = nil
        leAudioStandby = SonyLEAudioStandby()
        leAudioCapabilities = SonyLEAudioCapabilities()
    }

    private var leAudioStandbyQueries: [[UInt8]] {
        guard protocolInformation?.generation == .v2, !usesBluetoothLE else { return [] }
        return SonyLEAudioStandby.queries(supportedFunctions: supportedFunctions)
    }

    var supportsLEAudioStandby: Bool { !leAudioStandbyQueries.isEmpty }

    var canSetLEAudioStandby: Bool {
        systemControlContextIsAvailable && supportsLEAudioStandby
            && leAudioStandby.available == true && leAudioStandby.enabled != nil && pendingChanges[.leAudioStandby] == nil
    }

    func setLEAudioStandby(_ enabled: Bool) {
        guard canSetLEAudioStandby, let payload = leAudioStandby.preferencePayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .leAudioStandby)
    }

    private func leAudioStandbyWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        systemControlContextIsAvailable && supportsLEAudioStandby && pendingChanges[.leAudioStandby] == [payload[2]]
            && leAudioStandby.preferencePayload(enabled: payload[2] == 0) == payload
    }

    private func receiveLEAudioStandby(_ payload: [UInt8]) -> Bool {
        guard isReady, supportsLEAudioStandby,
              let report = SonyLEAudioStandby.parse(payload, supportedFunctions: supportedFunctions) else { return false }
        let query = report.field.inquiry
        let setting = Setting.leAudioStandby
        let read = systemReads[query]
        if report.notification {
            if receivedAfter(read?.transmissionOrdinal) { systemReads[query]?.isObsolete = true }
        } else {
            guard let read, read.transmitted, receivedAfter(read.transmissionOrdinal) else { return true }
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read.isObsolete || read.timedOut {
                if report.field == .setting, pendingChanges[setting] != nil { send(query) }
                return true
            }
        }
        leAudioStandby.update(report)
        if report.field == .setting,
           report.notification || read?.requestID == settingRequests[setting] || read?.resolvesUnconfirmed == true {
            confirmSetting(setting, value: [report.enabled ? 0 : 1])
        }
        return true
    }

    private func receiveLEAudioStandbyAlert(_ payload: [UInt8]) -> Bool {
        let setting = Setting.leAudioStandby
        guard let alert = SonyConnectionAlert(payload: payload),
              let enabled = SonyLEAudioStandby.requestedPreference(for: alert),
              (pendingChanges[setting] ?? unconfirmedChanges[setting]) == [enabled ? 0 : 1],
              receivedAfter(settingTransmissionOrdinals[setting]) else { return false }
        let error = String(localized: "The device requires a connection change to save this LE Audio preference.")
        let requestID = settingRequests[setting]
        pendingChanges[setting] = nil
        unconfirmedChanges[setting] = nil
        settingRequests[setting] = nil
        settingTransmissionOrdinals[setting] = nil
        settingErrors[setting] = error
        settingTimeouts.removeValue(forKey: setting)?.cancel()
        settingRefreshes.removeValue(forKey: setting)?.cancel()
        finishSettingIntent(setting, requestID: requestID, error: HeadphoneControlError(message: error))
        if alert.actionType == .positiveNegative { send([0x98, alert.format.rawValue, alert.messageID, 0]) }
        return true
    }

    private func requestLEAudioCapabilities() {
        guard !usesBluetoothLE else { return }
        for query in leAudioCapabilities.queryPayloads { send(query, type: SonyLEAudioCapabilities.frameType) }
    }

    private func receiveLEAudioCapabilities(_ payload: [UInt8]) -> Bool {
        guard !usesBluetoothLE, hasCurrentTable2Capabilities, let response = leAudioCapabilities.report(payload) else { return false }
        let key = [SonyLEAudioCapabilities.frameType] + response.query
        let read = systemReads[key]
        if response.notification {
            if receivedAfter(read?.transmissionOrdinal) { systemReads[key]?.isObsolete = true }
        } else {
            guard let read, read.transmitted, receivedAfter(read.transmissionOrdinal) else { return true }
            systemReads.removeValue(forKey: key)?.timeout?.cancel()
            if read.isObsolete || read.timedOut { return true }
        }
        leAudioCapabilities.update(response.report)
        return true
    }

    private func requestNoiseControl(_ type: UInt8) {
        guard noiseControlRead?.timedOut != true, !noiseControlSawValidChanging,
              noiseReadTimeouts.values.allSatisfy({ $0.work != nil }) else { return }
        if let noiseControl, noiseControl.inquiryType == type {
            guard noiseControlReadSequence == nil else { return }
            var sequence = InitialFeatureReadSequence()
            if noiseControl.capabilities == nil { sequence.append([0x60, type]) }
            sequence.append([0x62, type])
            sequence.append([0x66, type])
            noiseControlReadSequence = sequence
            send(sequence.currentQuery!)
            return
        }
        send([0x66, type])
    }

    private func receiveNoiseControlRead(_ query: [UInt8]) {
        guard noiseControlReadSequence?.currentQuery == query,
              receivedAfter(noiseControlReadSequence?.transmissionOrdinal) else { return }
        noiseControlReadSequence?.received = true
        if noiseControlReadSequence?.acknowledged == true { advanceNoiseControlRead() }
    }

    private func advanceNoiseControlRead() {
        noiseControlReadSequence?.advance()
        if let query = noiseControlReadSequence?.currentQuery { send(query) }
        else { noiseControlReadSequence = nil }
    }

    private func beginNoiseReadTimeout(_ query: [UInt8]) {
        guard noiseReadTimeouts[query] == nil else { return }
        let id = UUID()
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.noiseReadTimeouts[query]?.id == id,
                      self.noiseReadTimeouts[query]?.work != nil else { return }
                self.noiseReadTimeouts[query]?.work = nil
                let hasNewerValue = query[0] == 0x62 ? self.noiseAvailabilityReadObsolete
                    : query[0] == 0x66 && (self.noiseControlSawValidChanging || self.noiseControlRead?.hasNewerNotification == true)
                if !hasNewerValue {
                    self.noiseControl?.invalidateRead(query)
                    self.legacyControls?.invalidateNoiseRead(query)
                    if query[0] == 0x66 {
                        self.noiseControlMode = nil
                        self.noiseControlDisplayState = nil
                    }
                }
                if query[0] == 0x66 {
                    self.noiseReadTimeouts[query] = nil
                    if self.noiseControlRead == nil {
                        self.noiseControlRead = NoiseControlRead(asmType: query[1], requestID: nil, resolvesUnconfirmed: false)
                    }
                    self.noiseControlRead?.timedOut = true
                }
                self.noiseControlReadSequence = nil
                self.noiseControlRefresh?.work.cancel()
                self.noiseControlRefresh = nil
                if self.stage == .noiseControl { self.finishControlSync(initial: true) }
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        noiseReadTimeouts[query] = (id, timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func scheduleNoiseControlRefresh(_ inquiry: UInt8) {
        guard noiseControlRefresh == nil, !noiseControlSawValidChanging || !noiseControlRefreshAttempted else { return }
        if noiseControlSawValidChanging, let read = noiseControlRead, !read.hasReceivedResponse { return }
        if noiseControlSawValidChanging { noiseControlRefreshAttempted = true }
        let session = controlSession
        let id = UUID()
        let refresh = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.noiseControlRefresh?.id == id,
                      self.noiseControlRead?.timedOut != true else { return }
                self.noiseControlRefresh = nil
                if self.noiseControlSawValidChanging {
                    if let read = self.noiseControlRead, !read.hasReceivedResponse { return }
                    self.noiseControlRead = nil
                }
                self.send([0x66, inquiry])
            }
        }
        noiseControlRefresh = (id, refresh)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: refresh)
    }

    private func beginLegacyOptionalReadTimeout(_ query: [UInt8]) {
        let id = UUID()
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.legacyOptionalReadTimeouts[query]?.id == id,
                      self.legacyOptionalReadTimeouts[query]?.work != nil else { return }
                self.legacyOptionalReadTimeouts[query]?.work = nil
                if self.legacyIndicators.queryPayloads.contains(query), !self.obsoleteLegacyIndicatorReads.contains(query) {
                    let previous = (self.leftConnected, self.rightConnected)
                    self.legacyIndicators.invalidateRead(query)
                    if query == [0x24, 1] { self.updateConnectionStatus(previousLeft: previous.0, previousRight: previous.1) }
                }
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        legacyOptionalReadTimeouts[query] = (id, timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func resetLegacyOptionalReads(preservingTimedOutReads: Bool = false) {
        for (query, timeout) in legacyOptionalReadTimeouts {
            if preservingTimedOutReads, timeout.work == nil { continue }
            legacyOptionalReadTimeouts.removeValue(forKey: query)?.work?.cancel()
        }
    }

    private func consumeLegacyOptionalRead(_ query: [UInt8]) -> Bool {
        legacyReads.removeValue(forKey: query)
        if let timeout = legacyOptionalReadTimeouts.removeValue(forKey: query) {
            timeout.work?.cancel()
            if timeout.work == nil {
                obsoleteLegacyBatteryReads.remove(query)
                obsoleteLegacyIndicatorReads.remove(query)
                if legacyControls?.batteryQueries.contains(query) == true
                    || legacyIndicators.queryPayloads.contains(query)
                    || equalizer.queryPayloads.contains(query)
                    || (query == [0x04, 0x02] && legacyControls != nil) {
                    send(query)
                }
                return false
            }
        }
        return true
    }

    private func beginLegacyDSEEReadTimeout(_ query: [UInt8]) {
        let id = UUID()
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.legacyDSEEReadTimeouts[query]?.id == id,
                      self.legacyDSEEReadTimeouts[query]?.work != nil else { return }
                self.legacyDSEEReadTimeouts[query]?.work = nil
                let obsolete = query[0] == 0xE2 ? self.legacyDSEEAvailabilityReadObsolete
                    : query[0] == 0xE6 && self.legacyDSEERead?.isObsolete == true
                if !obsolete {
                    self.legacyControls?.invalidateDSEERead(query)
                    if self.pendingChanges[.dsee] == nil, self.unconfirmedChanges[.dsee] == nil {
                        self.settingErrors[.dsee] = String(localized: "DSEE settings are unavailable.")
                    }
                }
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        legacyDSEEReadTimeouts[query] = (id, timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func resetLegacyDSEEReads(preservingTimedOutReads: Bool = false) {
        for (query, timeout) in legacyDSEEReadTimeouts {
            if preservingTimedOutReads, timeout.work == nil { continue }
            legacyDSEEReadTimeouts.removeValue(forKey: query)?.work?.cancel()
        }
        if legacyDSEEReadTimeouts[[0xE6, 0x02]] == nil { legacyDSEERead = nil }
        if legacyDSEEReadTimeouts[[0xE2, 0x02]] == nil { legacyDSEEAvailabilityReadObsolete = false }
    }

    private func legacySoundEffectQueryKind(_ payload: [UInt8]) -> SonyLegacySoundEffect.Kind? {
        guard payload.count >= 2, let kind = SonyLegacySoundEffect.Kind(rawValue: payload[1]) else { return nil }
        let effect = legacySoundEffect(kind)
        return effect.isSupported && [effect.capabilityQuery, effect.statusQuery, effect.parameterQuery].contains(payload) ? kind : nil
    }

    private func beginLegacySoundEffectRead(_ query: [UInt8], kind: SonyLegacySoundEffect.Kind) {
        let setting = Setting.legacySoundEffect(kind)
        legacySoundEffectReads[query] = LegacySettingRead(
            transmissionOrdinal: completedTransmissionOrdinal, requestID: query.first == 0x46 && settingTimeouts[setting] != nil ? settingRequests[setting] : nil,
            resolvesUnconfirmed: unconfirmedChanges[setting] != nil)
        let id = UUID()
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.legacySoundEffectReadTimeouts[query]?.id == id,
                      self.legacySoundEffectReadTimeouts[query]?.work != nil else { return }
                self.legacySoundEffectReadTimeouts[query]?.work = nil
                if self.legacySoundEffectReads[query]?.isObsolete != true {
                    if kind == .surround { self.legacySurround.invalidateRead(query) }
                    else { self.legacySoundPosition.invalidateRead(query) }
                    if self.pendingChanges[setting] == nil, self.unconfirmedChanges[setting] == nil {
                        self.settingErrors[setting] = String(localized: "\(kind.title) settings are unavailable.")
                    }
                }
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        legacySoundEffectReadTimeouts[query] = (id, timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func resetLegacySoundEffectReads(preservingTimedOutReads: Bool = false) {
        for (query, timeout) in legacySoundEffectReadTimeouts {
            if preservingTimedOutReads, timeout.work == nil { continue }
            legacySoundEffectReadTimeouts.removeValue(forKey: query)?.work?.cancel()
            legacySoundEffectReads[query] = nil
        }
    }

    private func systemReadSetting(_ query: [UInt8], type: UInt8 = 0x0C) -> Setting? {
        if type == 0x0E {
            if query == SonyAdaptiveVolumeWithLimitation.parameterQuery, adaptiveVolumeWithLimitation.isSupported {
                return .adaptiveVolumeWithLimitation
            }
            if query == SonyAuracast.receptionQuery, auracast.variant == .standard { return .auracastReception }
            return query == SonyMicrophoneOperation.parameterQuery && microphoneOperation.isSupported ? .microphoneOperation : nil
        }
        if query == SonyLEAudioStandby.Field.setting.inquiry, supportsLEAudioStandby { return .leAudioStandby }
        if equalizer.bassBoost.queryPayloads.contains(query) { return .bassBoost }
        if equalizer.lrBalanceCorrection.queryPayloads.contains(query) { return .lrBalanceCorrection }
        if equalizer.turnKey.queryPayloads.contains(query) { return .turnKeyEQ }
        if equalizer.ultSoundEffectAssignment.queryPayloads.contains(query) { return .ultSoundEffectAssignment }
        if equalizer.customSoundEffect.queryPayloads.contains(query) { return .customSoundEffect }
        if equalizer.soundEffect.queryPayloads.contains(query) { return .soundEffect }
        if equalizer.customEQ.queryPayloads.contains(query) { return .customEQ }
        guard query.count == 2 else { return nil }
        if query[0] == 0x66, standaloneNoiseControl(query[1]) != nil { return .noiseControl }
        if query == [0x66, 0x30], noiseToggle != nil { return .noiseToggle }
        if query == [0x62, 0x40], noiseTest != nil { return .noiseTest }
        if query == automaticPowerOff?.parameterQueryPayload { return .automaticPowerOff }
        if query[0] == 0xD6, query[1] == systemFeatures.sidetoneSlot { return .sidetone }
        if query[0] == 0xF6, query[1] == touchAssignments.inquiryType { return .touchAssignments }
        if query[1] == systemFeatures.speakToChatOptions?.variant.inquiry {
            if query[0] == 0xF6 { return .system(.speakToChat) }
            if query[0] == 0xFA { return .speakToChatOptions }
        }
        if query[0] == 0xF6, let feature = systemFeatures.legacyOnOffFeature(inquiry: query[1]) {
            return .system(feature)
        }
        if protocolInformation?.generation == .v1 {
            return query == [0xF6, 0x03] && legacyControls?.wearingControl.isSupported == true
                ? .system(.pauseOnRemoval) : nil
        }
        if query == audioFeatures.dseeParameterQuery { return .dsee }
        if query == SonySoundLeakageReduction.parameterQuery, audioFeatures.soundLeakageReduction != nil { return .soundLeakageReduction }
        if query == SonyVoiceContents.parameterQuery, audioFeatures.voiceContents != nil { return .voiceContents }
        if query == SonyTVSoundBooster.parameterQuery, audioFeatures.tvSoundBooster != nil { return .tvSoundBooster }
        if query == SonySoundFieldOptimization.parameterQuery, audioFeatures.soundFieldOptimization != nil { return .soundFieldOptimization }
        if query == audioFeatures.backgroundMusic?.parameterQuery { return .backgroundMusic }
        if query == SonyListeningModeAssignments.parameterQuery, audioFeatures.listeningModeAssignments != nil { return .listeningModeAssignments }
        if query[0] == 0xE6, let variant = SonyUpmix.Variant(rawValue: query[1]), audioFeatures.upmix[variant] != nil {
            return .upmix(variant)
        }
        if query[0] == 0xF6 {
            if query[1] == 0x04, systemFeatures.voiceAssistant != nil { return .voiceAssistant }
            if let feature = SonySystemFeature(rawValue: query[1]), systemFeatures[feature] != nil { return .system(feature) }
        } else if query[0] == 0xFA {
            if query[1] == touchAssignments.inquiryType { return .touchCustomActions }
        }
        return nil
    }

    private func beginSystemRead(_ query: [UInt8], type: UInt8 = 0x0C) {
        let key = type == 0x0E ? [type] + query : query
        guard var read = systemReads[key] else { return }
        let setting = systemReadSetting(query, type: type)
        let parameterCommand: UInt8 = switch query[0] {
        case 0x20, 0x22: 0x26
        case 0x60, 0x62: 0x66
        case 0x80, 0x82: 0x86
        case 0xD0, 0xD2: 0xD6
        case 0xE0, 0xE2: 0xE6
        case 0xF0, 0xF2: 0xF6
        default: query[0]
        }
        read.errorSetting = setting ?? systemReadSetting([parameterCommand, query[1]], type: type)
        read.transmitted = true
        read.transmissionOrdinal = completedTransmissionOrdinal
        read.requestID = setting.flatMap { settingTimeouts[$0] != nil ? settingRequests[$0] : nil }
        read.resolvesUnconfirmed = setting.map { unconfirmedChanges[$0] != nil } ?? false
        if protocolInformation?.generation == .v1, query == [0xE6, 0x01] {
            read.requestID = isReady && connectionTransition?.readbackTransmitted(session: controlSession) == true ? connectionRequestID : nil
        }
        systemReads[key] = read
        if protocolInformation?.generation == .v1, query == [0xE6, 0x01], let transition = connectionTransition {
            switch transition.phase {
            case .awaitingUser, .replyQueued: return
            default: break
            }
        }
        scheduleSystemReadTimeout(query, type: type)
    }

    private func scheduleSystemReadTimeout(_ query: [UInt8], type: UInt8 = 0x0C) {
        let key = type == 0x0E ? [type] + query : query
        guard var read = systemReads[key], read.transmitted else { return }
        read.timeout?.cancel()
        read.id = UUID()
        let id = read.id
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.systemReads[key]?.id == id,
                      self.systemReads[key]?.timeout != nil else { return }
                if self.legacyControls?.connectionQuality.isSupported == true,
                   self.connectionTransition?.isFinished == false,
                   [[0xE0, 1], [0xE2, 1], [0xE6, 1]].contains(query) {
                    let name = String(localized: "Connection quality")
                    self.fail(String(localized: "\(name) settings were not received. Reconnect the headphones to try again."))
                    return
                }
                if query == SonyEarTipFit.selectionQueryPayload { self.objectWillChange.send() }
                self.systemReads[key]?.timeout = nil
                self.systemReads[key]?.timedOut = true
                if self.systemReads[key]?.isObsolete == false, self.systemReads[key]?.isRetiredSidetoneRead == false {
                    if type == 0x0E {
                        if self.systemReads[key]?.errorSetting == .microphoneOperation { self.microphoneOperation.invalidateRead(query) }
                        if self.systemReads[key]?.errorSetting == .adaptiveVolumeWithLimitation { self.adaptiveVolumeWithLimitation.invalidateRead(query) }
                        if query == self.auracast.statusQuery { self.auracast.invalidateAvailability() }
                    } else {
                        self.systemFeatures.invalidateRead(query)
                        if query == SonyAudioFeatures.upscalingQueryPayload { self.audioFeatures.invalidateUpscalingRead() }
                        if query == [0xE2, SonyAudioFeatures.dseeWithDisableReasonsInquiry], self.audioFeatures.dseeInquiry == query[1] {
                            self.audioFeatures.invalidateDSEEStatus()
                        }
                        if self.systemReads[key]?.errorSetting == .soundLeakageReduction { self.audioFeatures.invalidateSoundLeakageRead(query) }
                        if self.systemReads[key]?.errorSetting == .voiceContents { self.audioFeatures.invalidateVoiceContentsRead(query) }
                        if self.systemReads[key]?.errorSetting == .tvSoundBooster { self.audioFeatures.invalidateTVSoundBoosterRead(query) }
                        if self.systemReads[key]?.errorSetting == .soundFieldOptimization { self.audioFeatures.invalidateSoundFieldOptimizationRead(query) }
                        if self.systemReads[key]?.errorSetting == .backgroundMusic { self.audioFeatures.invalidateBackgroundMusicRead(query) }
                        if self.systemReads[key]?.errorSetting == .listeningModeAssignments { self.audioFeatures.invalidateListeningModeAssignmentsRead(query) }
                        if case .upmix(let variant) = self.systemReads[key]?.errorSetting {
                            self.audioFeatures.invalidateUpmixRead(query, variant: variant)
                        }
                        self.legacyControls?.invalidateSystemRead(query)
                        self.legacyControls?.invalidateStandaloneNoiseRead(query)
                        if self.systemReads[key]?.errorSetting == .bassBoost { self.equalizer.bassBoost.invalidateRead(query) }
                        if self.systemReads[key]?.errorSetting == .lrBalanceCorrection { self.equalizer.lrBalanceCorrection.invalidateRead(query) }
                        if self.systemReads[key]?.errorSetting == .turnKeyEQ { self.equalizer.turnKey.invalidate(query) }
                        if self.systemReads[key]?.errorSetting == .ultSoundEffectAssignment {
                            self.equalizer.ultSoundEffectAssignment.invalidateRead(query)
                        }
                        if self.systemReads[key]?.errorSetting == .customSoundEffect {
                            self.equalizer.customSoundEffect.invalidateRead(query)
                        }
                        if self.systemReads[key]?.errorSetting == .soundEffect { self.equalizer.soundEffect.invalidateRead(query) }
                        if self.systemReads[key]?.errorSetting == .customEQ { self.equalizer.customEQ.invalidateRead(query) }
                        if self.noiseToggle?.queryPayloads.contains(query) == true {
                            self.noiseToggle?.update([query[0] + 1, query[1]])
                        }
                        if query == self.noiseTest?.queryPayload { self.noiseTest?.update([0x63, 0x40]) }
                        self.touchAssignments.invalidateRead(query)
                    }
                    if let setting = self.systemReads[key]?.errorSetting, setting != .dsee,
                       self.pendingChanges[setting] == nil, self.settingErrors[setting] == nil {
                        self.settingErrors[setting] = String(localized: "Headphone settings were not received. Refresh to try again.")
                    }
                }
                if query == self.audioFeatures.dseeParameterQuery { self.invalidateExpiredDSEERead() }
                let bytes = query.map { String(format: "%02X", $0) }.joined(separator: " ")
                self.recordDiagnostic("System read timeout; opcode=\(query.first.map { String(format: "%02X", $0) } ?? "none")", failure: true)
                Self.logger.error("System read timeout; session=\(session) query=\(bytes, privacy: .private)")
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        read.timeout = timeout
        systemReads[key] = read
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func resetSystemReads(preservingTimedOutReads: Bool = false) {
        for (query, read) in systemReads {
            if preservingTimedOutReads, read.transmitted, read.timedOut { continue }
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
        }
        queuedTouchChange = nil
        tvSoundBoosterWriteBaseline = nil
        backgroundMusicWriteBaseline = nil
        listeningModeAssignmentWrite = nil
        microphoneOperationWriteBaseline = nil
    }

    private func invalidateExpiredDSEERead() {
        guard protocolInformation?.generation == .v2, let query = audioFeatures.dseeParameterQuery,
              let read = systemReads[query], read.timedOut,
              pendingChanges[.dsee] == nil, !read.isObsolete || unconfirmedChanges[.dsee] != nil else { return }
        audioFeatures.invalidateDSEERead()
        unconfirmedChanges[.dsee] = nil
        if settingErrors[.dsee] == nil { settingErrors[.dsee] = String(localized: "DSEE settings are unavailable.") }
    }

    private func clearSystemReadError(_ setting: Setting?) {
        guard let setting, settingErrors[setting] == String(localized: "Headphone settings were not received. Refresh to try again."),
              !systemReads.values.contains(where: { $0.errorSetting == setting && $0.timedOut }) else { return }
        settingErrors[setting] = nil
    }

    private func beginVoiceGuidanceRead(_ query: [UInt8]) {
        guard var read = voiceGuidanceReads[query], !read.transmitted else { return }
        read.transmitted = true
        read.transmissionOrdinal = completedTransmissionOrdinal
        if query[0] == 0x46, let setting = voiceGuidanceSetting(for: query[1]) {
            read.requestID = settingTimeouts[setting] != nil ? settingRequests[setting] : nil
            read.resolvesUnconfirmed = unconfirmedChanges[setting] != nil
        }
        let id = read.id
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.voiceGuidanceReads[query]?.id == id,
                      self.voiceGuidanceReads[query]?.timeout != nil else { return }
                self.voiceGuidanceReads[query]?.timeout = nil
                if self.voiceGuidanceReads[query]?.isObsolete == false { self.voiceGuidance.invalidateRead(query) }
                self.voiceGuidanceReads[query]?.isObsolete = true
                let bytes = query.map { String(format: "%02X", $0) }.joined(separator: " ")
                self.recordDiagnostic("Voice guidance read timeout; opcode=\(query.first.map { String(format: "%02X", $0) } ?? "none")", failure: true)
                Self.logger.error("Voice guidance read timeout; session=\(session) query=\(bytes, privacy: .private)")
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        read.timeout = timeout
        voiceGuidanceReads[query] = read
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func resetVoiceGuidanceReads(preservingTimedOutReads: Bool = false) {
        for (query, read) in voiceGuidanceReads {
            if preservingTimedOutReads, read.transmitted, read.isObsolete, read.timeout == nil { continue }
            voiceGuidanceReads.removeValue(forKey: query)?.timeout?.cancel()
        }
    }

    private func beginPowerRead(_ query: [UInt8], type: UInt8) {
        let key = [type] + query
        guard var read = powerReads[key] else { return }
        if query[0] == 0x26 {
            if read.setting == .autoPowerSave,
               settingTimeouts[.powerSaveEffect] != nil || unconfirmedChanges[.powerSaveEffect] != nil {
                read.setting = .powerSaveEffect
            }
            read.requestID = settingTimeouts[read.setting] != nil ? settingRequests[read.setting] : nil
            read.resolvesUnconfirmed = unconfirmedChanges[read.setting] != nil
        }
        read.transmitted = true
        read.transmissionOrdinal = completedTransmissionOrdinal
        let id = read.id
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.powerReads[key]?.id == id,
                      self.powerReads[key]?.timeout != nil else { return }
                self.powerReads[key]?.timeout = nil
                self.powerReads[key]?.timedOut = true
                if self.powerReads[key]?.isObsolete == false, self.powerReads[key]?.isRetired == false {
                    self.powerFeatures.invalidateRead(query, frameType: type)
                }
                let bytes = query.map { String(format: "%02X", $0) }.joined(separator: " ")
                self.recordDiagnostic("Power read timeout; opcode=\(query.first.map { String(format: "%02X", $0) } ?? "none")", failure: true)
                Self.logger.error("Power read timeout; session=\(session) type=\(type) query=\(bytes, privacy: .private)")
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        read.timeout = timeout
        powerReads[key] = read
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func resetPowerReads(preservingTimedOutReads: Bool = false) {
        for (key, read) in powerReads {
            if preservingTimedOutReads, read.transmitted, read.timedOut { continue }
            powerReads.removeValue(forKey: key)?.timeout?.cancel()
        }
    }

    private func beginLightingRead(_ query: [UInt8]) {
        guard var read = lightingReads[query] else { return }
        read.transmitted = true
        read.transmissionOrdinal = completedTransmissionOrdinal
        let setting: Setting? = query == djControl.parameterQuery ? .speakerDJ
            : karaoke.setting(forQuery: query).map(Setting.speakerKaraoke)
                ?? SonySpeakerLighting.Parameter(rawValue: query[1]).flatMap { $0.query == query ? .speakerLighting($0) : nil }
        if let setting {
            read.requestID = settingTimeouts[setting] == nil ? nil : settingRequests[setting]
            read.resolvesUnconfirmed = unconfirmedChanges[setting] != nil
        }
        let session = controlSession
        let id = read.id
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session,
                      self.lightingReads[query]?.id == id, self.lightingReads[query]?.timeout != nil else { return }
                self.lightingReads[query]?.timeout = nil
                self.lightingReads[query]?.timedOut = true
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        read.timeout = timeout
        lightingReads[query] = read
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func beginLegacyCapabilities() {
        var sequence = InitialFeatureReadSequence()
        let functions = legacyControls!.supportedFunctions
        let queries: [[UInt8]] = [(UInt8(0xA1), [UInt8(0xA0), 1]), (0xE1, [0xE0, 1]),
                                  (0xE2, [0xE0, 2]), (0xF4, [0xF0, 4])].compactMap {
            functions.contains($0.0) ? $0.1 : nil
        }
        legacyCapabilityQueries = Set(queries)
        if !queries.isEmpty { sequence.append(SonyCapabilityIdentity.queryPayload) }
        for query in queries { sequence.append(query) }
        legacyCapabilityReads = sequence
        advanceLegacyCapabilities()
    }

    private func advanceLegacyCapabilities() {
        while let query = legacyCapabilityReads?.currentQuery {
            if query != SonyCapabilityIdentity.queryPayload, let key = capabilityCacheKey,
               let reply = capabilityCache.reply(for: query, key: key) {
                if applyLegacyCapability(reply, query: query) {
                    recordDiagnostic("Capability cache reused; query=\(query.map { String(format: "%02X", $0) }.joined(separator: " "))")
                    legacyCapabilityReads?.advance()
                    continue
                }
                capabilityCache.remove(for: query, key: key)
            }
            send(query)
            return
        }
        legacyCapabilityReads = nil
        let deferred = deferredCapabilityCommands
        deferredCapabilityCommands = []
        for command in deferred { send(command.payload, type: command.type, retryingDiscovery: command.retryingDiscovery) }
        enableConnectionAlerts()
        if asmType != nil {
            stage = .noiseControl
            send([0x60, 0x02])
            send([0x62, 0x02])
            requestBattery()
            send([0x04, 0x02])
        } else {
            finishControlSync(initial: true)
        }
    }

    private func acknowledgeLegacyCapabilityRead(_ query: [UInt8]) {
        guard legacyCapabilityReads?.currentQuery == query, let ordinal = legacyCapabilityReads?.transmissionOrdinal else { return }
        if legacyCapabilityReads?.acknowledge(query) == true {
            legacyCapabilityReads?.advance()
            advanceLegacyCapabilities()
            return
        }
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.controlSession == session,
                      self.legacyCapabilityReads?.currentQuery == query,
                      self.legacyCapabilityReads?.transmissionOrdinal == ordinal,
                      self.legacyCapabilityReads?.received == false else { return }
                self.expiredLegacyCapabilities.insert(query)
                if query == self.playback.capabilityQueryPayload {
                    self.playbackReadError = String(localized: "Playback information was not received. Reconnect the headphones to try again.")
                }
                self.recordDiagnostic("Capability read timed out; query=\(query.map { String(format: "%02X", $0) }.joined(separator: " "))", failure: true)
                self.finishLegacyCapabilityRead()
            }
        }
        legacyCapabilityTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: timeout)
    }

    private func finishLegacyCapabilityRead() {
        legacyCapabilityTimeout?.cancel()
        legacyCapabilityTimeout = nil
        legacyCapabilityReads?.received = true
        if legacyCapabilityReads?.acknowledged == true {
            legacyCapabilityReads?.advance()
            advanceLegacyCapabilities()
        }
    }

    private func receiveLegacyCapability(_ payload: [UInt8], type: UInt8) -> Bool {
        guard type == 0x0C, let query = legacyCapabilityReads?.currentQuery,
              payload.count >= 2, payload[0] == query[0] + 1, payload[1] == query[1] else { return false }
        guard legacyCapabilityReads?.received == false,
              receivedAfter(legacyCapabilityReads?.transmissionOrdinal) else { return true }
        if query == SonyCapabilityIdentity.queryPayload {
            guard let identity = SonyCapabilityIdentity(payload: payload) else { return true }
            let key = SonyCapabilityCache.Key(protocolVersion: protocolVersion!, identity: identity, displayLanguage: 1)
            capabilityCache.bind(to: key)
            capabilityCacheKey = key
        } else if applyLegacyCapability(payload, query: query) {
            if let key = capabilityCacheKey { capabilityCache.store(payload, for: query, key: key) }
            recordDiagnostic("Capability received; reply=\(payload.map { String(format: "%02X", $0) }.joined(separator: " "))")
        } else {
            if let key = capabilityCacheKey { capabilityCache.remove(for: query, key: key) }
            return true
        }
        finishLegacyCapabilityRead()
        return true
    }

    private func applyLegacyCapability(_ payload: [UInt8], query: [UInt8]) -> Bool {
        if query == playback.capabilityQueryPayload {
            var value = playback
            guard value.update(payload) else { return false }
            playback = value
            playbackFreshQueries.insert(query)
            return true
        }
        var controls = legacyControls!
        guard controls.update(payload) else { return false }
        legacyControls = controls
        return true
    }

    private func resetLegacyCapabilities() {
        legacyCapabilityTimeout?.cancel()
        legacyCapabilityTimeout = nil
        expiredLegacyCapabilities = []
        legacyCapabilityReads = nil
        legacyCapabilityQueries = []
        deferredCapabilityCommands = []
        capabilityCacheKey = nil
    }

    private func requestAudioFeatures(initial: Bool = false) {
        for query in equalizer.bassBoost.queryPayloads where query[0] != 0x50 || equalizer.bassBoost.range == nil {
            send(query)
        }
        if let legacyControls {
            requestFeatureQueries(legacyControls.dsee.queryPayloads + legacyControls.connectionQuality.queryPayloads + legacyControls.wearingControl.queryPayloads
                + (legacyControls.standaloneNoiseCancel?.queryPayloads ?? []) + (legacyControls.standaloneAmbient?.queryPayloads ?? [])
                + (legacyControls.automaticPowerOff?.queryPayloads ?? []) + touchAssignments.queryPayloads + systemFeatures.queryPayloads, initial: initial)
            requestPlayback(.all)
            if initial { requestPlayback(.legacyMetadata) }
            for payload in legacyIndicators.queryPayloads + legacySurround.queryPayloads + legacySoundPosition.queryPayloads { send(payload) }
            for payload in voiceGuidance.queryPayloads + multipoint.queryPayloads { send(payload, type: 0x0E) }
            return
        }
        guard protocolInformation?.generation != .v1 else { return }
        requestLEAudioRestrictions()
        for query in leAudioStandbyQueries { send(query) }
        requestLEAudioCapabilities()
        let queries = (audioFeatures.queryPayloads + systemFeatures.queryPayloads + powerFeatures.queryPayloads(frameType: 0x0C) + touchAssignments.queryPayloads + (noiseToggle?.queryPayloads ?? []) + (noiseTest.map { [$0.queryPayload] } ?? [])).filter { payload in
            if payload[0] == 0xE0, payload[1] == audioFeatures.dseeInquiry, audioFeatures.dseeType != nil { return false }
            if payload == [0xE0, SonySoundLeakageReduction.inquiry],
               audioFeatures.soundLeakageReduction?.exclusions != nil { return false }
            if payload == SonyVoiceContents.capabilityQuery, audioFeatures.voiceContents?.exclusions != nil { return false }
            if let inquiry = audioFeatures.connectionModeInquiryType,
               payload == [0xE0, inquiry], audioFeatures.supportedConnectionModes != nil { return false }
            return true
        }
        requestFeatureQueries(queries, initial: initial)
        for query in equalizer.lrBalanceCorrection.queryPayloads
            where query != SonyLRBalanceCorrection.capabilityQuery || equalizer.lrBalanceCorrection.adjustmentCapability == nil {
            send(query)
        }
        for query in equalizer.turnKey.queryPayloads { send(query) }
        for query in equalizer.ultSoundEffectAssignment.queryPayloads { send(query) }
        for query in equalizer.customSoundEffect.queryPayloads { send(query) }
        for query in equalizer.soundEffect.queryPayloads + equalizer.customEQ.queryPayloads { send(query) }
        requestPlayback(.all)
        requestSpeakerLighting()
        requestDJControl()
        requestKaraoke()
        requestAuracast()
        requestEarpieceSelection()
        for payload in voiceGuidance.queryPayloads + multipoint.queryPayloads + soundPressure.queryPayloads
            + volumeProtection.queryPayloads + powerFeatures.queryPayloads(frameType: 0x0E) { send(payload, type: 0x0E) }
        for payload in usbProtection.queryPayloads { send(payload, type: 0x0E) }
        for payload in linkAutoSwitch.queryPayloads { send(payload, type: 0x0E) }
        for payload in microphoneOperation.queryPayloads + adaptiveVolumeWithLimitation.queryPayloads { send(payload, type: 0x0E) }
    }

    private func requestLEAudioRestrictions(frameType: UInt8? = nil) {
        for type: UInt8 in [0x0C, 0x0E] where frameType == nil || frameType == type {
            for query in leAudioRestrictions.queryPayloads(frameType: type) { send(query, type: type) }
        }
    }

    private func requestEarpieceSelection() {
        guard earTipFit.supportsEarpieceSelection, systemReads[SonyEarTipFit.selectionQueryPayload] == nil else { return }
        send(SonyEarTipFit.selectionStatusQueryPayload)
    }

    private func requestFeatureQueries(_ queries: [[UInt8]], initial: Bool) {
        if initial, initialFeatureReads == nil {
            var sequence = InitialFeatureReadSequence()
            for query in queries where !legacyCapabilityQueries.contains(query) && query.count == 2 && ([0xE0, 0xE2, 0xE6, 0xF0, 0xF2, 0xF6, 0xFA].contains(query[0])
                || (protocolInformation?.generation == .v2 && [0x60, 0x62, 0x66].contains(query[0]))) {
                sequence.append(query)
            }
            if sequence.currentQuery != nil { initialFeatureReads = sequence }
        }
        for query in queries where initialFeatureReads?.contains(query) != true { send(query) }
        if initial || initialFeatureReads?.queued == false { advanceInitialFeatureReads() }
    }

    private func advanceInitialFeatureReads() {
        while let query = initialFeatureReads?.currentQuery {
            let connectionModeRead = protocolInformation?.generation == .v2 && query.first == 0xE6
                && query.last == audioFeatures.connectionModeInquiryType
            if systemReads[query] != nil || legacyReads[query] != nil || queuedLegacyReads.contains(query)
                || (connectionModeRead && !modeReadbacks.isEmpty) {
                initialFeatureReads?.advance(skippingFeature: true)
                continue
            }
            send(query)
            return
        }
        initialFeatureReads = nil
    }

    private func beginInitialFeatureRead(_ query: [UInt8]) {
        guard initialFeatureReads?.currentQuery == query, initialFeatureReads?.queued == true,
              initialFeatureReads?.transmissionOrdinal == nil else { return }
        let ordinal = completedTransmissionOrdinal
        initialFeatureReads?.transmissionOrdinal = ordinal
        initialFeatureReadTimeout?.cancel()
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.initialFeatureReads?.currentQuery == query,
                      self.initialFeatureReads?.transmissionOrdinal == ordinal, self.initialFeatureReads?.received == false else { return }
                self.finishInitialFeatureRead(skippingFeature: true)
            }
        }
        initialFeatureReadTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func receiveInitialFeatureRead(_ query: [UInt8]) {
        guard initialFeatureReads?.currentQuery == query, receivedAfter(initialFeatureReads?.transmissionOrdinal) else { return }
        initialFeatureReads?.received = true
        initialFeatureReadTimeout?.cancel()
        initialFeatureReadTimeout = nil
        if initialFeatureReads?.acknowledged == true { finishInitialFeatureRead() }
    }

    private func finishInitialFeatureRead(skippingFeature: Bool = false) {
        initialFeatureReadTimeout?.cancel()
        initialFeatureReadTimeout = nil
        initialFeatureReads?.advance(skippingFeature: skippingFeature)
        advanceInitialFeatureReads()
    }

    @discardableResult
    private func requestPlayback(_ refresh: PlaybackRefresh) -> Bool {
        let queries: [[UInt8]]
        switch refresh {
        case .musicVolume:
            queries = [playback.statusQueryPayload, playback.musicVolumeQueryPayload]
        case .legacyMetadata:
            guard playback.canReadLegacyMetadata else { return false }
            queries = playback.legacyMetadataQueryPayloads.filter { playbackReads[$0]?.timedOut != true }
        case .all:
            queries = playback.queryPayloads.filter {
                !playback.legacyMetadataQueryPayloads.contains($0)
                    && ($0 != playback.capabilityQueryPayload || (!playback.hasReceivedCapabilities && !legacyCapabilityQueries.contains($0)))
            }
        }
        guard !queries.isEmpty, queries.allSatisfy({ playbackReads[$0]?.timedOut != true }) else { return false }
        if let sequence = playbackReadSequence {
            if !queries.allSatisfy({ sequence.queriesAwaitingReplies.contains($0) }) { pendingPlaybackRefresh.insert(refresh) }
            for query in queries where playbackReads[query] != nil { playbackReads[query]?.refreshRequested = true }
            return true
        }
        playbackReadSequence = SonyPlaybackReadSequence(queries: queries)
        advancePlaybackReadSequence()
        return true
    }

    private func advancePlaybackReadSequence() {
        if let query = playbackReadSequence?.currentQuery {
            guard playbackReads[query]?.timedOut != true else {
                finishPlaybackReadSequence()
                return
            }
            send(query)
        } else {
            finishPlaybackReadSequence()
        }
    }

    private func finishPlaybackReadSequence() {
        playbackReadSequence = nil
        let refreshes = pendingPlaybackRefresh
        pendingPlaybackRefresh = []
        if refreshes.contains(.musicVolume), requestPlayback(.musicVolume) {
            pendingPlaybackRefresh.formUnion(refreshes.subtracting([.musicVolume]))
        } else if refreshes.contains(.all), requestPlayback(.all) {
            if refreshes.contains(.legacyMetadata) { pendingPlaybackRefresh.insert(.legacyMetadata) }
        } else if refreshes.contains(.legacyMetadata) {
            requestPlayback(.legacyMetadata)
        }
    }

    private func beginBatteryRead(_ query: [UInt8]) {
        guard let read = batteryReads[query], !read.transmitted else { return }
        batteryReads[query]?.transmitted = true
        batteryReads[query]?.transmissionOrdinal = completedTransmissionOrdinal
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.batteryReads[query]?.id == read.id else { return }
                self.batteryReads[query]?.timedOut = true
                self.batteryReads[query]?.timeout = nil
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        batteryReads[query]?.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func resetBatteryReads() {
        for read in batteryReads.values { read.timeout?.cancel() }
        batteryReads = [:]
    }

    private func requestBattery() {
        if let legacyControls {
            for query in legacyControls.batteryQueries { send(query) }
            return
        }
        for type in SonyBatteries.queryTypes(supportedFunctions: supportedFunctions) { send([0x22, type]) }
    }

    func pairedDevices(automatically: Bool,
                       discover: () -> [IOBluetoothDevice] = { (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [] }) -> [any SonyBluetoothDevice] {
        if automatically || isSimulated, let pairedDeviceInventory { return pairedDeviceInventory }
        return discover()
    }

    private func refresh(shouldOpenLink: Bool, automatically: Bool = true) {
        guard !displayOnly, !isSystemSleeping, !isTerminating, powerOffState == nil, !isRunningHeadphoneTest else { return }
        if let commonConnectionRecoveryAddress, commonConnectionRecoveryAddress != address { clearCommonConnectionRecovery() }
        guard commonConnectionRecoveryAddress == nil else { return }
        if commonConnectionHoldAddress == address, let wasConnected = commonConnectionFailureWasConnected {
            let connected = device?.isClassicConnected() ?? isDeviceConnected
            if isDeviceConnected != connected { isDeviceConnected = connected }
            if !wasConnected, connected {
                clearCommonConnectionRecovery()
                cancelScheduledRetry(resetAttempts: true)
            } else {
                commonConnectionFailureWasConnected = connected
            }
        }
        guard !automatically || commonConnectionHoldAddress != address else { return }
        guard classicConnectionID == nil else { return }
        guard canRecoverDeviceAction else { return }
        if let transition = multipointTransition, !transition.isFinished || (transition.phase == .failed && multipointConnection != nil && !isReady) {
            if shouldOpenLink, transition.phase == .recovering, retryWorkItem == nil,
               channel == nil {
                #if DEBUG
                guard bleTransport == nil else { return }
                #endif
                scheduleMultipointRecovery()
            }
            return
        }
        guard connectionTransition?.phase != .failed, connectionTransition?.phase != .pairingRequired else { return }
        if hasOpenControlTransport {
            if !isDeviceConnected { isDeviceConnected = true }
            return
        }
        #if DEBUG
        guard preparingBLETransport == nil else { return }
        if let bleTransport {
            guard !isDeviceConnected, bleTransport.shouldCancelAutomaticConnection,
                  bleTransport.isWaitingForConnection, device?.isClassicConnected() == true else { return }
            closeSonyLink()
        }
        if isSimulated, pairedDeviceInventory == nil {
            if !isDeviceConnected {
                finishUnavailableRefresh(.disconnected)
            } else if shouldOpenLink, stage == .idle {
                if deviceActionTransition?.phase == .failed { deviceActionRecoveryAttempts += 1 }
                beginHandshake()
            }
            return
        }
        #endif
        if connectionTransition?.phase == .recovering || recoveryUsesBLE != nil { return }
        guard isBluetoothInitialized else {
            if !automatically { refreshAfterBluetoothInitialization = true }
            start()
            return
        }
        let paired = pairedDevices(automatically: automatically)
        let supported = paired.filter {
            acceptsDeviceAddress($0.addressString ?? "") && (SonyDeviceModel(name: $0.name ?? "") != .unknown || verifiedIdentity(for: $0) != nil)
        }
        let match: (any SonyBluetoothDevice)?
        if connectionTransition.map({ !$0.isFinished || $0.phase == .failed }) == true, let transitionAddress {
            match = supported.first(where: { Self.normalizedAddress($0.addressString ?? "") == Self.normalizedAddress(transitionAddress) })
                ?? transitionDevice.flatMap { acceptsDeviceAddress($0.addressString ?? "") ? $0 : nil }
        } else {
            match = supported.first(where: { verifiedIdentity(for: $0) != nil })
                ?? supported.first(where: { Self.normalizedAddress($0.addressString ?? "") == address && $0.isClassicConnected() })
                ?? supported.first(where: { $0.isClassicConnected() }) ?? supported.first
        }
        guard let match else {
            finishUnavailableRefresh(.failed(String(localized: "Pair your Sony headphones in Bluetooth settings")))
            device = nil
            let unavailableAddress = pinnedAddress ?? ""
            if address != unavailableAddress { address = unavailableAddress }
            return
        }
        if !address.isEmpty, address != Self.normalizedAddress(match.addressString ?? "") { closeSonyLink() }
        device = match
        let name = match.name ?? String(localized: "Sony headphones")
        if deviceName != name { deviceName = name }
        let matchedAddress = Self.normalizedAddress(match.addressString ?? "")
        if address != matchedAddress { address = matchedAddress }
        let connected = match.isClassicConnected()
        if isDeviceConnected != connected { isDeviceConnected = connected }
        if !shouldOpenLink, linkState == .searching { linkState = .disconnected }
        guard isDeviceConnected else {
            if !lastReadyTransportWasBluetoothLE { retryAttempt = 0 }
            #if DEBUG
            if shouldOpenLink, nextRetryDate.map({ $0 <= Date() }) ?? true,
               openPairedBluetoothLE(for: match, automatically: automatically) { return }
            #endif
            finishUnavailableRefresh(.disconnected)
            if connectionTransition?.phase == .recovering { scheduleRetry() }
            return
        }
        if shouldOpenLink, channel == nil, stage == .idle {
            guard nextRetryDate.map({ $0 <= Date() }) ?? true else { return }
            nextRetryDate = nil
            retrySecondsRemaining = nil
            openSonyLink(automatically: automatically)
        }
    }

    private func finishUnavailableRefresh(_ state: LinkState) {
        if stage != .idle { closeSonyLink() }
        if isDeviceConnected { isDeviceConnected = false }
        if state == .disconnected, let message = controlLinkLossMessage {
            // The headphones are gone, not their controls: show them as disconnected, not failed,
            // and reopen the controls as soon as they reconnect instead of after a retry delay.
            controlLinkLossMessage = nil
            if lastErrorMessage == message { lastErrorMessage = nil }
            cancelScheduledRetry(resetAttempts: true)
        }
        if linkState != state { linkState = state }
    }

    @discardableResult
    func beginLegacyOptimizer() -> Bool {
        if legacyOptimizerTransition != nil { return true }
        guard legacyOptimizerUnavailableReason == nil, let inquiry = legacyOptimizer.inquiry else { return false }
        cancelScheduledRetry(resetAttempts: true)
        legacyOptimizer = SonyLegacyOptimizer(inquiry: inquiry)
        legacyOptimizerTransition = SonyLegacyOptimizerTransition(session: controlSession, inquiry: inquiry)
        advanceLegacyOptimizer()
        return true
    }

    func startLegacyOptimizer(id: UUID) {
        guard legacyOptimizerTransition?.id == id, canStartLegacyOptimizer,
              legacyOptimizerTransition?.start(model: legacyOptimizer) == true else { return }
        advanceLegacyOptimizer()
    }

    func cancelLegacyOptimizer(id: UUID) {
        guard legacyOptimizerTransition?.id == id else { return }
        let pendingQuery = commandQueue.pending.map {
            $0.type == 0x0C && legacyOptimizerTransition?.initialQueries.contains($0.payload) == true
        } ?? false
        legacyOptimizerTransition?.cancel(hasPendingQuery: pendingQuery)
        advanceLegacyOptimizer()
    }

    func dismissLegacyOptimizer(id: UUID) {
        guard legacyOptimizerTransition?.id == id, legacyOptimizerTransition?.canDismiss == true,
              legacyOptimizerTransition?.phase != .interrupted else { return }
        legacyOptimizerTransition = nil
        legacyOptimizerTimeoutPhase = nil
    }

    private func advanceLegacyOptimizer() {
        guard let transition = legacyOptimizerTransition else { return }
        if legacyOptimizerTimeoutPhase != transition.phase {
            legacyOptimizerTimeout?.cancel()
            legacyOptimizerTimeout = nil
            legacyOptimizerTimeoutPhase = transition.phase
        }
        if transition.waitingForReport, legacyOptimizerTimeout == nil {
            let duration = legacyOptimizer.capability.map {
                Int($0.optimizationSeconds) + Int($0.personalSeconds) + Int($0.pressureSeconds)
            } ?? 0
            let seconds = transition.phase == .running ? max(30, duration + 15) : 8
            let timeout = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlSession == transition.session,
                          self.legacyOptimizerTransition?.id == transition.id,
                          self.legacyOptimizerTransition?.phase == transition.phase else { return }
                    self.finishLegacyOptimizerTimeout()
                }
            }
            legacyOptimizerTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: timeout)
        }
        guard transition.session == controlSession, isReady, commandQueue.pending == nil else { return }
        if let payload = transition.expectedPayload, !transition.commandTransmitted {
            send(payload)
        } else if let query = transition.pendingQueries.first {
            send(query)
        }
    }

    private func finishLegacyOptimizerTimeout() {
        if commandQueue.pending != nil, transmittedFrame == nil {
            fail(String(localized: "The optimizer command could not be confirmed. Its outcome is unknown."))
            return
        }
        legacyOptimizerTransition?.timeout()
        advanceLegacyOptimizer()
    }

    private func receiveLegacyOptimizer(_ payload: [UInt8]) -> Bool {
        guard let inquiry = legacyOptimizer.inquiry, inquiry.generation == protocolInformation?.generation,
              payload.count >= 2, payload[1] == inquiry.type, [0x81, 0x83, 0x85, 0x87, 0x89].contains(payload[0]) else { return false }
        guard legacyOptimizerTransition?.accepts(payload, session: controlSession, transmissionOrdinal: receivedTransmissionOrdinal ?? .max) == true else { return true }
        var updated = legacyOptimizer
        guard updated.update(payload) else { return true }
        let superseded = legacyOptimizerTransition?.isSupersededStatusResponse(payload) == true
        legacyOptimizerTransition?.receive(payload, model: updated)
        if !superseded { legacyOptimizer = updated }
        advanceLegacyOptimizer()
        return true
    }

    #if DEBUG
    private func simulateLegacyOptimizerResult() {
        guard isSimulated, simulatesSettingReplies, let transition = legacyOptimizerTransition else { return }
        guard !CommandLine.arguments.contains("--gallery-hold-test-replies") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == transition.session,
                      self.legacyOptimizerTransition?.id == transition.id,
                      self.legacyOptimizerTransition?.phase == .running else { return }
                self.dispatch([0x85, transition.inquiry.type, 0, 0x11], type: 0x0C)
            }
        }
    }
    #endif

    @discardableResult
    func beginHeadGesturePractice() -> Bool {
        if headGesturePracticeTransition != nil { return true }
        guard headGesturePracticeUnavailableReason == nil else { return false }
        cancelScheduledRetry(resetAttempts: true)
        headGesturePractice.resetGestureEvents()
        headGesturePracticeTransition = SonyHeadGesturePracticeTransition(session: controlSession)
        advanceHeadGesturePractice()
        return true
    }

    func startHeadGesturePractice(id: UUID) {
        guard headGesturePracticeTransition?.id == id, canStartHeadGesturePractice,
              headGesturePracticeTransition?.start(model: headGesturePractice) == true else { return }
        advanceHeadGesturePractice()
    }

    func cancelHeadGesturePractice(id: UUID, dismissWhenFinished: Bool = false) {
        guard headGesturePracticeTransition?.id == id else { return }
        headGesturePracticeTransition?.cancel(dismissWhenFinished: dismissWhenFinished)
        advanceHeadGesturePractice()
    }

    func dismissHeadGesturePractice(id: UUID) {
        guard headGesturePracticeTransition?.id == id, headGesturePracticeTransition?.canDismiss == true,
              headGesturePracticeTransition?.phase != .interrupted else { return }
        headGesturePracticeTransition = nil
        headGesturePracticeTimeoutPhase = nil
    }

    private func advanceHeadGesturePractice() {
        guard let transition = headGesturePracticeTransition else { return }
        let changed = headGesturePracticeTimeoutPhase != transition.phase
        if changed {
            headGesturePracticeTimeout?.cancel()
            headGesturePracticeTimeout = nil
            headGesturePracticeTimeoutPhase = transition.phase
        }
        if transition.dismissWhenFinished, transition.phase == .finished {
            dismissHeadGesturePractice(id: transition.id)
            return
        }
        if transition.waitingForReport, headGesturePracticeTimeout == nil {
            let timeout = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlSession == transition.session,
                          self.headGesturePracticeTransition?.id == transition.id,
                          self.headGesturePracticeTransition?.phase == transition.phase else { return }
                    self.finishHeadGesturePracticeTimeout()
                }
            }
            headGesturePracticeTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
        }
        guard transition.session == controlSession, isReady else { return }
        if changed, transition.phase == .checking { send(SonyHeadGesturePractice.queryPayload) }
        if let payload = headGesturePracticeTransition?.expectedPayload,
           headGesturePracticeTransition?.commandTransmitted == false, commandQueue.pending == nil { send(payload) }
    }

    private func finishHeadGesturePracticeTimeout() {
        let phase = headGesturePracticeTransition.map { String(describing: $0.phase) } ?? "none"
        Self.logger.notice("Head-gesture practice timeout; session=\(self.controlSession) phase=\(phase, privacy: .public)")
        if commandQueue.pending != nil, transmittedFrame == nil {
            fail(String(localized: "The practice command could not be confirmed. Its outcome is unknown."))
            return
        }
        headGesturePracticeTransition?.timeout()
        advanceHeadGesturePractice()
    }

    private func receiveHeadGesturePractice(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[1] == 0x10, [0xF3, 0xF5, 0xF9].contains(payload[0]) else { return false }
        if !isPracticingHeadGestures, payload[0] == 0xF5 {
            headGesturePractice.update(payload)
            return true
        }
        let owned = headGesturePracticeTransition?.accepts(payload, session: controlSession, transmissionOrdinal: receivedTransmissionOrdinal ?? .max) == true
        let parsed = owned && headGesturePractice.update(payload)
        let phase = headGesturePracticeTransition.map { String(describing: $0.phase) } ?? "none"
        let bytes = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
        Self.logger.notice("Head-gesture practice RX; session=\(self.controlSession) phase=\(phase, privacy: .public) owned=\(owned) valid=\(parsed) payload=\(bytes, privacy: .private)")
        guard parsed else { return true }
        headGesturePracticeTransition?.receive(payload, model: headGesturePractice)
        advanceHeadGesturePractice()
        return true
    }

    #if DEBUG
    private func simulateHeadGesturePracticeEvents() {
        guard isSimulated, simulatesSettingReplies, let transition = headGesturePracticeTransition else { return }
        var gestures = [SonyHeadGesturePractice.Gesture.nod, .shake]
        guard !CommandLine.arguments.contains("--gallery-hold-test-replies") else { return }
        if CommandLine.arguments.contains("--head-gesture-practice-success") { gestures += [.shake, .shake] }
        for (index, gesture) in gestures.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index + 1) * 0.3) { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlSession == transition.session, self.headGesturePracticeTransition?.id == transition.id,
                          self.headGesturePracticeTransition?.phase == .practicing else { return }
                    self.dispatch([0xF9, 0x10, gesture.rawValue], type: 0x0C)
                }
            }
        }
    }
    #endif

    @discardableResult
    func beginEarTipFit() -> Bool {
        if earTipFitTransition != nil { return true }
        guard earTipFitUnavailableReason == nil else { return false }
        cancelScheduledRetry(resetAttempts: true)
        earTipFit.resetMeasurement()
        earTipFitTransition = SonyEarTipFitTransition(session: controlSession, supportsEarpieceSelection: earTipFit.supportsEarpieceSelection)
        advanceEarTipFit()
        return true
    }

    func startEarTipFit(id: UUID) {
        guard earTipFitTransition?.id == id, canStartEarTipFit,
              earTipFitTransition?.start(model: earTipFit) == true else { return }
        advanceEarTipFit()
    }

    var canStartWearingPositionCheck: Bool {
        systemControlContextIsAvailable && hasCurrentTable2Capabilities
            && wearingPosition.duration != nil && wearingPosition.available == true && !wearingPositionTimedOut
    }

    func startWearingPositionCheck() {
        guard canStartWearingPositionCheck else { return }
        wearingPositionResult = nil
        checkingWearingPosition = true
        send(SonyWearingPosition.startPayload, type: SonyWearingPosition.frameType)
    }

    private func beginWearingPositionCheck() {
        guard checkingWearingPosition, let duration = wearingPosition.duration else { return }
        let ordinal = completedTransmissionOrdinal
        wearingPositionOrdinal = ordinal
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.wearingPositionOrdinal == ordinal else { return }
                self.wearingPositionTimedOut = true
                self.finishWearingPositionCheck()
            }
        }
        wearingPositionTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + max(8, Double(duration) + 5), execute: timeout)
    }

    private func finishWearingPositionCheck() {
        wearingPositionTimeout?.cancel()
        wearingPositionTimeout = nil
        wearingPositionOrdinal = nil
        checkingWearingPosition = false
    }

    private func resetWearingPosition(supportedFunctions: Set<UInt8> = []) {
        finishWearingPositionCheck()
        wearingPositionResult = nil
        wearingPositionTimedOut = false
        wearingPosition = SonyWearingPosition(supportedFunctions2: supportedFunctions)
    }

    private func receiveWearingPosition(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2 else { return false }
        let header = Array(payload.prefix(2))
        guard [[0xF1, 7], [0xF3, 8], [0xF5, 8], [0xF9, 8]].contains(header) else { return false }
        guard hasCurrentTable2Capabilities, wearingPosition.isSupported else { return true }
        if header == [0xF9, 8] {
            guard checkingWearingPosition, receivedAfter(wearingPositionOrdinal),
                  let result = SonyWearingPosition.decodeResult(payload) else { return true }
            wearingPositionResult = result
            finishWearingPositionCheck()
        } else {
            var updated = wearingPosition
            guard updated.update(payload) else { return true }
            if payload[0] == 0xF5 {
                _ = consumeDiscoveryRead(SonyWearingPosition.statusQuery, type: SonyWearingPosition.frameType)
            } else {
                guard consumeDiscoveryRead([payload[0] - 1, payload[1]], type: SonyWearingPosition.frameType) else { return true }
            }
            wearingPosition = updated
        }
        return true
    }

    func cancelEarTipFit(id: UUID, dismissWhenFinished: Bool = false) {
        guard earTipFitTransition?.id == id else { return }
        earTipFitTransition?.cancel(dismissWhenFinished: dismissWhenFinished)
        advanceEarTipFit()
    }

    func prepareEarTipFitAgain(id: UUID) {
        guard earTipFitTransition?.id == id else { return }
        earTipFitTransition?.prepareAgain()
        advanceEarTipFit()
    }

    func dismissEarTipFit(id: UUID) {
        guard earTipFitTransition?.id == id, earTipFitTransition?.canDismiss == true,
              earTipFitTransition?.phase != .interrupted else { return }
        earTipFitTransition = nil
        earTipFitTimeoutPhase = nil
    }

    private func clearHeadphoneTestsForExplicitConnection() -> Bool {
        guard earTipFitTransition?.canDismiss != false, headGesturePracticeTransition?.canDismiss != false,
              legacyOptimizerTransition?.canDismiss != false else { return false }
        if headphoneTestNeedsRecovery {
            closeSonyLink()
        }
        earTipFitTransition = nil
        earTipFitTimeoutPhase = nil
        headGesturePracticeTransition = nil
        headGesturePracticeTimeoutPhase = nil
        legacyOptimizerTransition = nil
        legacyOptimizerTimeoutPhase = nil
        return true
    }

    private func advanceEarTipFit() {
        guard let transition = earTipFitTransition else { return }
        if transition.shouldStartAgain, transition.session == controlSession, canStartEarTipFit {
            startEarTipFit(id: transition.id)
            return
        }
        let changed = earTipFitTimeoutPhase != transition.phase
        if changed {
            earTipFitTimeout?.cancel()
            earTipFitTimeout = nil
            earTipFitTimeoutPhase = transition.phase
        }
        if transition.dismissWhenFinished, transition.phase == .finished {
            dismissEarTipFit(id: transition.id)
            return
        }
        if transition.waitingForReport, earTipFitTimeout == nil {
            let seconds = transition.phase == .measuring ? max(30, (earTipFit.capability?.durationSeconds ?? 0) + 15) : 8
            let timeout = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlSession == transition.session,
                          self.earTipFitTransition?.id == transition.id,
                          self.earTipFitTransition?.phase == transition.phase else { return }
                    self.finishEarTipFitTimeout()
                }
            }
            earTipFitTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: timeout)
        }
        guard transition.session == controlSession, isReady else { return }
        if changed, transition.phase == .checking {
            for query in transition.initialQueries {
                send(query)
            }
        }
        if let payload = earTipFitTransition?.expectedPayload,
           earTipFitTransition?.commandTransmitted == false, commandQueue.pending == nil { send(payload) }
    }

    private func finishEarTipFitTimeout() {
        let phase = earTipFitTransition.map { String(describing: $0.phase) } ?? "none"
        let operation = earTipFit.operation.map { String(describing: $0) } ?? "none"
        Self.logger.notice("Ear-tip fit timeout; session=\(self.controlSession) phase=\(phase, privacy: .public) operation=\(operation, privacy: .public)")
        if commandQueue.pending != nil, transmittedFrame == nil {
            fail(String(localized: "The fit-test command could not be confirmed. Its outcome is unknown."))
            return
        }
        earTipFitTransition?.timeout()
        advanceEarTipFit()
    }

    private func receiveEarTipFit(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[1] == 0x06 || payload[1] == 0x07,
              [0xF1, 0xF3, 0xF5, 0xF7, 0xF9, 0xFB, 0xFD].contains(payload[0]) else { return false }
        let owned = earTipFitTransition?.accepts(payload, session: controlSession, transmissionOrdinal: receivedTransmissionOrdinal ?? .max) == true
        let parsed = owned && earTipFit.update(payload)
        let phase = earTipFitTransition.map { String(describing: $0.phase) } ?? "none"
        let bytes = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
        Self.logger.notice("Ear-tip fit RX; session=\(self.controlSession) phase=\(phase, privacy: .public) owned=\(owned) valid=\(parsed) payload=\(bytes, privacy: .private)")
        guard parsed else { return true }
        earTipFitTransition?.receive(payload, model: earTipFit)
        advanceEarTipFit()
        return true
    }

    private func receiveEarpieceSelection(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[1] == 0x07, earTipFit.supportsEarpieceSelection,
              [0xF3, 0xF5, 0xF7, 0xF9].contains(payload[0]) else { return false }
        let statusReport = payload[0] == 0xF3 || payload[0] == 0xF5
        if !statusReport, earTipFitTransition?.blocksCommands == true { return receiveEarTipFit(payload) }
        guard stage == .ready else { return true }
        let query = statusReport ? SonyEarTipFit.selectionStatusQueryPayload : SonyEarTipFit.selectionQueryPayload
        let notification = payload[0] == 0xF5 || payload[0] == 0xF9
        let read = systemReads[query]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var updated = earTipFit
        guard updated.update(payload) else { return true }
        lastSyncDate = Date()
        if notification {
            if read?.transmitted == true, receivedAfter(read?.transmissionOrdinal) {
                systemReads[query]?.isObsolete = true
            }
        } else {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true {
                if !isRunningHeadphoneTest { requestEarpieceSelection() }
                return true
            }
        }
        if notification || read?.isObsolete == false {
            earTipFit = updated
        }
        if statusReport, !notification, !isRunningHeadphoneTest { send(SonyEarTipFit.selectionQueryPayload) }
        return true
    }

    #if DEBUG
    private func simulateEarTipFitResult() {
        guard isSimulated, simulatesSettingReplies, let transition = earTipFitTransition else { return }
        guard !CommandLine.arguments.contains("--gallery-hold-test-replies") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == transition.session, self.earTipFitTransition?.id == transition.id,
                      self.earTipFitTransition?.phase == .measuring else { return }
                var result: [UInt8] = [0xFD, 0x06, 0, 1, 0xFF, 0xFF, 0xFF, 0xFF]
                if CommandLine.arguments.contains("-ui-testing"),
                   CommandLine.arguments.contains("--fit-both-good")
                    || (CommandLine.arguments.contains("--fit-retry-both-good") && self.simulatedEarTipFitResultCount > 0) {
                    result[3] = 0
                }
                self.simulatedEarTipFitResultCount += 1
                self.dispatch(result, type: 0x0C)
            }
        }
    }
    #endif

    func powerOff(expectedSession: UInt64) {
        guard expectedSession == controlSession, canPowerOff, let payload = powerOffPayload else { return }
        cancelScheduledRetry(resetAttempts: true)
        resetPlaybackReads()
        resetSoundPressureRead()
        invalidateWearingStatus()
        powerOffRequestSession = controlSession
        powerOffState = .sending
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == expectedSession, self.powerOffState == .sending else { return }
                self.fail(String(localized: "The power-off command was not acknowledged. Its outcome is unknown."))
            }
        }
        acknowledgmentTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
        send(payload, type: SonyPowerOffCommand.frameType)
    }

    private func clearPowerOffForExplicitConnection() {
        guard powerOffState != nil else { return }
        closeSonyLink()
        linkState = .disconnected
        powerOffState = nil
        powerOffRequestSession = nil
    }

    func connect() {
        guard !displayOnly, !isSystemSleeping, classicConnectionID == nil else { return }
        guard clearHeadphoneTestsForExplicitConnection() else { return }
        clearPowerOffForExplicitConnection()
        guard deviceActionTransition?.isFinished != false else { return }
        deviceActionTransition = nil
        if multipointTransition?.phase == .failed {
            multipointTransition = nil
            multipointConnection = nil
        }
        guard multipointTransition?.isFinished != false else { return }
        clearCommonConnectionRecovery()
        if (connectionTransition?.phase == .failed && (!isReady || connectionTransition?.generation == .v1)) || connectionTransition?.phase == .pairingRequired,
           transitionAddress != nil,
           connectionTransition?.retryRecovery() == true {
            cancelScheduledRetry(resetAttempts: true)
            connectionModeError = nil
            recoveryUsesBLE = nil
            if isReady {
                updateConnectionModeTimeout()
                verifyConnectionPreferenceIfNeeded()
            } else {
                scheduleRetry()
            }
            return
        }
        #if DEBUG
        if bleTransport != nil { closeSonyLink() }
        #endif
        cancelScheduledRetry(resetAttempts: true)
        if connectionTransition?.phase == .recovering || recoveryUsesBLE != nil {
            scheduleRetry()
            return
        }
        guard let device else {
            guard !isSimulated else { return }
            refresh()
            return
        }
        #if DEBUG
        if !device.isClassicConnected(), openPairedBluetoothLE(for: device) { return }
        #endif
        openClassicConnection(device, recovering: false)
    }

    #if DEBUG
    func connectBluetoothLE() {
        guard !displayOnly, !isSystemSleeping, !hasPendingManualBLEConnection else { return }
        guard clearHeadphoneTestsForExplicitConnection() else { return }
        clearPowerOffForExplicitConnection()
        guard deviceActionTransition?.isFinished != false else { return }
        deviceActionTransition = nil
        guard multipointTransition?.isFinished != false else { return }
        clearCommonConnectionRecovery()
        if let device, openPairedBluetoothLE(for: device, allowPairedBootstrap: true, explicit: true) { return }
        guard let hash = bluetoothLEHash ?? transitionHash else {
            bluetoothLEDiagnosticError = nil
            bluetoothLEError = String(localized: "Connect the headphones in Bluetooth settings, then try again.")
            return
        }
        let identifier = controlPeripheralID ?? transitionPeripheralID
        openBluetoothLE(target: .verified(hash: hash, peripheralIdentifier: identifier), model: deviceModel, explicit: true)
    }
    #endif

    func verifiedIdentity(for device: any SonyBluetoothDevice, pairedDevices: [any SonyBluetoothDevice]? = nil) -> SonyBLEIdentity.VerifiedDevice? {
        guard let savedIdentity else { return nil }
        #if ACOUPLET_PUBLIC_APIS_ONLY
        let peripheralIdentifier: UUID? = nil
        #else
        let peripheralIdentifier = SonyBLEIdentity.classicPeripheralIdentifier(for: device)
        #endif
        let advertisedModel = SonyDeviceModel(name: device.name ?? "")
        let isPaired = pairedDevices?.contains {
            $0.addressString.flatMap(SonyBLEIdentity.normalizedAddress) == savedIdentity.classicAddress
        } ?? device.isPaired()
        guard savedIdentity.matches(classicAddress: device.addressString ?? "", model: advertisedModel == .unknown ? savedIdentity.model : advertisedModel,
                                    peripheralIdentifier: peripheralIdentifier,
                                    isPaired: isPaired) else { return nil }
        return savedIdentity
    }

    func acceptsDeviceAddress(_ address: String) -> Bool {
        guard let normalized = SonyBLEIdentity.normalizedAddress(address) else { return false }
        return pinnedAddress == nil || pinnedAddress == normalized
    }

    #if DEBUG
    private func openPairedBluetoothLE(for device: any SonyBluetoothDevice, automatically: Bool = false,
                                      allowPairedBootstrap: Bool = false, explicit: Bool = false) -> Bool {
        guard connectionTransition?.generation != .v1 else { return false }
        if let identity = verifiedIdentity(for: device) {
            return openBluetoothLE(target: .verified(hash: identity.hash, peripheralIdentifier: identity.blePeripheralIdentifier),
                                   model: identity.model, automatically: automatically, explicit: explicit)
        }
        #if ACOUPLET_PUBLIC_APIS_ONLY
        return false
        #else
        guard allowPairedBootstrap,
              let target = SonyBLEIdentity.ConnectionTarget(pairedAddress: device.addressString ?? "",
            selectedAddress: address, model: deviceModel,
            peripheralIdentifier: SonyBLEIdentity.classicPeripheralIdentifier(for: device), isPaired: device.isPaired()) else { return false }
        return openBluetoothLE(target: target, model: deviceModel, automatically: automatically, explicit: explicit)
        #endif
    }

    @discardableResult
    private func openBluetoothLE(target: SonyBLEIdentity.ConnectionTarget, model: SonyDeviceModel, automatically: Bool = false, explicit: Bool = false) -> Bool {
        guard !isSystemSleeping, powerOffState == nil, !isRunningHeadphoneTest,
              connectionTransition?.generation != .v1,
              !automatically || lastReadyTransportWasBluetoothLE || isDeviceConnected else { return false }
        if automatically, deviceActionTransition?.phase == .failed {
            guard canRecoverDeviceAction else { return false }
            deviceActionRecoveryAttempts += 1
        }
        let transport = SonyBLETransport(waitForConnection: automatically && reconnectAutomatically && lastReadyTransportWasBluetoothLE
                                         && connectionTransition?.isFinished != false && recoveryUsesBLE == nil
                                         && deviceActionTransition?.phase != .failed
                                         && multipointTransition?.isFinished != false,
                                         allowsUnadvertisedGATT: explicit)
        if explicit, isReady, !usesBluetoothLE {
            preparingBLETransport = transport
            isPreparingBluetoothLE = true
            transport.onPrepared = { [weak self, weak transport] in
                guard let self, let transport, self.preparingBLETransport === transport else { return }
                self.preparingBLETransport = nil
                self.closeSonyLink()
                self.preparingBLETransport = transport
                self.isPreparingBluetoothLE = true
                self.linkState = .opening
                let promote = { [weak self, weak transport] in
                    guard let self, let transport, self.preparingBLETransport === transport else { return }
                    self.preparingBLETransport = nil
                    self.isPreparingBluetoothLE = false
                    self.activateBluetoothLE(transport, target: target)
                    transport.continueSetup()
                }
                if self.rfcommCloseCompletion.wait(timeout: .now()) == .success { promote() }
                else { self.rfcommCloseCompletion.notify(queue: .main) { promote() } }
            }
            recordDiagnostic("LE eligibility check; preserving Classic controls")
        } else {
            closeSonyLink()
            activateBluetoothLE(transport, target: target)
        }
        recordDiagnostic("transport=Bluetooth LE; automatic=\(automatically); preflight=\(isPreparingBluetoothLE)")
        bluetoothLEError = nil
        bluetoothLEDiagnosticError = nil
        transport.onDiagnostic = { [weak self, weak transport] message in
            guard let self, let transport, self.bleTransport === transport || self.preparingBLETransport === transport else { return }
            self.recordDiagnostic(message)
        }
        transport.onReady = { [weak self, weak transport] identifier, name in
            guard let self, let transport, self.bleTransport === transport else { return }
            if let pairedName = self.device?.name, !pairedName.isEmpty {
                self.deviceName = pairedName
            } else if let name = SonyBLETransport.matchingName(peripheralName: name, advertisedName: nil, model: model) {
                self.deviceName = name
            }
            self.controlPeripheralID = identifier
            self.isDeviceConnected = true
            self.beginHandshake()
        }
        transport.onData = { [weak self, weak transport] data in
            guard let self, let transport, self.bleTransport === transport else { return }
            self.receive(data)
        }
        transport.onDisconnect = { [weak self, weak transport] message in
            guard let self, let transport, self.bleTransport === transport || self.preparingBLETransport === transport else { return }
            let wasPreparing = self.preparingBLETransport === transport
            if wasPreparing {
                self.preparingBLETransport = nil
                self.isPreparingBluetoothLE = false
            } else {
                self.isDeviceConnected = self.device?.isClassicConnected() ?? false
            }
            let issue = message ?? String(localized: "The headphone controls disconnected.")
            self.bluetoothLEError = issue
            self.bluetoothLEDiagnosticError = transport.diagnosticError ?? issue
            self.recordDiagnostic("LE disconnected; \(self.bluetoothLEDiagnosticError ?? issue)", failure: true)
            if !wasPreparing || !self.isReady { self.fail(issue) }
        }
        #if DEBUG
        if isSimulated {
            transport.simulateWaitingForConnection()
            return true
        }
        #endif
        transport.start(model: model, target: target)
        return true
    }

    private func activateBluetoothLE(_ transport: SonyBLETransport, target: SonyBLEIdentity.ConnectionTarget) {
        bleTransport = transport
        expectedBLEIdentity = target
        usesBluetoothLE = true
        linkState = .opening
        lastErrorMessage = nil
    }

    func cancelBluetoothLEPreparation() {
        guard let transport = preparingBLETransport else { return }
        preparingBLETransport = nil
        isPreparingBluetoothLE = false
        transport.stop()
        if !isReady {
            linkState = .disconnected
            connect()
        }
    }
    #endif

    func setConnectionMode(_ mode: SonyConnectionMode) {
        guard mode != connectionMode else { return }
        if let reason = connectionModeUnavailableReason(mode) {
            connectionModeError = reason
            return
        }
        guard let original = connectionMode, let supported = supportedConnectionModes,
              let generation = protocolInformation?.generation,
              let transition = SonyConnectionTransition(original: original, target: mode, supportedModes: supported,
                                                        session: controlSession, generation: generation,
                                                        connectionModeInquiryType: audioFeatures.connectionModeInquiryType ?? 0x05) else { return }
        multipointTransition = nil
        multipointConnection = nil
        connectionModeTimeout?.cancel()
        connectionModeTimeout = nil
        connectionModeError = nil
        connectionRequestID = UUID()
        connectionTransmissionOrdinal = nil
        lastConnectionModeChangeID = connectionRequestID
        invalidateSoundPressureReading()
        connectionTransition = transition
        transitionDevice = device
        transitionAddress = address
        transitionHash = bluetoothLEHash
        transitionPeripheralID = controlPeripheralID
        transitionModel = deviceModel
        transitionControlAddresses = controlAddresses
        transitionControlAddresses.insert(Self.normalizedAddress(address))
        recoveryUsesBLE = nil
        recoveryClassicAddress = address
        retryAttempt = 0
        send(transition.requestPayload)
    }

    func retryConnectionModeChange(expectedRequestID: UUID) -> Bool {
        guard !isSystemSleeping, powerOffState == nil, !isRunningHeadphoneTest,
              connectionRequestID == expectedRequestID, lastConnectionModeChangeID == expectedRequestID,
              connectionTransition?.phase == .failed, connectionTransition?.retryRecovery() == true else { return false }
        cancelScheduledRetry(resetAttempts: true)
        connectionModeError = nil
        recoveryUsesBLE = nil
        if isReady {
            updateConnectionModeTimeout()
            verifyConnectionPreferenceIfNeeded()
        } else {
            scheduleRetry()
        }
        return true
    }

    func refreshDevices() {
        guard canRefreshDevices else { return }
        sourceTransition = nil
        deviceActionTransition = nil
        for payload in multipoint.queryPayloads { send(payload, type: 0x0E) }
        for payload in linkAutoSwitch.queryPayloads { send(payload, type: 0x0E) }
    }

    var canSetMusicHandover: Bool {
        musicHandoverWriteContextIsAvailable
            && pendingChanges[.musicHandover] == nil && unconfirmedChanges[.musicHandover] == nil
    }

    private var musicHandoverWriteContextIsAvailable: Bool {
        systemControlContextIsAvailable && hasCurrentTable2Capabilities && multipoint.musicHandoverEnabled != nil
    }

    func setMusicHandover(_ enabled: Bool) {
        guard canSetMusicHandover, multipoint.musicHandoverEnabled != enabled,
              let payload = multipoint.musicHandoverSetPayload(enabled) else { return }
        sendSetting(payload, setting: .musicHandover, type: 0x0E)
    }

    private func receiveMusicHandover(_ payload: [UInt8]) -> Bool {
        guard payload.prefix(2) == [0x37, 0x03] || payload.prefix(2) == [0x39, 0x03] else { return false }
        guard hasCurrentTable2Capabilities else { return true }
        var updated = multipoint
        guard updated.update(payload) else { return true }
        let isReadback = payload[0] == 0x37
        if isReadback {
            guard receivedAfter(musicHandoverReadOrdinal) else { return true }
            musicHandoverReadOrdinal = nil
        }
        if let writeOrdinal = settingTransmissionOrdinals[.musicHandover], !receivedAfter(writeOrdinal) { return true }
        musicHandoverReadOrdinal = nil
        multipoint = updated
        lastSyncDate = Date()
        confirmSetting(.musicHandover, value: [payload[2]])
        if isReadback, pendingChanges[.musicHandover] == nil, unconfirmedChanges[.musicHandover] != nil {
            unconfirmedChanges[.musicHandover] = nil
            settingTransmissionOrdinals[.musicHandover] = nil
        }
        return true
    }

    private func receiveLEAudioRestriction(_ payload: [UInt8], type: UInt8) -> Bool {
        guard let response = leAudioRestrictions.readQuery(for: payload, frameType: type) else { return false }
        var updated = leAudioRestrictions
        guard updated.update(payload, frameType: type) else { return true }
        let ownsRead = consumeDiscoveryRead(response.query, type: type)
        guard response.notification || ownsRead else { return true }
        if updated != leAudioRestrictions { leAudioRestrictions = updated }
        lastSyncDate = Date()
        return true
    }

    private func receiveLinkAutoSwitch(_ payload: [UInt8]) -> Bool {
        guard table2CapabilitiesSession == controlSession, let query = linkAutoSwitch.readQuery(for: payload) else { return false }
        var updated = linkAutoSwitch
        guard updated.update(payload) else { return true }
        let ownsRead = consumeDiscoveryRead(query, type: 0x0E)
        guard payload[0] == 0xF5 || payload[0] == 0xF9 || ownsRead else { return true }
        if linkAutoSwitch != updated { linkAutoSwitch = updated }
        lastSyncDate = Date()
        return true
    }

    var canSetMicrophoneOperation: Bool {
        systemControlContextIsAvailable && hasCurrentTable2Capabilities && microphoneOperation.available == true
            && microphoneOperation.parameterValue != nil
            && pendingChanges[.microphoneOperation] == nil && unconfirmedChanges[.microphoneOperation] == nil
    }

    func setMicrophoneOperation(gesture: Bool? = nil, tone: Bool? = nil) {
        guard canSetMicrophoneOperation, let current = microphoneOperation.parameterValue,
              let payload = microphoneOperation.setPayload(gesture: gesture, tone: tone),
              Array(payload.dropFirst(2)) != current else { return }
        microphoneOperationWriteBaseline = current
        sendSetting(payload, setting: .microphoneOperation, type: 0x0E)
    }

    private func microphoneOperationWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        systemControlContextIsAvailable && hasCurrentTable2Capabilities && microphoneOperation.available == true
            && microphoneOperation.parameterValue == microphoneOperationWriteBaseline
            && pendingChanges[.microphoneOperation] == settingValue(payload, setting: .microphoneOperation)
    }

    private func receiveMicrophoneOperation(_ payload: [UInt8]) -> Bool {
        guard let response = SonyMicrophoneOperation.readQuery(for: payload) else { return false }
        guard hasCurrentTable2Capabilities, microphoneOperation.isSupported else { return true }
        let query = response.query
        let key: [UInt8] = [0x0E] + query
        let read = response.notification ? nil : systemReads[key]
        if !response.notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var updated = microphoneOperation
        guard updated.update(payload) else { return true }
        let setting = Setting.microphoneOperation
        if response.notification {
            if systemReads[key]?.transmitted == true, receivedAfter(systemReads[key]?.transmissionOrdinal) {
                systemReads[key]?.isObsolete = true
            }
        } else {
            systemReads.removeValue(forKey: key)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query, type: 0x0E)
                return true
            }
        }
        microphoneOperation = updated
        lastSyncDate = Date()
        clearSystemReadError(setting)
        guard query == SonyMicrophoneOperation.parameterQuery, let value = updated.parameterValue else { return true }
        if response.notification || (read?.requestID != nil && read?.requestID == settingRequests[setting]) {
            confirmSetting(setting, value: value)
        }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
           response.notification || read?.requestID != nil || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if let read, pendingChanges[setting] != nil, read.requestID != settingRequests[setting] { send(query, type: 0x0E) }
        return true
    }

    var canSetLegacyPairingMode: Bool {
        guard let pairingMode = multipoint.pairingMode else { return false }
        return canRefreshDevices && leAudioUnavailableReason(.pairedDevices) == nil
            && pendingChanges.isEmpty && pendingPlaybackCommand == nil && !isEqualizerUpdatePending
            && !isApplyingChange && ambientWorkItem == nil && multipoint.legacyPairingModePayload(!pairingMode) != nil
    }

    func setLegacyPairingMode(_ enabled: Bool) {
        guard canSetLegacyPairingMode, let payload = multipoint.legacyPairingModePayload(enabled) else { return }
        legacyPairingModeError = nil
        legacyPairingModeRequest = enabled
        send(payload, type: 0x0E)
    }

    private func finishLegacyPairingMode(error: String? = nil) {
        legacyPairingModeTimeout?.cancel()
        legacyPairingModeTimeout = nil
        legacyPairingModeTransmissionOrdinal = nil
        legacyPairingModeRequest = nil
        legacyPairingModeError = error
    }

    func changeDeviceConnection(_ action: SonyPeripheralAction, device: SonyMultipointDevice) {
        guard deviceActionUnavailableReason(action, device: device) == nil,
              let transition = SonyDeviceActionTransition(action: action, targetAddress: device.address, model: multipoint, session: controlSession) else { return }
        clearFinishedConnectionChange()
        sourceTransition = nil
        invalidateSoundPressureReading()
        deviceActionRecoveryAttempts = 0
        deviceActionTransmissionOrdinal = nil
        deviceActionTransition = transition
        advanceDeviceActionTransition()
    }

    private func advanceDeviceActionTransition() {
        if deviceActionTransition?.phase == .queued, inventoryRead != nil { return }
        if deviceActionTransition?.isFinished == true {
            deviceActionTimeout?.cancel()
            deviceActionTimeout = nil
        } else if let payload = deviceActionTransition?.expectedPayload {
            send(payload, type: 0x0E)
        }
    }

    private func beginDeviceActionConfirmation(_ frame: SonyFrame) {
        guard frame.type == 0x0E,
              deviceActionTransition?.commandTransmitted(frame.payload, model: multipoint, session: controlSession) == true,
              deviceActionTransition?.phase == .awaitingResult, let request = deviceActionTransition?.requestID else { return }
        deviceActionTransmissionOrdinal = completedTransmissionOrdinal
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.deviceActionTransition?.requestID == request else { return }
                self.finishDeviceActionTimeout()
            }
        }
        deviceActionTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timeout)
    }

    private func finishDeviceActionTimeout() {
        guard deviceActionTransition?.timeout() == true else { return }
        deviceActionTimeout?.cancel()
        deviceActionTimeout = nil
        send([0x36, deviceActionTransition!.inventoryInquiryType], type: 0x0E)
    }

    private var canRecoverDeviceAction: Bool {
        deviceActionTransition?.phase != .failed || isReady
            || (deviceActionTransition?.action == .connect && deviceActionRecoveryAttempts < 2)
    }

    func setMultipointEnabled(_ enabled: Bool) {
        guard multipointUnavailableReason == nil,
              let transition = SonyMultipointTransition(enabled: enabled, model: systemFeatures, session: controlSession) else { return }
        clearFinishedConnectionChange()
        multipointConnection = MultipointConnection(device: device, address: address, model: deviceModel,
            hash: bluetoothLEHash, peripheralID: controlPeripheralID, usesBLE: usesBluetoothLE,
            controlAddresses: controlAddresses.union([Self.normalizedAddress(address)]))
        multipointRecoveryAttempts = 0
        invalidateSoundPressureReading()
        multipointTransition = transition
        multipointTransmissionOrdinal = nil
        advanceMultipointTransition()
    }

    func respondToMultipointAlert(_ alert: SonyConnectionAlert, action: SonyConnectionAlertAction?, confirmsSoundQualityWarning: Bool = false) {
        guard isReady, multipointTransition?.session == controlSession else { return }
        if let action {
            guard multipointTransition?.respond(to: alert, action: action, confirmsSoundQualityWarning: confirmsSoundQualityWarning) != nil else { return }
        } else {
            guard multipointTransition?.acknowledge(alert) == true else { return }
        }
        advanceMultipointTransition()
    }

    var canCheckMultipointChange: Bool {
        powerOffState == nil && !isRunningHeadphoneTest && multipointTransition?.canRetryRecovery == true && multipointConnection != nil && commandQueue.pending == nil
            && deviceActionTransition?.isFinished != false
            && pendingChanges.isEmpty && (equalizerRead == nil || equalizerRead?.timedOut == true)
            && pendingInboundAcknowledgments == 0 && (inventoryRead == nil || inventoryRead?.timedOut == true)
    }

    func checkMultipointChange() {
        guard canCheckMultipointChange, multipointTransition?.retryRecovery() == true else { return }
        multipointRecoveryAttempts = 0
        updateMultipointTimeout()
        if isReady {
            guard matchesMultipointConnection else {
                finishMultipointRecovery(String(localized: "The connected headphones do not match the pending change."))
                return
            }
            if multipointReadbacks.isEmpty, playbackReads.isEmpty, queuedPlaybackQueries.isEmpty, soundPressureRead == nil {
                beginHandshake(reusingConnection: true)
            } else {
                closeSonyLink()
                linkState = .disconnected
                scheduleMultipointRecovery()
            }
        } else {
            scheduleMultipointRecovery()
        }
    }

    private var matchesMultipointConnection: Bool {
        guard let connection = multipointConnection, deviceModel == connection.model,
              usesBluetoothLE == connection.usesBLE,
              Self.normalizedAddress(address) == Self.normalizedAddress(connection.address) else { return false }
        if let hash = connection.hash, bluetoothLEHash != hash { return false }
        return !connection.usesBLE || controlPeripheralID == connection.peripheralID
    }

    private func advanceMultipointTransition() {
        updateMultipointTimeout()
        if let payload = multipointTransition?.expectedPayload { send(payload) }
    }

    private func updateMultipointTimeout() {
        guard let transition = multipointTransition else { return }
        if !isSystemSleeping, transition.phase == .recovering, multipointTimeoutID != nil, multipointTimeoutPhase == .recovering { return }
        multipointTimeout?.cancel()
        multipointTimeout = nil
        multipointTimeoutID = nil
        multipointTimeoutPhase = nil
        if transition.phase == .failed, !transition.canRetryRecovery { multipointConnection = nil }
        guard !isSystemSleeping, transition.phase == .awaitingResponse || transition.phase == .verifying || transition.phase == .recovering else { return }
        let identifier = UUID()
        multipointTimeoutID = identifier
        multipointTimeoutPhase = transition.phase
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.multipointTimeoutID == identifier,
                      self.multipointTransition?.requestID == transition.requestID,
                      self.multipointTransition?.phase == transition.phase else { return }
                self.multipointTimeout = nil
                self.multipointTimeoutID = nil
                self.multipointTimeoutPhase = nil
                if transition.phase == .recovering {
                    self.finishMultipointRecovery(String(localized: "Controls could not reconnect to check the multipoint setting."))
                } else {
                    if self.multipointTransition?.timeout() == true { self.advanceMultipointTransition() }
                }
            }
        }
        multipointTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + (transition.phase == .recovering ? 30 : 10), execute: timeout)
    }

    private func beginMultipointConfirmation(_ frame: SonyFrame) {
        guard frame.type == 0x0C, systemReads[frame.payload] == nil else { return }
        if frame.payload.first == 0x98, multipointTransition?.expectedPayload == frame.payload {
            Self.logger.notice("Multipoint alert reply TX; session=\(self.controlSession) format=\(frame.payload[1]) message=\(frame.payload[2]) action=\(frame.payload[3])")
        }
        let advanced = multipointTransition?.commandTransmitted(frame.payload, model: systemFeatures, session: controlSession) == true
        if advanced { multipointTransmissionOrdinal = completedTransmissionOrdinal }
        if multipointTransition?.isFinished == false, frame.payload.count >= 2,
           [0xD8, 0xD6].contains(frame.payload[0]), frame.payload[1] == systemFeatures.multipointSlot {
            let setting = frame.payload[0] == 0xD8
            let enabled = setting ? frame.payload.last == (systemFeatures.generation == .v1 ? 1 : 0) : multipointTransition?.targetEnabled == true
            Self.logger.notice("Multipoint TX; session=\(self.controlSession) setter=\(setting) slot=\(frame.payload[1]) target_enabled=\(enabled) phase=\(self.multipointTransition?.diagnosticPhase ?? "none", privacy: .public)")
        }
        if frame.payload.count == 2, frame.payload[0] == 0xD6,
           frame.payload[1] == systemFeatures.multipointSlot {
            multipointQueuedReadSlot = nil
            let owner = advanced && multipointTransition?.phase == .verifying ? multipointTransition?.requestID : nil
            multipointReadbacks.append((frame.payload[1], owner, completedTransmissionOrdinal))
        }
        if advanced { advanceMultipointTransition() }
        #if DEBUG
        if isSimulated, simulatesSettingReplies, let slot = systemFeatures.multipointSlot {
            let reply: [UInt8]
            if frame.payload == multipointTransition?.requestPayload {
                reply = [0x99, 0x00, 0x07, 0x01]
            } else if frame.payload == [0x98, 0x00, 0x07, 0x01], let target = multipointTransition?.targetEnabled {
                if target {
                    reply = [0x99, 0x00, 0x70, 0x01]
                } else {
                    simulatedMultipointEnabled = false
                    reply = [0xD9, slot, 0, 1]
                }
            } else if frame.payload == [0x98, 0x00, 0x70, 0x01], multipointTransition?.targetEnabled == true {
                simulatedMultipointEnabled = true
                reply = [0xD9, slot, 0, 0]
            } else if frame.payload == [0xD6, slot] {
                reply = [0xD7, slot, 0, simulatedMultipointEnabled ? 0 : 1]
            } else { return }
            let session = controlSession
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.controlSession == session else { return }
                self.dispatch(reply, type: 0x0C)
            }
        }
        #endif
    }

    private func receiveMultipointSetting(_ payload: [UInt8]) {
        if multipointTransition?.isFinished == false, payload.count >= 2,
           [0xD7, 0xD9].contains(payload[0]), payload[1] == systemFeatures.multipointSlot {
            let read = multipointReadbacks.first { $0.slot == payload[1] }
            let owned = payload[0] == 0xD7 && read?.request != nil && read?.request == multipointTransition?.requestID
            let enabled = systemFeatures.multipoint?.enabled.map { $0 ? 1 : 0 } ?? -1
            Self.logger.notice("Multipoint RX; session=\(self.controlSession) notification=\(payload[0] == 0xD9) slot=\(payload[1]) enabled=\(enabled) owned=\(owned) phase=\(self.multipointTransition?.diagnosticPhase ?? "none", privacy: .public)")
        }
        if payload.first == 0xD1, isReady, multipointTransition?.phase == .recovering,
           systemFeatures.multipointSlot != nil {
            guard matchesMultipointConnection else {
                finishMultipointRecovery(String(localized: "The connected headphones do not match the pending change."))
                return
            }
            if multipointTransition?.controlReady(model: systemFeatures, session: controlSession) == true {
                advanceMultipointTransition()
            }
        }
        if payload.count >= 2, payload[0] == 0xD7,
           let index = multipointReadbacks.firstIndex(where: { $0.slot == payload[1] }),
           receivedAfter(multipointReadbacks[index].transmissionOrdinal) {
            let read = multipointReadbacks.remove(at: index)
            if multipointTransition?.receiveReadback(payload, model: systemFeatures, session: controlSession,
                readbackOwned: read.request != nil && read.request == multipointTransition?.requestID) == true {
                updateMultipointTimeout()
            }
        }
        if payload.count == 4, payload[0] == 0xD9, payload[1] == multipointTransition?.slot,
           receivedAfter(multipointTransmissionOrdinal),
           systemFeatures.multipoint?.enabled == multipointTransition?.targetEnabled,
           multipointTransition?.requestReadback(model: systemFeatures, session: controlSession) == true {
            advanceMultipointTransition()
        }
    }

    private func scheduleMultipointRecovery() {
        guard !isSystemSleeping, powerOffState == nil, !isRunningHeadphoneTest else { return }
        guard multipointTransition?.phase == .recovering, let connection = multipointConnection else { return }
        updateMultipointTimeout()
        guard !isSimulated else { return }
        retryWorkItem?.cancel()
        guard multipointRecoveryAttempts < 2 else {
            finishMultipointRecovery(String(localized: "Reconnect the selected headphones to check the multipoint setting."))
            return
        }
        let delay = ReconnectBackoff.delay(forAttempt: multipointRecoveryAttempts)
        multipointRecoveryAttempts += 1
        let request = multipointTransition?.requestID
        let session = controlSession
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, !self.isSystemSleeping, self.controlSession == session,
                      self.multipointTransition?.requestID == request,
                      self.multipointTransition?.phase == .recovering else { return }
                self.retryWorkItem = nil
                self.nextRetryDate = nil
                self.retrySecondsRemaining = nil
                #if DEBUG
                if connection.usesBLE, let hash = connection.hash {
                    self.openBluetoothLE(target: .verified(hash: hash, peripheralIdentifier: connection.peripheralID), model: connection.model)
                    return
                }
                #endif
                if let target = connection.device, target.isPaired(),
                          Self.normalizedAddress(target.addressString ?? "") == Self.normalizedAddress(connection.address) {
                    self.device = target
                    self.address = connection.address
                    self.deviceName = target.name ?? self.deviceName
                    self.isDeviceConnected = target.isClassicConnected()
                    self.openClassicConnection(target, recovering: true)
                } else {
                    self.finishMultipointRecovery(String(localized: "Reconnect the selected headphones in Bluetooth settings to check this change."))
                }
            }
        }
        retryWorkItem = item
        nextRetryDate = Date().addingTimeInterval(delay)
        retrySecondsRemaining = Int(delay.rounded(.up))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func finishMultipointRecovery(_ message: String) {
        multipointTransition?.controlLost(session: controlSession)
        multipointTransition?.recoveryFailed()
        cancelScheduledRetry(resetAttempts: false)
        updateMultipointTimeout()
        if !isReady { closeSonyLink() }
        lastErrorMessage = message
        if !isReady { linkState = .failed(message) }
    }

    func selectAudioSource(_ device: SonyMultipointDevice, isCurrent: (() -> Bool)? = nil) {
        guard sourceControlUnavailableReason == nil,
              let transition = SonySourceTransition(targetAddress: device.address, model: multipoint, session: controlSession) else { return }
        clearFinishedConnectionChange()
        invalidateSoundPressureReading()
        if let isCurrent, let payload = multipoint.sourceSwitchPayload(address: device.address) {
            sourceSelectionAuthorization = (transition.requestID, payload, isCurrent)
        } else {
            sourceSelectionAuthorization = nil
        }
        sourceTransition = transition
        advanceSourceTransition()
    }

    static let sourceSelectionTimeout: TimeInterval = 10

    func isQueuedAudioSourceSelection(_ request: UUID) -> Bool {
        sourceSelectionAuthorization?.requestID == request && sourceTransition?.requestID == request
            && sourceTransition?.session == controlSession && sourceTransition?.expectedPayload?.first == 0x3C
    }

    func cancelQueuedAudioSourceSelection(_ request: UUID, expired: Bool) {
        guard isQueuedAudioSourceSelection(request) else { return }
        sourceTransition?.cancelUnsentSelection(expired: expired)
    }

    func setSourceKeeping(_ enabled: Bool) {
        guard sourceControlUnavailableReason == nil,
              let transition = SonySourceTransition(keeping: enabled, model: multipoint, session: controlSession) else { return }
        clearFinishedConnectionChange()
        invalidateSoundPressureReading()
        sourceTransition = transition
        advanceSourceTransition()
    }

    private func clearFinishedConnectionChange() {
        connectionModeTimeout?.cancel()
        connectionModeTimeout = nil
        connectionTransition = nil
        connectionRequestID = nil
        connectionTransmissionOrdinal = nil
        connectionModeError = nil
        transitionDevice = nil
        transitionAddress = nil
        transitionHash = nil
        transitionPeripheralID = nil
        transitionControlAddresses = []
        recoveryUsesBLE = nil
        recoveryClassicAddress = nil
    }

    private func advanceSourceTransition() {
        sourceTimeout?.cancel()
        sourceTimeout = nil
        if sourceTransition?.phase == .queued, inventoryRead != nil { return }
        if let payload = sourceTransition?.expectedPayload { send(payload, type: 0x0E) }
    }

    private func beginSourceConfirmation(_ frame: SonyFrame) {
        guard frame.type == 0x0E else { return }
        if frame.payload.count == 2, frame.payload[0] == 0x36, frame.payload[1] == multipoint.deviceInventoryInquiryType, let read = inventoryRead {
            inventoryRead?.transmitted = true
            inventoryRead?.transmissionOrdinal = completedTransmissionOrdinal
            let session = controlSession
            let timeout = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlSession == session, self.inventoryRead?.id == read.id else { return }
                    self.inventoryRead?.timedOut = true
                    self.inventoryReadTimeout = nil
                    self.invalidateCodecSource()
                    self.sourceTransition?.inventoryReadFailed()
                    if self.deviceActionTransition?.phase == .queued {
                        self.deviceActionTransition?.inventoryReadFailed()
                        self.advanceDeviceActionTransition()
                    }
                }
            }
            inventoryReadTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
        }
        if sourceTransition?.commandTransmitted(frame.payload, model: multipoint, session: controlSession) == true,
           sourceTransition?.isFinished == false, let request = sourceTransition?.requestID {
            let session = controlSession
            let phase = sourceTransition?.phase
            let timeout = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlSession == session, self.sourceTransition?.requestID == request,
                          self.sourceTransition?.phase == phase else { return }
                    self.sourceTimeout = nil
                    self.sourceTransition?.timeout()
                }
            }
            sourceTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.sourceSelectionTimeout, execute: timeout)
        }
        #if DEBUG
        if isSimulated, simulatesSettingReplies {
            if CommandLine.arguments.contains("--hold-source-replies") { return }
            let reply: [UInt8]
            switch frame.payload.prefix(2) {
            case let prefix where prefix.count == 2 && prefix[0] == 0x30 && prefix[1] == multipoint.inventoryInquiryType:
                reply = [0x31, frame.payload[1], 8, multipoint.maxConnectedDevices ?? 2, 0]
            case let prefix where prefix.count == 2 && prefix[0] == 0x32 && prefix[1] == multipoint.inventoryInquiryType:
                reply = [0x33, frame.payload[1], 0, 0]
            case [0x36, 0x01]: reply = [0x37, 0x01, multipoint.keeping == true ? 0 : 1]
            case [0x36, 0x03]: reply = [0x37, 0x03, multipoint.musicHandoverEnabled == true ? 1 : 0]
            case let prefix where prefix.count == 2 && prefix[0] == 0x36 && prefix[1] == multipoint.inventoryInquiryType:
                reply = simulatedMultipointInventory(selected: simulatedSourceID)
            case [0x38, 0x01]: reply = [0x39, 0x01, frame.payload[2], 0]
            case [0x3C, 0x01]:
                let address = String(decoding: frame.payload.dropFirst(2), as: UTF8.self)
                simulatedSourceID = multipoint.devices.first(where: { $0.address == address })?.connectionID ?? 0
                reply = [0x3D, 0x01, 0] + frame.payload.dropFirst(2)
            case let prefix where prefix.count == 2 && prefix[0] == 0x3C && prefix[1] == multipoint.inventoryInquiryType:
                guard CommandLine.arguments.contains("-ui-testing"), frame.payload.count == 20,
                      let action = SonyPeripheralAction(rawValue: frame.payload[2]), action != .unpair else { return }
                let address = String(decoding: frame.payload.dropFirst(3), as: UTF8.self)
                if action == .connect {
                    simulatedDeviceConnections[address] = (1...(multipoint.maxConnectedDevices ?? 2)).first { id in !multipoint.devices.contains(where: { $0.connectionID == id }) }
                } else {
                    if multipoint.selectedSource?.address == address { simulatedSourceID = 0 }
                    simulatedDeviceConnections[address] = 0
                }
                reply = [0x3D, frame.payload[1], action.rawValue, action.rawValue * 16] + frame.payload.dropFirst(3)
            default: return
            }
            let session = controlSession
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.controlSession == session else { return }
                self.dispatch(reply, type: 0x0E)
            }
        }
        #endif
    }

    private func receiveMultipoint(_ payload: [UInt8]) {
        var ownedReadback = false
        var ownedDeviceReadback = false
        if payload.count >= 2, payload[0] == 0x37, payload[1] == multipoint.deviceInventoryInquiryType,
           let read = inventoryRead, read.transmitted, receivedAfter(read.transmissionOrdinal) {
            ownedReadback = read.requestID != nil && read.requestID == sourceTransition?.requestID
            ownedDeviceReadback = read.requestID != nil && read.requestID == deviceActionTransition?.requestID
            inventoryRead = nil
            inventoryReadTimeout?.cancel()
            inventoryReadTimeout = nil
            if read.isObsolete {
                if ownedDeviceReadback { deviceActionTransition?.repeatReadback() }
                advanceDeviceActionTransition()
                return
            }
            if sourceTransition?.phase == .queued { advanceSourceTransition() }
            if deviceActionTransition?.phase == .queued { advanceDeviceActionTransition() }
        }
        if sourceTransition?.receive(payload, model: multipoint, session: controlSession, readbackOwned: ownedReadback) == true {
            advanceSourceTransition()
        }
        if deviceActionTransition?.receive(payload, model: multipoint, session: controlSession, readbackOwned: ownedDeviceReadback) == true {
            advanceDeviceActionTransition()
        }
    }

    func respondToConnectionAlert(_ alert: SonyConnectionAlert, action: SonyConnectionAlertAction?) {
        guard stage != .idle, var transition = connectionTransition, transition.session == controlSession else { return }
        if let action {
            guard let payload = transition.respond(to: alert, action: action) else { return }
            connectionTransition = transition
            updateConnectionModeTimeout()
            send(payload)
        } else {
            guard transition.acknowledge(alert) else { return }
            connectionTransition = transition
            updateConnectionModeTimeout()
            if isReady { send(transition.readbackPayload) }
        }
    }

    private func verifyConnectionPreferenceIfNeeded() {
        guard isReady, connectionTransition?.phase == .reconnecting || connectionTransition?.phase == .recovering else { return }
        let session = controlSession
        Task { @MainActor [weak self] in
            guard let self, self.controlSession == session, self.isReady,
                  self.connectionTransition?.phase == .reconnecting || self.connectionTransition?.phase == .recovering,
                  self.commandQueue.pending == nil, self.modeReadbacks.isEmpty,
                  self.systemReads.values.allSatisfy({ $0.transmitted && $0.timedOut }),
                  self.powerReads.values.allSatisfy({ $0.transmitted && $0.timedOut }),
                  self.voiceGuidanceReads.values.allSatisfy({ $0.transmitted && $0.isObsolete && $0.timeout == nil }),
                  Set(self.legacyReads.keys).isSubset(of: self.timedOutLegacyReads),
                  self.batteryReads.values.allSatisfy({ $0.transmitted && $0.timedOut }),
                  self.noiseControlRead == nil || self.noiseControlRead?.timedOut == true,
                  self.noiseReadTimeouts.values.allSatisfy({ $0.work == nil }), self.equalizerRead == nil || self.equalizerRead?.timedOut == true,
                  self.discoveryReads.values.allSatisfy({ $0.timeout == nil }),
                  self.playbackReads.values.allSatisfy({ $0.timedOut }), self.queuedPlaybackQueries.isEmpty,
                  self.soundPressureRead == nil || self.soundPressureRead?.timedOut == true,
                  self.pendingInboundAcknowledgments == 0 else { return }
            self.beginHandshake(reusingConnection: true)
        }
    }

    private func updateConnectionModeTimeout() {
        if stage != .idle, stage != .ready, connectionTransition?.session == controlSession {
            if connectionTransition?.awaitingUser == true {
                handshakeTimeoutWorkItem?.cancel()
                handshakeTimeoutWorkItem = nil
                handshakeID = nil
            } else if handshakeTimeoutWorkItem == nil {
                scheduleHandshakeTimeout()
            }
        }
        guard isReady, let transition = connectionTransition,
              transition.phase == .awaitingResponse || transition.phase == .verifying
                || transition.phase == .reconnecting || transition.phase == .recovering else {
            connectionModeTimeout?.cancel()
            connectionModeTimeout = nil
            return
        }
        guard connectionModeTimeout == nil, let request = connectionRequestID else { return }
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.connectionRequestID == request else { return }
                self.connectionModeTimeout = nil
                self.finishConnectionModeTimeout()
            }
        }
        connectionModeTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeout)
    }

    private func finishConnectionModeTimeout() {
        let wasRecovering = connectionTransition?.phase == .recovering
        if connectionTransition?.timeout() == true || connectionTransition?.recoveryFailed() == true {
            if wasRecovering, classicConnectionID != nil {
                classicConnectionID = nil
                linkState = .disconnected
            }
            if wasRecovering, isReady {
                closeSonyLink()
                linkState = .disconnected
            }
            connectionModeError = String(localized: "Headphones did not confirm the connection change.")
        }
    }

    private func beginConnectionConfirmation(_ frame: SonyFrame) {
        guard frame.type == 0x0C else { return }
        if protocolInformation?.generation == .v2, let inquiry = audioFeatures.connectionModeInquiryType,
           frame.payload == [0xE6, inquiry] {
            let expected = isReady && connectionTransition?.readbackTransmitted(session: controlSession) == true
            modeReadbacks.append((expected ? connectionRequestID : nil, completedTransmissionOrdinal))
            #if DEBUG
            if isSimulated, simulatesSettingReplies, let value = simulatedMode.sonyValue {
                dispatch([0xE7, inquiry, value], type: 0x0C)
            }
            #endif
            return
        }
        guard connectionTransition?.commandTransmitted(frame.payload, session: controlSession) == true else { return }
        connectionTransmissionOrdinal = completedTransmissionOrdinal
        modeReadbacks = modeReadbacks.map { (nil, $0.transmissionOrdinal) }
        if connectionTransition?.generation == .v1, systemReads[[0xE6, 0x01]]?.transmitted == true {
            systemReads[[0xE6, 0x01]]?.isObsolete = true
            if systemReads[[0xE6, 0x01]]?.timeout == nil { scheduleSystemReadTimeout([0xE6, 0x01]) }
        }
        updateConnectionModeTimeout()
        #if DEBUG
        if isSimulated, simulatesSettingReplies, let transition = connectionTransition {
            if frame.payload == transition.requestPayload {
                let payload: [UInt8]
                if transition.generation == .v1 {
                    payload = CommandLine.arguments.contains("--legacy-quality-caution") && protocolVersion.map({ $0 >= 0x4000 }) == true
                        ? [0x99, 0x01, 0x01, 0x01] : []
                    if payload.isEmpty { simulatedMode = transition.targetMode }
                } else {
                    payload = switch transition.targetMode {
                    case .soundQuality: [0x99, 0x00, 0x76, 0x01]
                    case .stableConnection: [0x99, 0x00, 0x77, 0x01]
                    case .lowLatency: [0x99, 0x06, 0x11, 0x00, 0x01]
                    case .unknown: []
                    }
                }
                if !payload.isEmpty {
                    if CommandLine.arguments.contains("-ui-testing"), CommandLine.arguments.contains("--delayed-connection-alert") {
                        let session = controlSession
                        let request = connectionRequestID
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                            guard let self, self.controlSession == session, self.connectionRequestID == request else { return }
                            self.dispatch(payload, type: 0x0C)
                        }
                    } else {
                        dispatch(payload, type: 0x0C)
                    }
                }
            } else if frame.payload.last == SonyConnectionAlertAction.positive.rawValue {
                simulatedMode = transition.targetMode
            }
        }
        #endif
        if isReady, let transition = connectionTransition, !transition.awaitingUser,
           transition.generation == .v1 || frame.payload != transition.requestPayload {
            send(transition.readbackPayload)
        }
    }

    func setNoiseControl(_ mode: NoiseControlMode) {
        sendNoiseControl(mode)
    }

    @available(macOS 27.0, *)
    var noiseControlActions: [HeadphoneNoiseControlAction] {
        guard canChangeNoiseControl, !address.isEmpty, deviceModel != .unknown else { return [] }
        let model = deviceModel
        return availableNoiseModes.map { mode in
            HeadphoneNoiseControlAction(id: noiseControlActionID(mode), title: mode.title,
                modelName: model.name, symbolName: model.symbol, systemSymbol: model.systemSymbol)
        }
    }

    private func noiseControlActionID(_ mode: NoiseControlMode) -> String {
        "\(Self.normalizedAddress(address)):\(deviceModel.rawValue):\(mode.rawValue)"
    }

    func performNoiseControlAction(_ identifier: String) async throws {
        try Task.checkCancellation()
        if let issue = noiseControlUnavailableReason { throw HeadphoneControlError(message: issue) }
        guard deviceModel != .unknown, !address.isEmpty,
              let mode = availableNoiseModes.first(where: { noiseControlActionID($0) == identifier }) else {
            throw HeadphoneControlError(message: String(localized: "This noise-control action is no longer available for the selected headphones."))
        }
        guard pendingChanges.isEmpty, pendingPlaybackCommand == nil, !isEqualizerUpdatePending,
              !isApplyingChange, ambientWorkItem == nil,
              requestedNoiseControlPayload == nil else {
            throw HeadphoneControlError(message: String(localized: "Wait for the current headphone command to finish."))
        }
        if noiseControlMode == mode { return }
        sendNoiseControl(mode)
        guard let requestID = settingRequests[.noiseControl] else {
            throw HeadphoneControlError(message: settingErrors[.noiseControl] ?? String(localized: "The noise-control command could not be sent."))
        }
        try await waitForSettingConfirmation(.noiseControl, requestID: requestID)
    }

    func canPerformConfirmedSettingChange(_ setting: Setting) -> Bool {
        systemControlContextIsAvailable && pendingChanges.isEmpty && unconfirmedChanges[setting] == nil
            && pendingPlaybackCommand == nil && !isEqualizerUpdatePending && !isApplyingChange
            && ambientWorkItem == nil && requestedNoiseControlPayload == nil && settingIntent == nil
    }

    func performConfirmedSettingChange(_ setting: Setting, change: () -> Void) async throws {
        try Task.checkCancellation()
        guard canPerformConfirmedSettingChange(setting) else {
            throw HeadphoneControlError(message: String(localized: "Wait for the current headphone change to finish."))
        }
        change()
        guard let requestID = settingRequests[setting], pendingChanges[setting] != nil else {
            throw HeadphoneControlError(message: settingErrors[setting] ?? String(localized: "The setting is no longer available."))
        }
        try await waitForSettingConfirmation(setting, requestID: requestID)
    }

    func performConfirmedEqualizerChange(_ settings: EqualizerSettings) async throws {
        guard let payload = equalizer.settingsPayload(settings) else {
            throw HeadphoneControlError(message: String(localized: "The equalizer layout changed. Reopen the equalizer and try again."))
        }
        try await performConfirmedSettingChange(.equalizer) {
            queueEqualizer(payload, debounce: false)
        }
    }

    private func waitForSettingConfirmation(_ setting: Setting, requestID: UUID) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                settingIntent = (setting, requestID, continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if setting == .playbackVolume, self?.settingRequests[setting] == requestID,
                   self?.settingTimeouts[setting] == nil {
                    self?.queuedMusicVolumeIsCurrent = { false }
                }
                self?.finishSettingIntent(setting, requestID: requestID, error: CancellationError())
            }
        }
    }

    private func finishSettingIntent(_ setting: Setting?, requestID: UUID?, error: Error? = nil) {
        guard let waiter = settingIntent, waiter.setting == setting, waiter.requestID == requestID else { return }
        settingIntent = nil
        if let error { waiter.continuation.resume(throwing: error) }
        else { waiter.continuation.resume() }
    }

    @available(macOS 27.0, *)
    var speakToChatActions: [HeadphoneSpeakToChatAction] {
        guard canSetSystemFeature(.speakToChat), !address.isEmpty, deviceModel != .unknown else { return [] }
        return [true, false].map { enabled in
            HeadphoneSpeakToChatAction(id: speakToChatActionID(enabled), enabled: enabled, modelName: deviceModel.name)
        }
    }

    private func speakToChatActionID(_ enabled: Bool) -> String {
        "\(Self.normalizedAddress(address)):\(deviceModel.rawValue):speak-to-chat-\(enabled ? "on" : "off")"
    }

    func performSpeakToChatAction(_ identifier: String) async throws {
        try Task.checkCancellation()
        guard canSetSystemFeature(.speakToChat), deviceModel != .unknown, !address.isEmpty,
              let enabled = [true, false].first(where: { speakToChatActionID($0) == identifier }) else {
            throw HeadphoneControlError(message: String(localized: "This Speak-to-Chat action is no longer available for the selected headphones."))
        }
        guard pendingChanges.isEmpty, pendingPlaybackCommand == nil, !isEqualizerUpdatePending,
              !isApplyingChange, ambientWorkItem == nil,
              requestedNoiseControlPayload == nil else {
            throw HeadphoneControlError(message: String(localized: "Wait for the current headphone command to finish."))
        }
        if systemFeatureState(.speakToChat)?.enabled == enabled { return }
        setSystemFeature(.speakToChat, enabled: enabled)
        let setting = Setting.system(.speakToChat)
        guard let requestID = settingRequests[setting] else {
            throw HeadphoneControlError(message: settingErrors[setting] ?? String(localized: "The Speak-to-Chat command could not be sent."))
        }
        try await waitForSettingConfirmation(setting, requestID: requestID)
    }

    func toggleNoiseControl() {
        guard isReady else { return }
        let first: NoiseControlMode = availableNoiseModes.contains(.anc) ? .anc : .off
        let second: NoiseControlMode = availableNoiseModes.contains(.ambient) ? .ambient : .off
        guard first != second, availableNoiseModes.contains(first), availableNoiseModes.contains(second) else { return }
        let requested = requestedNoiseControlPayload ?? pendingChanges[.noiseControl].map { [0x68] + $0 }
        let mode = requested.flatMap(decodedNoiseControlMode) ?? noiseControlMode
        sendNoiseControl(mode == first ? second : first)
    }

    func setEqualizerPreset(_ preset: EqualizerPreset) {
        setEqualizerPreset(preset.rawValue)
    }

    var canSetBassBoost: Bool {
        systemControlContextIsAvailable && pendingChanges[.bassBoost] == nil && unconfirmedChanges[.bassBoost] == nil
            && equalizer.bassBoost.available == true && equalizer.bassBoost.level != nil
    }

    func setBassBoost(_ level: Int) {
        guard canSetBassBoost, equalizer.bassBoost.level != level,
              let payload = equalizer.bassBoost.setPayload(level) else { return }
        sendSetting(payload, setting: .bassBoost)
    }

    var canSetLRBalanceCorrection: Bool {
        systemControlContextIsAvailable && equalizer.lrBalanceCorrection.canSet
            && pendingChanges[.lrBalanceCorrection] == nil && unconfirmedChanges[.lrBalanceCorrection] == nil
    }

    func setLRBalanceCorrection(_ enabled: Bool) {
        guard canSetLRBalanceCorrection, (equalizer.lrBalanceCorrection.mode == .on) != enabled,
              let payload = equalizer.lrBalanceCorrection.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .lrBalanceCorrection)
    }

    var canChangeTurnKeyEqualizer: Bool {
        systemControlContextIsAvailable && !soundLeakageReductionExcludes(.equalizer)
            && pendingChanges[.turnKeyEQ] == nil && unconfirmedChanges[.turnKeyEQ] == nil
    }

    func importTurnKeyEqualizer(_ code: String) {
        guard canChangeTurnKeyEqualizer, let payload = equalizer.turnKey.importPayload(code) else { return }
        equalizer.turnKey.lastCompletedOperation = nil
        sendSetting(payload, setting: .turnKeyEQ)
    }

    var turnKeyImportActions: [SonyConnectionAlertAction] {
        guard systemControlContextIsAvailable, turnKeyImportJudged,
              pendingChanges[.turnKeyEQ] == [0x32], turnKeyImportReply == nil else { return [] }
        return turnKeyImportAlert?.availableActions ?? []
    }

    func respondToTurnKeyEqualizerImport(_ action: SonyConnectionAlertAction) {
        guard turnKeyImportActions.contains(action), let reply = turnKeyImportAlert?.replyPayload(action) else { return }
        turnKeyImportReply = reply
        turnKeyImportAlert = nil
        send(reply)
    }

    func deleteTurnKeyEqualizerPreset(_ preset: UInt8) {
        guard canChangeTurnKeyEqualizer, let payload = equalizer.turnKey.deletePayload(preset) else { return }
        equalizer.turnKey.lastCompletedOperation = nil
        sendSetting(payload, setting: .turnKeyEQ)
    }

    private func turnKeyWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        systemControlContextIsAvailable && !soundLeakageReductionExcludes(.equalizer)
            && equalizer.turnKey.acceptsWrite(payload) && pendingChanges[.turnKeyEQ] == settingValue(payload, setting: .turnKeyEQ)
    }

    var canChangeULTSoundEffectAssignment: Bool {
        systemControlContextIsAvailable && pendingChanges[.ultSoundEffectAssignment] == nil
            && unconfirmedChanges[.ultSoundEffectAssignment] == nil
    }

    func setULTSoundEffectAssignment(_ effect: SonyULTSoundEffectAssignment.Effect, enabled: Bool) {
        let assignment = equalizer.ultSoundEffectAssignment
        guard canChangeULTSoundEffectAssignment, let payload = assignment.setPayload(effect, enabled: enabled) else { return }
        ultAssignmentBaseline = assignment
        sendSetting(payload, setting: .ultSoundEffectAssignment)
    }

    private func ultAssignmentWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        systemControlContextIsAvailable && ultAssignmentBaseline == equalizer.ultSoundEffectAssignment
            && pendingChanges[.ultSoundEffectAssignment] == settingValue(payload, setting: .ultSoundEffectAssignment)
    }

    private var customSoundEffectContextIsAvailable: Bool {
        systemControlContextIsAvailable && !equalizer.customSoundEffect.isExcludedByStamina
    }

    var canChangeCustomSoundEffect: Bool {
        customSoundEffectContextIsAvailable && pendingChanges[.customSoundEffect] == nil
            && unconfirmedChanges[.customSoundEffect] == nil
    }

    func selectCustomSoundEffect(_ effect: SonyCustomSoundEffect.Effect) {
        sendCustomSoundEffect(equalizer.customSoundEffect.selectPayload(effect))
    }

    func resetCustomSoundEffect(_ effect: SonyCustomSoundEffect.Effect) {
        sendCustomSoundEffect(equalizer.customSoundEffect.resetPayload(effect))
    }

    func editCustomSoundEffect(_ effect: SonyCustomSoundEffect.Effect, values: [UInt8], basedOn baseline: [UInt8]) {
        guard equalizer.customSoundEffect.values == baseline else { return }
        sendCustomSoundEffect(equalizer.customSoundEffect.editPayload(effect, values: values))
    }

    private func sendCustomSoundEffect(_ payload: [UInt8]?) {
        guard canChangeCustomSoundEffect, let payload else { return }
        customSoundEffectBaseline = equalizer.customSoundEffect
        sendSetting(payload, setting: .customSoundEffect)
    }

    private func customSoundEffectWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        customSoundEffectContextIsAvailable && customSoundEffectBaseline == equalizer.customSoundEffect
            && pendingChanges[.customSoundEffect] == settingValue(payload, setting: .customSoundEffect)
    }

    var canChangeSoundEffect: Bool {
        systemControlContextIsAvailable && pendingChanges[.soundEffect] == nil && unconfirmedChanges[.soundEffect] == nil
    }

    var canChangeCustomEQ: Bool {
        customEQContextIsAvailable && equalizer.customEQ.available == true
            && pendingChanges[.customEQ] == nil && unconfirmedChanges[.customEQ] == nil
    }

    private var customEQContextIsAvailable: Bool {
        systemControlContextIsAvailable && audioFeatures.tvSoundBooster?.enabled != true
    }

    func setSoundEffect(_ effect: SonySoundEffect.Effect) {
        guard canChangeSoundEffect, let selected = equalizer.soundEffect.selectedCode,
              let payload = equalizer.soundEffect.setPayload(effect) else { return }
        soundEffectSelectionBeforeWrite = selected
        sendSetting(payload, setting: .soundEffect)
    }

    func setCustomEQLevels(_ values: [UInt8], basedOn baseline: SonyCustomEQ) {
        guard canChangeCustomEQ, equalizer.customEQ == baseline,
              let payload = equalizer.customEQ.setPayload(values) else { return }
        customEQBeforeWrite = baseline
        sendSetting(payload, setting: .customEQ)
    }

    private func standaloneEQSetting(for payload: [UInt8]) -> Setting? {
        switch payload.prefix(2) {
        case [0x58, 0x30]: .soundEffect
        case [0x58, 0x31]: .customEQ
        default: nil
        }
    }

    private func standaloneEQWriteIsCurrent(_ payload: [UInt8], setting: Setting) -> Bool {
        guard pendingChanges[setting] == settingValue(payload, setting: setting) else { return false }
        if setting == .soundEffect {
            guard systemControlContextIsAvailable, soundEffectSelectionBeforeWrite == equalizer.soundEffect.selectedCode,
                  let effect = SonySoundEffect.Effect(rawValue: payload[2]) else { return false }
            return equalizer.soundEffect.setPayload(effect) == payload
        }
        return customEQContextIsAvailable && customEQBeforeWrite == equalizer.customEQ
            && equalizer.customEQ.setPayload(Array(payload.dropFirst(3))) == payload
    }

    func setEqualizerPreset(_ preset: UInt8) {
        if ldacEqualizerReport != nil {
            guard equalizer.presetPayload(preset) != nil, let levels = equalizerLevels(for: preset) else { return }
            headphoneEqualizerChosen()
            applyLDACEqualizer([preset, UInt8(levels.count)] + levels)
            return
        }
        pendingEqualizerRestore = nil
        pendingManualEqualizerRestore = nil
        if equalizer.supportsULT, isEqualizerUpdatePending || pendingChanges[.equalizerReadback] != nil { return }
        guard let payload = equalizer.presetPayload(preset) else { return }
        queueEqualizer(payload, debounce: false)
    }

    func setEqualizerULTMode(_ mode: SonyEqualizerULTMode) {
        guard !isEqualizerUpdatePending, pendingChanges[.equalizerReadback] == nil,
              mode != equalizer.ultMode, let payload = equalizer.ultModePayload(mode) else { return }
        queueEqualizer(payload, debounce: false, changingULTMode: true)
    }

    func setDSEE(_ mode: SonyDSEEMode) {
        guard canSetDSEE, mode != dseeMode else { return }
        let payload = legacyControls == nil ? audioFeatures.dseeSetPayload(mode) : legacyControls?.dsee.setPayload(mode)
        guard let payload else { return }
        sendSetting(payload, setting: .dsee)
    }

    func soundLeakageReductionExcludes(_ feature: SonySoundLeakageReduction.Exclusion) -> Bool {
        guard let state = audioFeatures.soundLeakageReduction, state.exclusions?.contains(feature.rawValue) == true else { return false }
        return state.enabled == true || pendingChanges[.soundLeakageReduction] == [0]
            || unconfirmedChanges[.soundLeakageReduction] == [0]
    }

    private func soundLeakageReductionPayload(enabled: Bool) -> [UInt8]? {
        guard systemControlContextIsAvailable, let state = audioFeatures.soundLeakageReduction,
              state.enabled != enabled else { return nil }
        if enabled, let exclusions = state.exclusions,
           (exclusions.contains(SonySoundLeakageReduction.Exclusion.equalizer.rawValue) && isEqualizerUpdatePending
            || exclusions.contains(SonySoundLeakageReduction.Exclusion.dsee.rawValue) && pendingChanges[.dsee] != nil) { return nil }
        return state.setPayload(enabled: enabled)
    }

    var canSetSoundLeakageReduction: Bool {
        guard let enabled = audioFeatures.soundLeakageReduction?.enabled else { return false }
        return pendingChanges[.soundLeakageReduction] == nil && unconfirmedChanges[.soundLeakageReduction] == nil
            && soundLeakageReductionPayload(enabled: !enabled) != nil
    }

    func setSoundLeakageReduction(_ enabled: Bool) {
        guard canSetSoundLeakageReduction, let payload = soundLeakageReductionPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .soundLeakageReduction)
    }

    private func voiceContentsExcludes(_ feature: SonyVoiceContents.Exclusion) -> Bool {
        guard let state = audioFeatures.voiceContents, state.exclusions?.contains(feature.rawValue) == true else { return false }
        return state.enabled == true || pendingChanges[.voiceContents] == [0] || unconfirmedChanges[.voiceContents] == [0]
    }

    var listeningModeExcludesEqualizer: Bool {
        soundLeakageReductionExcludes(.equalizer) || voiceContentsExcludes(.equalizer)
    }

    var listeningModeExcludesDSEE: Bool {
        soundLeakageReductionExcludes(.dsee) || voiceContentsExcludes(.dsee)
    }

    var voiceContentsConnectionRestriction: String? {
        audioFeatures.codec == .lc3 && audioFeatures.voiceContents?.exclusions?.contains(SonyVoiceContents.Exclusion.leAudio.rawValue) == true
            ? String(localized: "Unavailable with LE Audio.") : nil
    }

    private func voiceContentsPayload(enabled: Bool) -> [UInt8]? {
        guard systemControlContextIsAvailable, let state = audioFeatures.voiceContents else { return nil }
        if enabled {
            guard voiceContentsConnectionRestriction == nil,
                  !(state.exclusions?.contains(SonyVoiceContents.Exclusion.equalizer.rawValue) == true && isEqualizerUpdatePending),
                  !(state.exclusions?.contains(SonyVoiceContents.Exclusion.dsee.rawValue) == true
                    && (pendingChanges[.dsee] != nil || unconfirmedChanges[.dsee] != nil)) else { return nil }
        }
        return state.setPayload(enabled: enabled)
    }

    var canSetVoiceContents: Bool {
        guard let enabled = audioFeatures.voiceContents?.enabled else { return false }
        return pendingChanges[.voiceContents] == nil && unconfirmedChanges[.voiceContents] == nil
            && voiceContentsPayload(enabled: !enabled) != nil
    }

    func setVoiceContents(_ enabled: Bool) {
        guard canSetVoiceContents, let payload = voiceContentsPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .voiceContents)
    }

    private func voiceContentsWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        unconfirmedChanges[.voiceContents] == nil && voiceContentsPayload(enabled: payload[2] == 0) == payload
            && pendingChanges[.voiceContents] == Array(payload.dropFirst(2))
    }

    func setLegacySoundEffect(_ kind: SonyLegacySoundEffect.Kind, preset: UInt8) {
        let effect = legacySoundEffect(kind)
        guard canSetLegacySoundEffect(kind), effect.presetID != preset,
              let payload = effect.setPayload(preset) else { return }
        sendSetting(payload, setting: .legacySoundEffect(kind))
    }

    func systemFeatureState(_ feature: SonySystemFeature) -> SonySystemFeatureState? {
        if feature == .adaptiveVolume, adaptiveVolumeWithLimitation.isSupported { return nil }
        if protocolInformation?.generation == .v1, feature == .pauseOnRemoval {
            return legacyControls?.wearingControl.state
        }
        return systemFeatures[feature]
    }

    private func systemFeature(inquiry: UInt8) -> SonySystemFeature? {
        if inquiry == systemFeatures.speakToChatOptions?.variant.inquiry { return .speakToChat }
        if protocolInformation?.generation == .v1 {
            if let feature = systemFeatures.legacyOnOffFeature(inquiry: inquiry) { return feature }
            return inquiry == 0x03 && legacyControls?.wearingControl.isSupported == true ? .pauseOnRemoval : nil
        }
        guard let feature = SonySystemFeature(rawValue: inquiry), feature != .speakToChat,
              systemFeatures[feature] != nil else { return nil }
        return feature
    }

    private func systemFeaturePayload(_ feature: SonySystemFeature, enabled: Bool) -> [UInt8]? {
        if protocolInformation?.generation == .v1, feature == .pauseOnRemoval {
            return legacyControls?.wearingControl.setPayload(enabled: enabled)
        }
        return systemFeatures.setPayload(feature, enabled: enabled)
    }

    private func systemFeatureIsAvailable(_ feature: SonySystemFeature) -> Bool {
        systemControlContextIsAvailable && systemFeatureState(feature)?.available == true
            && systemFeatureState(feature)?.isVisible == true && systemFeatureState(feature)?.enabled != nil
            && (feature != .pauseOnRemoval || protocolInformation?.generation != .v1 || legacyControls?.wearingControl.canSet == true)
            && (![.incomingCallVibration, .legacyPowerSavingMode].contains(feature) || protocolInformation?.generation != .v1
                || systemFeatures.hasLegacyOnOffCapability(feature))
            && (feature != .speakToChat || systemFeatures.speakToChatOptions?.hasKnownCapability == true)
            && (feature != .voiceAssistantWakeWord || leAudioUnavailableReason(.voiceAssistantWakeWord) == nil)
            && (feature != .adaptiveVolume || hasCurrentTable2Capabilities)
    }

    func canSetSystemFeature(_ feature: SonySystemFeature) -> Bool {
        systemFeatureIsAvailable(feature) && pendingChanges[.system(feature)] == nil
            && unconfirmedChanges[.system(feature)] == nil
            && (feature != .speakToChat || (pendingChanges[.speakToChatOptions] == nil && unconfirmedChanges[.speakToChatOptions] == nil))
    }

    var canSetSpeakToChatOptions: Bool {
        guard canSetSystemFeature(.speakToChat), let options = systemFeatures.speakToChatOptions,
              let sensitivity = options.sensitivity, let delay = options.delay else { return false }
        return options.setPayload(sensitivity: sensitivity, delay: delay) != nil
    }

    private var voiceAssistantIsAvailable: Bool {
        guard protocolInformation?.generation == .v2, systemControlContextIsAvailable,
              leAudioUnavailableReason(.voiceAssistant) == nil,
              let state = systemFeatures.voiceAssistant else { return false }
        return state.knownOptions.contains { state.setPayload($0) != nil }
    }

    var canSetVoiceAssistant: Bool {
        voiceAssistantIsAvailable && pendingChanges[.voiceAssistant] == nil && unconfirmedChanges[.voiceAssistant] == nil
    }

    func setVoiceAssistant(_ option: SonyVoiceAssistantOption) {
        guard canSetVoiceAssistant, let state = systemFeatures.voiceAssistant, state.current != option,
              let payload = state.setPayload(option) else { return }
        sendSetting(payload, setting: .voiceAssistant)
    }

    var canReadVoiceAssistantSetup: Bool {
        protocolInformation?.generation == .v2 && systemControlContextIsAvailable
            && supportedFunctions.contains(SonyVoiceAssistantSetup.capability)
    }

    func requestVoiceAssistantSetup() {
        guard canReadVoiceAssistantSetup, voiceAssistantSetupOptions == nil else { return }
        send(SonyVoiceAssistantSetup.query)
    }

    var voiceAssistantSideAlertRequestID: UUID? {
        voiceAssistantSideAlert == nil ? nil : settingRequests[.voiceAssistant]
    }

    func respondToVoiceAssistantSideAlert(_ alert: SonyVoiceAssistantSideAlert, action: SonyVoiceAssistantSideAlert.Action,
                                         requestID: UUID) {
        guard voiceAssistantSideAlert == alert, requestID == voiceAssistantSideAlertRequestID,
              systemControlContextIsAvailable else { return }
        voiceAssistantSideAlert = nil
        let payload = alert.replyPayload(action)
        voiceAssistantSideReply = (payload, requestID)
        send(payload)
    }

    private func receiveVoiceAssistantSideAlert(_ alert: SonyVoiceAssistantSideAlert) {
        let setting = Setting.voiceAssistant
        guard supportedFunctions.contains(SonyVoiceAssistantSideAlert.capability), !voiceAssistantSideAlertSeen,
              settingTimeouts[setting] != nil, receivedAfter(settingTransmissionOrdinals[setting]) else { return }
        voiceAssistantSideAlertSeen = true
        settingTimeouts.removeValue(forKey: setting)?.cancel()
        settingRefreshes.removeValue(forKey: setting)?.cancel()
        let query: [UInt8] = [0xF6, 0x04]
        if systemReads[query]?.transmitted == true { systemReads[query]?.isObsolete = true }
        voiceAssistantSideAlert = alert
    }

    func setSystemFeature(_ feature: SonySystemFeature, enabled: Bool) {
        guard canSetSystemFeature(feature),
              let payload = systemFeaturePayload(feature, enabled: enabled),
              systemFeatureState(feature)?.enabled != enabled else { return }
        sendSetting(payload, setting: .system(feature))
    }

    func setSpeakToChatOptions(sensitivity: SonySpeechSensitivity, delay: SonySpeakToChatDelay, voiceFocus: Bool? = nil) {
        guard canSetSpeakToChatOptions,
              let options = systemFeatures.speakToChatOptions,
              options.sensitivity != sensitivity || options.delay != delay || (voiceFocus != nil && voiceFocus != options.voiceFocus),
              let payload = options.setPayload(sensitivity: sensitivity, delay: delay, voiceFocus: voiceFocus) else { return }
        queuedSpeakToChatOptions = options
        sendSetting(payload, setting: .speakToChatOptions)
    }

    var automaticPowerOff: SonyAutomaticPowerOffState? {
        protocolInformation?.generation == .v1 ? legacyControls?.automaticPowerOff : systemFeatures.automaticPowerOff
    }

    private var automaticPowerOffIsAvailable: Bool {
        guard systemControlContextIsAvailable, let state = automaticPowerOff, let options = state.options else { return false }
        return options.contains { state.setPayload($0) != nil }
    }

    var canSetAutomaticPowerOff: Bool {
        automaticPowerOffIsAvailable && pendingChanges[.automaticPowerOff] == nil
            && unconfirmedChanges[.automaticPowerOff] == nil
    }

    func setAutomaticPowerOff(_ option: SonyAutomaticPowerOffOption) {
        guard canSetAutomaticPowerOff,
              let state = automaticPowerOff, state.current != option,
              let payload = state.setPayload(option) else { return }
        sendSetting(payload, setting: .automaticPowerOff)
    }

    var canSetBatteryCare: Bool {
        systemControlContextIsAvailable && pendingChanges[.batteryCare] == nil && unconfirmedChanges[.batteryCare] == nil
            && powerFeatures.batteryCare?.setPayload(enabled: true) != nil
    }

    var canSetPowerSavingMode: Bool {
        systemControlContextIsAvailable && pendingChanges[.powerSavingMode] == nil && unconfirmedChanges[.powerSavingMode] == nil
            && powerFeatures.powerSavingMode?.setPayload(enabled: true) != nil
    }

    func setPowerSavingMode(_ enabled: Bool) {
        guard canSetPowerSavingMode, let state = powerFeatures.powerSavingMode, state.enabled != enabled,
              let payload = state.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .powerSavingMode)
    }

    var canSetBluetoothStandby: Bool {
        systemControlContextIsAvailable && pendingChanges[.bluetoothStandby] == nil && unconfirmedChanges[.bluetoothStandby] == nil
            && powerFeatures.bluetoothStandby?.setPayload(enabled: true) != nil
    }

    func setBluetoothStandby(_ enabled: Bool) {
        guard canSetBluetoothStandby, let state = powerFeatures.bluetoothStandby, state.enabled != enabled,
              let payload = state.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .bluetoothStandby)
    }

    var bluetoothStandbyAlertRequestID: UUID? {
        bluetoothStandbyAlert == nil ? nil : bluetoothStandbyChange?.requestID
    }

    func respondToBluetoothStandbyAlert(_ alert: SonyConnectionAlert, action: SonyConnectionAlertAction?, requestID: UUID?) {
        guard bluetoothStandbyAlert == alert, let change = bluetoothStandbyChange, change.requestID == requestID,
              change.requestID == settingRequests[.bluetoothStandby], change.session == controlSession,
              systemControlContextIsAvailable else { return }
        if let action {
            guard let payload = alert.replyPayload(action) else { return }
            bluetoothStandbyChange?.replyPayload = payload
            bluetoothStandbyAlert = nil
            if action == .negative { pendingChanges[.bluetoothStandby] = [0] }
            send(payload)
        } else {
            guard alert.actionType == .confirmationOnly else { return }
            bluetoothStandbyAlert = nil
            beginSettingConfirmation(SonyFrame(type: 0x0C, sequence: 0, payload: [0x28, 0x0D, 1]))
            send([0x26, 0x0D])
        }
    }

    private func resetBluetoothStandbyChange() {
        bluetoothStandbyAlert = nil
        bluetoothStandbyChange = nil
    }

    private func requestSpeakerLighting() {
        for query in speakerLighting.queryPayloads where !isPreviewingLightingColor
            || query != SonySpeakerLighting.Parameter.customColor.query {
            send(query, type: SonySpeakerLighting.frameType)
        }
    }

    private func requestDJControl() {
        for query in djControl.queryPayloads { send(query, type: SonyDJControl.frameType) }
    }

    private func requestKaraoke() {
        for query in karaoke.queryPayloads { send(query, type: SonyKaraoke.frameType) }
    }

    private var tvSoundBoosterWriteContextIsAvailable: Bool {
        systemControlContextIsAvailable && protocolInformation?.generation == .v2
    }

    private var canRequestTVSoundBooster: Bool {
        tvSoundBoosterWriteContextIsAvailable && pendingChanges[.tvSoundBooster] == nil
            && unconfirmedChanges[.tvSoundBooster] == nil
    }

    var canSetTVSoundBooster: Bool {
        guard let booster = audioFeatures.tvSoundBooster, let enabled = booster.enabled else { return false }
        return canRequestTVSoundBooster && booster.setPayload(enabled: !enabled) != nil
    }

    var canSetTVSoundBoosterDelay: Bool {
        canRequestTVSoundBooster && audioFeatures.tvSoundBooster?.canAdjustDelay == true
    }

    func setTVSoundBooster(_ enabled: Bool) {
        guard canRequestTVSoundBooster, let booster = audioFeatures.tvSoundBooster,
              let payload = booster.setPayload(enabled: enabled) else { return }
        tvSoundBoosterWriteBaseline = booster.parameterValue
        sendSetting(payload, setting: .tvSoundBooster)
    }

    func setTVSoundBoosterDelay(_ delay: Int) {
        guard canRequestTVSoundBooster, let booster = audioFeatures.tvSoundBooster,
              let payload = booster.setPayload(delay: delay) else { return }
        tvSoundBoosterWriteBaseline = booster.parameterValue
        sendSetting(payload, setting: .tvSoundBooster)
    }

    private func tvSoundBoosterWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        guard tvSoundBoosterWriteContextIsAvailable, let booster = audioFeatures.tvSoundBooster,
              booster.parameterValue == tvSoundBoosterWriteBaseline,
              pendingChanges[.tvSoundBooster] == settingValue(payload, setting: .tvSoundBooster) else { return false }
        return booster.setPayload(enabled: payload[2] == 0) == payload || booster.setPayload(delay: Int(payload[3])) == payload
    }

    var canSetSoundFieldOptimization: Bool {
        systemControlContextIsAvailable && pendingChanges[.soundFieldOptimization] == nil
            && unconfirmedChanges[.soundFieldOptimization] == nil
            && audioFeatures.soundFieldOptimization?.available == true
            && audioFeatures.soundFieldOptimization?.enabled != nil
    }

    func setSoundFieldOptimization(_ enabled: Bool) {
        guard canSetSoundFieldOptimization, let payload = audioFeatures.soundFieldOptimization?.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .soundFieldOptimization)
    }

    private func soundFieldOptimizationWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        systemControlContextIsAvailable && pendingChanges[.soundFieldOptimization] == Array(payload.dropFirst(2))
            && audioFeatures.soundFieldOptimization?.setPayload(enabled: payload[2] == 0) == payload
    }

    func canSetUpmix(_ variant: SonyUpmix.Variant, mode: SonyUpmix.Mode) -> Bool {
        let setting = Setting.upmix(variant)
        return systemControlContextIsAvailable && pendingChanges[setting] == nil && unconfirmedChanges[setting] == nil
            && audioFeatures.upmix[variant]?.setPayload(mode) != nil
    }

    func setUpmix(_ variant: SonyUpmix.Variant, mode: SonyUpmix.Mode) {
        guard canSetUpmix(variant, mode: mode), let payload = audioFeatures.upmix[variant]?.setPayload(mode) else { return }
        sendSetting(payload, setting: .upmix(variant))
    }

    private func upmixWriteIsCurrent(_ payload: [UInt8], variant: SonyUpmix.Variant) -> Bool {
        guard systemControlContextIsAvailable, let mode = variant.mode(payload[2]),
              let upmix = audioFeatures.upmix[variant] else { return false }
        return upmix.setPayload(mode) == payload && pendingChanges[.upmix(variant)] == Array(payload.dropFirst(2))
    }

    var backgroundMusicConnectionRestriction: String? { leAudioUnavailableReason(.backgroundMusic) }

    var canSetBackgroundMusic: Bool {
        systemControlContextIsAvailable && backgroundMusicConnectionRestriction == nil
            && audioFeatures.backgroundMusic?.canEdit == true
            && pendingChanges[.backgroundMusic] == nil && unconfirmedChanges[.backgroundMusic] == nil
    }

    func setBackgroundMusic(_ enabled: Bool) {
        guard canSetBackgroundMusic, let music = audioFeatures.backgroundMusic,
              let payload = music.setPayload(enabled: enabled) else { return }
        backgroundMusicWriteBaseline = music.parameterValue
        sendSetting(payload, setting: .backgroundMusic)
    }

    func setBackgroundMusicRoom(_ room: SonyBackgroundMusic.Room) {
        guard canSetBackgroundMusic, let music = audioFeatures.backgroundMusic,
              let payload = music.setPayload(room: room) else { return }
        backgroundMusicWriteBaseline = music.parameterValue
        sendSetting(payload, setting: .backgroundMusic)
    }

    private func backgroundMusicWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        guard systemControlContextIsAvailable, backgroundMusicConnectionRestriction == nil,
              let music = audioFeatures.backgroundMusic, music.inquiry == payload[1],
              music.parameterValue == backgroundMusicWriteBaseline,
              pendingChanges[.backgroundMusic] == Array(payload.dropFirst(2)) else { return false }
        return music.setPayload(enabled: payload[2] == 0) == payload
            || SonyBackgroundMusic.Room(rawValue: payload[3]).flatMap(music.setPayload(room:)) == payload
    }

    private var listeningModeSettings: [Setting] {
        [.backgroundMusic, .upmix(.cinema), .upmix(.series), .voiceContents, .soundLeakageReduction]
    }

    var isChangingListeningMode: Bool {
        listeningModeSettings.contains { pendingChanges[$0] != nil }
    }

    var listeningModeErrors: [String] {
        listeningModeSettings.compactMap { settingErrors[$0] }
    }

    func canSetListeningMode(_ mode: SonyListeningMode) -> Bool {
        guard !isChangingListeningMode, !listeningModeSettings.contains(where: { unconfirmedChanges[$0] != nil }) else { return false }
        let changes = audioFeatures.listeningModeChanges(to: mode)
        return !changes.isEmpty && changes.allSatisfy { change in
            switch change {
            case .backgroundMusic: canSetBackgroundMusic
            case .voiceContents(let enabled): voiceContentsPayload(enabled: enabled) != nil && canSetVoiceContents
            case .soundLeakageReduction(let enabled): soundLeakageReductionPayload(enabled: enabled) != nil && canSetSoundLeakageReduction
            case .upmix(let variant, let mode): canSetUpmix(variant, mode: mode)
            }
        }
    }

    func setListeningMode(_ mode: SonyListeningMode) {
        guard canSetListeningMode(mode) else { return }
        for change in audioFeatures.listeningModeChanges(to: mode) {
            switch change {
            case .backgroundMusic(let enabled): setBackgroundMusic(enabled)
            case .voiceContents(let enabled): setVoiceContents(enabled)
            case .soundLeakageReduction(let enabled): setSoundLeakageReduction(enabled)
            case .upmix(let variant, let mode): setUpmix(variant, mode: mode)
            }
        }
    }

    func canToggleListeningModeAssignment(_ item: SonyListeningModeAssignments.Item) -> Bool {
        systemControlContextIsAvailable && pendingChanges[.listeningModeAssignments] == nil
            && unconfirmedChanges[.listeningModeAssignments] == nil
            && audioFeatures.listeningModeAssignments?.togglePayload(item) != nil
    }

    func toggleListeningModeAssignment(_ item: SonyListeningModeAssignments.Item) {
        guard canToggleListeningModeAssignment(item), let assignments = audioFeatures.listeningModeAssignments,
              let baseline = assignments.parameterValue, let payload = assignments.togglePayload(item) else { return }
        listeningModeAssignmentWrite = (item, baseline)
        sendSetting(payload, setting: .listeningModeAssignments)
    }

    private func listeningModeAssignmentWriteIsCurrent(_ payload: [UInt8]) -> Bool {
        guard systemControlContextIsAvailable, let write = listeningModeAssignmentWrite,
              let assignments = audioFeatures.listeningModeAssignments,
              assignments.parameterValue == write.baseline else { return false }
        return assignments.togglePayload(write.item) == payload
            && pendingChanges[.listeningModeAssignments] == settingValue(payload, setting: .listeningModeAssignments)
    }

    private func requestAuracast() {
        for query in auracast.queryPayloads { send(query, type: SonyAuracast.frameType) }
    }

    private var auracastContextIsAvailable: Bool {
        systemControlContextIsAvailable && hasCurrentTable2Capabilities
            && auracast.canOperate(leAudioEnabled: leAudioStandby.enabled)
    }

    var canSetAuracast: Bool {
        auracastContextIsAvailable && pendingChanges[.auracastScan] == nil && pendingChanges[.auracastReception] == nil
    }

    func setAuracastScan(start: Bool) {
        guard canSetAuracast, start != (auracast.scan == .scanning) else { return }
        sendSetting(auracast.scanPayload(start: start), setting: .auracastScan, type: SonyAuracast.frameType)
    }

    func setAuracastReception(_ operation: SonyAuracast.Reception, broadcastID: [UInt8], password: String = "") {
        guard canSetAuracast, auracastCanSendReception(operation, id: broadcastID, hasPassword: !password.isEmpty),
              let payload = auracast.receptionPayload(operation, broadcastID: broadcastID, password: password) else { return }
        sendSetting(payload, setting: .auracastReception, type: SonyAuracast.frameType)
    }

    private func auracastCanSendReception(_ operation: SonyAuracast.Reception, id: [UInt8], hasPassword: Bool) -> Bool {
        if operation == .stop { return auracast.current?.id == id }
        return auracast.current?.id != id && auracast.broadcasts.contains {
            $0.id == id && ($0.protection != .password || hasPassword)
        }
    }

    private func auracastSetting(type: UInt8, payload: [UInt8]) -> Setting? {
        guard type == SonyAuracast.frameType else { return nil }
        if payload.starts(with: SonyAuracast.scanPrefix), payload.count == 3 { return .auracastScan }
        if payload.starts(with: SonyAuracast.receptionPrefix), payload.count >= 19 { return .auracastReception }
        return nil
    }

    private func auracastWriteIsCurrent(_ payload: [UInt8], setting: Setting) -> Bool {
        guard auracastContextIsAvailable, pendingChanges[setting] == settingValue(payload, setting: setting) else { return false }
        if setting == .auracastScan { return (payload[2] == 0) != (auracast.scan == .scanning) }
        guard let operation = SonyAuracast.Reception(rawValue: payload[2]) else { return false }
        return auracastCanSendReception(operation, id: Array(payload[3..<18]), hasPassword: payload[18] != 0)
    }

    private func receiveAuracast(_ payload: [UInt8], type: UInt8) -> Bool {
        guard type == SonyAuracast.frameType, hasCurrentTable2Capabilities, let report = auracast.report(payload) else { return false }
        let query: [UInt8]? = switch report {
        case .availability: auracast.statusQuery
        case .reception: auracast.variant == .standard ? SonyAuracast.receptionQuery : nil
        default: nil
        }
        var read: SystemRead?
        if payload[0] == 0x73 || payload[0] == 0x77 {
            guard let query else { return true }
            let key = [type] + query
            guard let currentRead = systemReads[key], currentRead.transmitted,
                  receivedAfter(currentRead.transmissionOrdinal) else { return true }
            systemReads.removeValue(forKey: key)?.timeout?.cancel()
            if currentRead.isObsolete || currentRead.timedOut {
                send(query, type: type)
                return true
            }
            read = currentRead
        } else if let query {
            let key = [type] + query
            if receivedAfter(systemReads[key]?.transmissionOrdinal) { systemReads[key]?.isObsolete = true }
        }
        let setting = Setting.auracastReception
        let receptionRequest = pendingChanges[setting] ?? unconfirmedChanges[setting]
        if case .result(let result, let id) = report {
            guard receivedAfter(settingTransmissionOrdinals[setting]), receptionRequest == [0] + id else { return true }
            let error: String
            switch result {
            case .passwordRequired: error = String(localized: "This broadcast requires a password.")
            case .incorrectPassword: error = String(localized: "The broadcast password is incorrect.")
            case .notFound: error = String(localized: "The speaker could not find the broadcast.")
            default: return true
            }
            unconfirmedChanges[setting] = nil
            settingTimeouts.removeValue(forKey: setting)?.cancel()
            settingRefreshes.removeValue(forKey: setting)?.cancel()
            let requestID = settingRequests[setting]
            pendingChanges[setting] = nil
            settingRequests[setting] = nil
            settingTransmissionOrdinals[setting] = nil
            settingErrors[setting] = error
            finishSettingIntent(setting, requestID: requestID, error: HeadphoneControlError(message: error))
        }
        var updated = auracast
        updated.update(report)
        if updated != auracast { auracast = updated }
        lastSyncDate = Date()
        switch report {
        case .scan(let status):
            if status == .scanning { confirmSetting(.auracastScan, value: [0]) }
            if status == .stopped || status == .timedOut || status == .receptionRequested {
                confirmSetting(.auracastScan, value: [1])
            }
        case .reception(let receiving, let broadcast):
            if read == nil || read?.requestID == settingRequests[setting] || read?.resolvesUnconfirmed == true {
                if let receiving, let receptionRequest {
                    let id = receiving ? broadcast.id : Array(receptionRequest.dropFirst())
                    confirmSetting(setting, value: [receiving ? 0 : 1] + id)
                }
            }
        default: break
        }
        return true
    }

    private var karaokeContextIsReady: Bool {
        systemControlContextIsAvailable && table2CapabilitiesSession == controlSession
            && karaoke.query(.scoring).map { lightingReads[$0]?.timedOut != true } == true
    }

    func canSetKaraoke(_ setting: SonyKaraoke.Setting) -> Bool {
        let pending = Setting.speakerKaraoke(setting)
        return karaokeContextIsReady && pendingChanges[pending] == nil && unconfirmedChanges[pending] == nil
            && karaoke.query(setting).map { lightingReads[$0]?.timedOut != true } == true
    }

    func setKaraokeControls(_ changes: [SonyKaraoke.Item: Int]) {
        guard canSetKaraoke(.controls), let payload = karaoke.controlsPayload(changes) else { return }
        karaokeControlsBeforeWrite = karaoke.current(.controls)
        sendSetting(payload, setting: .speakerKaraoke(.controls), type: SonyKaraoke.frameType)
    }

    func setKaraokeScoring(_ next: SonyKaraoke.Scoring) {
        guard canSetKaraoke(.scoring), let payload = karaoke.scoringPayload(next) else { return }
        sendSetting(payload, setting: .speakerKaraoke(.scoring), type: SonyKaraoke.frameType)
    }

    func setLiveKaraoke(_ enabled: Bool) {
        guard canSetKaraoke(.live), let payload = karaoke.livePayload(enabled) else { return }
        sendSetting(payload, setting: .speakerKaraoke(.live), type: SonyKaraoke.frameType)
    }

    func canPlayKaraokeSample(_ sample: SonyKaraoke.Sample) -> Bool {
        karaokeContextIsReady && karaoke.samplePayload(sample) != nil
    }

    func playKaraokeSample(_ sample: SonyKaraoke.Sample) {
        guard karaokeContextIsReady, let payload = karaoke.samplePayload(sample) else { return }
        send(payload, type: SonyKaraoke.frameType)
    }

    private func karaokeSampleIsCurrent(_ payload: [UInt8]) -> Bool {
        guard karaokeContextIsReady, let sample = SonyKaraoke.Sample(rawValue: payload[2]) else { return false }
        return karaoke.samplePayload(sample) == payload
    }

    var canSetDJControl: Bool {
        systemControlContextIsAvailable && table2CapabilitiesSession == controlSession
            && pendingChanges[.speakerDJ] == nil && unconfirmedChanges[.speakerDJ] == nil
            && djControl.parameterQuery.map { lightingReads[$0]?.timedOut != true } == true
    }

    func setDJEffect(_ effect: SonyDJControl.Effect, bands: [UInt8]? = nil) {
        guard canSetDJControl, let payload = djControl.setPayload(effect: effect, bands: bands),
              settingValue(payload, setting: .speakerDJ) != djControl.parameterValue else { return }
        finishDJControlDrag()
        sendSetting(payload, setting: .speakerDJ, type: SonyDJControl.frameType)
    }

    func updateDJControlDrag(x: Int, y: Int) {
        guard canSetDJControl, let effect = djControl.effect, effect.usesTouchPad,
              let move = djControl.touchPayload(operation: 2, x: x, y: y) else { return }
        updatePartyTouch(.dj(effect), move: move)
    }

    func playDJControlSample(_ index: Int) {
        guard partyLightingDrag == nil, canSetDJControl, let effect = djControl.effect,
              effect.samplePositions.indices.contains(index) else { return }
        let point = effect.samplePositions[index]
        guard let move = djControl.touchPayload(operation: 2, x: point[0], y: point[1]) else { return }
        updatePartyTouch(.dj(effect), move: move, sample: true)
    }

    func finishDJControlDrag() {
        if case .dj = partyLightingDrag?.target { finishPartyTouch() }
    }

    func canSetSpeakerLighting(_ parameter: SonySpeakerLighting.Parameter) -> Bool {
        let setting = Setting.speakerLighting(parameter)
        return systemControlContextIsAvailable && table2CapabilitiesSession == controlSession
            && pendingChanges[setting] == nil && unconfirmedChanges[setting] == nil
            && lightingReads[parameter.query]?.timedOut != true
    }

    func setSpeakerLighting(_ parameter: SonySpeakerLighting.Parameter, value: [UInt8]) {
        let colorWasPreviewed = parameter == .customColor && (lightingColorPreviewWasSent
            || commandQueue.pending.map(isLightingColorPreview) == true)
        if parameter == .customColor || parameter == .colorType { cancelSpeakerLightingColorPreview() }
        if parameter == .party { finishPartyLightingDrag() }
        guard canSetSpeakerLighting(parameter), colorWasPreviewed || speakerLighting.value(parameter) != value,
              let payload = speakerLighting.setPayload(parameter, value: value) else { return }
        if payload == [0x78, 1, 0] {
            send(payload, type: SonySpeakerLighting.frameType)
        } else {
            sendSetting(payload, setting: .speakerLighting(parameter), type: SonySpeakerLighting.frameType)
        }
    }

    func setPartyLightingColor(_ color: SonySpeakerLighting.RGB, x: Int, y: Int) {
        guard canSetSpeakerLighting(.party),
              speakerLighting.partyColorPayload(operation: 2, x: x, y: y, color: color) != nil else { return }
        updatePartyLightingDrag(color, x: x, y: y)
        if let drag = partyLightingDrag, case .lighting = drag.target, !drag.ending {
            send(drag.move, type: SonySpeakerLighting.frameType)
            finishPartyLightingDrag()
        }
    }

    func updatePartyLightingDrag(_ color: SonySpeakerLighting.RGB, x: Int, y: Int) {
        guard canSetSpeakerLighting(.party), let item = speakerLighting.partyItem,
              let move = speakerLighting.partyColorPayload(operation: 2, x: x, y: y, color: color) else { return }
        updatePartyTouch(.lighting(item), move: move)
    }

    private func updatePartyTouch(_ target: PartyLightingDrag.Target, move: [UInt8], sample: Bool = false) {
        if let drag = partyLightingDrag {
            guard drag.target == target, !drag.ending else { return }
            partyLightingDrag?.move = move
            return
        }
        let drag = PartyLightingDrag(target: target, move: move)
        partyLightingDrag = drag
        send(drag.payload(operation: 0), type: SonySpeakerLighting.frameType)
        if sample {
            partyLightingClock = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                self?.finishDJControlDrag()
            }
            return
        }
        partyLightingClock = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self else { return }
                self.flushPartyLightingMove()
            }
        }
    }

    private func flushPartyLightingMove() {
        guard let drag = partyLightingDrag, !drag.ending else { return }
        guard partyTouchIsAvailable(drag.target) else {
            finishPartyTouch()
            return
        }
        if drag.started, commandQueue.pending == nil { send(drag.move, type: SonySpeakerLighting.frameType) }
    }

    func finishPartyLightingDrag() {
        if case .lighting = partyLightingDrag?.target { finishPartyTouch() }
    }

    private func finishPartyTouch() {
        partyLightingClock?.cancel()
        partyLightingClock = nil
        guard let drag = partyLightingDrag, !drag.ending else { return }
        partyLightingDrag?.ending = true
        send(drag.payload(operation: 1), type: SonySpeakerLighting.frameType)
    }

    private func clearPartyLightingDrag() {
        partyLightingClock?.cancel()
        partyLightingClock = nil
        partyLightingDrag = nil
    }

    private func partyLightingWriteIsCurrent(_ frame: SonyFrame) -> Bool {
        guard let drag = partyLightingDrag, table2CapabilitiesSession == controlSession,
              frame.payload[1] == drag.move[1] else { return false }
        if frame.payload[2] == 1 { return drag.started }
        return (frame.payload[2] == 0 || drag.started) && partyTouchIsAvailable(drag.target)
    }

    private func partyTouchIsAvailable(_ target: PartyLightingDrag.Target) -> Bool {
        switch target {
        case .lighting(let item):
            canSetSpeakerLighting(.party) && speakerLighting.currentPartyPalette != nil && speakerLighting.partyItem == item
        case .dj(let effect):
            canSetDJControl && djControl.available == true && djControl.effect == effect
        }
    }

    private func discardPartyLightingWrite(_ frame: SonyFrame) {
        if frame.payload[2] != 2 { clearPartyLightingDrag() }
        if let next = commandQueue.discardUnsentPending() { transmit(next) }
    }

    func previewSpeakerLightingColor(_ color: SonySpeakerLighting.RGB) {
        guard canSetSpeakerLighting(.customColor),
              speakerLighting.setPayload(.customColor, value: color.bytes, notify: false) != nil else { return }
        isPreviewingLightingColor = true
        lightingColorPreview = color
        guard lightingColorPreviewClock == nil else { return }
        lightingColorPreviewClock = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, !self.flushLightingColorPreview() else { return }
            }
        }
    }

    private func flushLightingColorPreview() -> Bool {
        guard canSetSpeakerLighting(.customColor), let color = lightingColorPreview,
              let payload = speakerLighting.setPayload(.customColor, value: color.bytes, notify: false) else {
            cancelSpeakerLightingColorPreview()
            return true
        }
        guard commandQueue.pending == nil, lightingReads[SonySpeakerLighting.Parameter.customColor.query] == nil else { return false }
        send(payload, type: SonySpeakerLighting.frameType)
        lightingColorPreview = nil
        lightingColorPreviewClock?.cancel()
        lightingColorPreviewClock = nil
        return true
    }

    func cancelSpeakerLightingColorPreview() {
        lightingColorPreviewClock?.cancel()
        lightingColorPreviewClock = nil
        lightingColorPreview = nil
        isPreviewingLightingColor = false
    }

    private func isLightingColorPreview(_ frame: SonyFrame) -> Bool {
        frame.type == SonySpeakerLighting.frameType && frame.payload.prefix(3) == [0xF8, 0x11, 1]
    }

    var lightingModeAlertRequestID: UUID? {
        lightingModeAlert == nil ? nil : settingRequests[.speakerLighting(.mode)]
    }

    func respondToLightingModeAlert(_ alert: SonyConnectionAlert, action: SonyConnectionAlertAction, requestID: UUID?) {
        guard lightingModeAlert == alert, let requestID, requestID == lightingModeAlertRequestID,
              systemControlContextIsAvailable, let payload = alert.replyPayload(action) else { return }
        lightingModeAlert = nil
        lightingModeAlertReply = (payload, requestID)
        send(payload)
    }

    private func lightingWriteIsCurrent(_ frame: SonyFrame, setting: Setting) -> Bool {
        guard systemControlContextIsAvailable, table2CapabilitiesSession == controlSession else { return false }
        if setting == .speakerDJ {
            return pendingChanges[setting] == settingValue(frame.payload, setting: setting)
                && djControl.acceptsSetPayload(frame.payload)
        }
        if case .speakerKaraoke(let karaokeSetting) = setting {
            return karaokeContextIsReady && pendingChanges[setting] == settingValue(frame.payload, setting: setting)
                && (karaokeSetting != .controls || karaokeControlsBeforeWrite == karaoke.current(.controls))
                && karaoke.acceptsSetPayload(frame.payload, setting: karaokeSetting)
        }
        guard case .speakerLighting(let parameter) = setting else { return false }
        if frame.type == 0x0C {
            return lightingModeAlertReply?.payload == frame.payload
                && lightingModeAlertReply?.requestID == settingRequests[setting]
        }
        let value = settingValue(frame.payload, setting: setting)
        if isLightingColorPreview(frame) {
            return isPreviewingLightingColor && canSetSpeakerLighting(.customColor)
                && speakerLighting.setPayload(parameter, value: value, notify: false) == frame.payload
        }
        return speakerLighting.setPayload(parameter, value: value) == frame.payload
            && (frame.payload == [0x78, 1, 0] || pendingChanges[setting] == value)
    }

    private func discardLightingWrite(_ frame: SonyFrame, setting: Setting) {
        if frame.payload == [0x78, 1, 0] || isLightingColorPreview(frame) {
            if let next = commandQueue.discardUnsentPending() { transmit(next) }
            return
        }
        if frame.type == 0x0C { lightingModeAlertReply = nil }
        let error = switch setting {
        case .speakerDJ: String(localized: "DJ Control became unavailable before the change could be sent.")
        case .speakerKaraoke: String(localized: "Karaoke became unavailable before the change could be sent.")
        default: String(localized: "Lighting settings became unavailable before the change could be sent.")
        }
        discardUnsentSetting(setting, error: error)
    }

    var canSetAutoStandby: Bool {
        systemControlContextIsAvailable && pendingChanges[.autoStandby] == nil && unconfirmedChanges[.autoStandby] == nil
            && powerFeatures.autoStandby?.setPayload(enabled: true) != nil
    }

    func setAutoStandby(_ enabled: Bool) {
        guard canSetAutoStandby, let state = powerFeatures.autoStandby, state.enabled != enabled,
              let payload = state.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .autoStandby, type: 0x0E)
    }

    var canSetStamina: Bool {
        systemControlContextIsAvailable && fixedAlertsEnabled && supportedFunctions.contains(0x90)
            && pendingChanges[.stamina] == nil && unconfirmedChanges[.stamina] == nil
            && powerFeatures.stamina?.setPayload(enabled: true) != nil
    }

    func setStamina(_ enabled: Bool, session: UInt64) {
        guard session == controlSession, canSetStamina, let state = powerFeatures.stamina, state.enabled != enabled,
              let payload = state.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .stamina)
    }

    var canSetTouchPanelBacklight: Bool {
        systemControlContextIsAvailable && pendingChanges[.touchPanelBacklight] == nil && unconfirmedChanges[.touchPanelBacklight] == nil
            && powerFeatures.touchPanelBacklight?.setPayload(enabled: true) != nil
    }

    func setTouchPanelBacklight(_ enabled: Bool) {
        guard canSetTouchPanelBacklight,
              let state = powerFeatures.touchPanelBacklight, state.enabled != enabled,
              let payload = state.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .touchPanelBacklight)
    }

    private var powerSaveChangeIsPending: Bool {
        pendingChanges[.autoPowerSave] != nil || pendingChanges[.powerSaveEffect] != nil
            || unconfirmedChanges[.autoPowerSave] != nil || unconfirmedChanges[.powerSaveEffect] != nil
    }

    var canSetAutoPowerSave: Bool {
        systemControlContextIsAvailable && !powerSaveChangeIsPending
            && powerFeatures.autoPowerSave?.setPayload(enabled: true) != nil
    }

    var canCancelPowerSaveEffect: Bool {
        systemControlContextIsAvailable && !powerSaveChangeIsPending
            && powerFeatures.autoPowerSave?.cancelEffectPayload != nil
    }

    func setBatteryCare(_ enabled: Bool) {
        guard canSetBatteryCare,
              let state = powerFeatures.batteryCare, state.enabled != enabled,
              let payload = state.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .batteryCare, type: state.frameType)
    }

    func setAutoPowerSave(_ enabled: Bool) {
        guard canSetAutoPowerSave,
              let state = powerFeatures.autoPowerSave, state.enabled != enabled,
              let payload = state.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .autoPowerSave)
    }

    func cancelPowerSaveEffect() {
        guard canCancelPowerSaveEffect,
              let payload = powerFeatures.autoPowerSave?.cancelEffectPayload else { return }
        sendSetting(payload, setting: .powerSaveEffect)
    }

    private var sidetoneIsAvailable: Bool {
        systemControlContextIsAvailable && systemFeatures.generalSettingsAreIdentified
            && systemFeatures.sidetone?.available == true && systemFeatures.sidetone?.enabled != nil
    }

    var canSetSidetone: Bool {
        sidetoneIsAvailable && pendingChanges[.sidetone] == nil && unconfirmedChanges[.sidetone] == nil
    }

    func setSidetone(_ enabled: Bool) {
        guard canSetSidetone, systemFeatures.sidetone?.enabled != enabled,
              let payload = systemFeatures.sidetoneSetPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .sidetone)
    }

    private var systemControlContextIsAvailable: Bool {
        isReady && (protocolInformation?.generation == .v2 || protocolInformation?.generation == .v1)
            && powerOffState == nil && !isRunningHeadphoneTest
            && connectionTransition?.isFinished != false && sourceTransition?.isFinished != false
            && deviceActionTransition?.isFinished != false && multipointTransition?.isFinished != false
    }

    private var touchChangeIsPending: Bool {
        pendingChanges[.touchAssignments] != nil || pendingChanges[.touchCustomActions] != nil
            || unconfirmedChanges[.touchAssignments] != nil || unconfirmedChanges[.touchCustomActions] != nil
    }

    func canSetTouchAssignment(key: UInt8) -> Bool {
        systemControlContextIsAvailable && !touchChangeIsPending && touchAssignments.isAvailable(key: key)
    }

    func canSetTouchAction(key: UInt8, action: UInt8) -> Bool {
        guard protocolInformation?.generation == .v2, systemControlContextIsAvailable, !touchChangeIsPending else { return false }
        return touchAssignments.customizableActions(key: key).contains {
            $0.action == action && $0.functions.contains { touchAssignments.setActionPayload(key: key, action: action, function: $0) != nil }
        }
    }

    func setTouchAssignment(key: UInt8, preset: UInt8) {
        guard canSetTouchAssignment(key: key), let selection = touchAssignments.selectedPresets,
              touchAssignments.selectedPreset(key: key) != preset,
              let payload = touchAssignments.setPayload(key: key, preset: preset) else { return }
        queuedTouchChange = (key, selection, [])
        sendSetting(payload, setting: .touchAssignments)
    }

    func setTouchAction(key: UInt8, action: UInt8, function: UInt8) {
        guard canSetTouchAction(key: key, action: action), let selection = touchAssignments.selectedPresets,
              let payload = touchAssignments.setActionPayload(key: key, action: action, function: function),
              touchAssignments.reportedFunction(preset: payload[3], action: action) != function else { return }
        queuedTouchChange = (key, selection, Set(touchAssignments.keysUsingPreset(payload[3]).map(\.key)))
        sendSetting(payload, setting: .touchCustomActions)
    }

    func setVoiceGuidance(_ enabled: Bool) {
        guard systemControlContextIsAvailable, pendingChanges[.voiceGuidance] == nil, unconfirmedChanges[.voiceGuidance] == nil,
              pendingChanges[.voiceGuidanceLanguage] == nil, unconfirmedChanges[.voiceGuidanceLanguage] == nil,
              voiceGuidance.enabled != enabled, let payload = voiceGuidance.setEnabledPayload(enabled) else { return }
        sendSetting(payload, setting: .voiceGuidance, type: 0x0E)
    }

    func setVoiceGuidanceLanguage(_ language: UInt8) {
        guard systemControlContextIsAvailable, pendingChanges[.voiceGuidance] == nil, unconfirmedChanges[.voiceGuidance] == nil,
              pendingChanges[.voiceGuidanceLanguage] == nil, unconfirmedChanges[.voiceGuidanceLanguage] == nil,
              voiceGuidance.currentLanguage != language, let payload = voiceGuidance.setLanguagePayload(language) else { return }
        sendSetting(payload, setting: .voiceGuidanceLanguage, type: 0x0E)
    }

    func setVoiceGuidanceVolume(_ volume: Int, playTestAudio: Bool = false) {
        guard systemControlContextIsAvailable, pendingChanges[.voiceGuidanceVolume] == nil, unconfirmedChanges[.voiceGuidanceVolume] == nil,
              voiceGuidance.volume != volume || playTestAudio,
              let payload = voiceGuidance.setVolumePayload(volume, playTestAudio: playTestAudio) else { return }
        sendSetting(payload, setting: .voiceGuidanceVolume, type: 0x0E)
    }

    func setVoiceGuidanceTone(_ tone: SonyVoiceGuidance.Tone, enabled: Bool) {
        let setting = Setting.voiceGuidanceTone(tone)
        guard systemControlContextIsAvailable, pendingChanges[setting] == nil, unconfirmedChanges[setting] == nil,
              voiceGuidance.toneEnabled[tone] != enabled, let payload = voiceGuidance.setTonePayload(tone, enabled: enabled) else { return }
        sendSetting(payload, setting: setting, type: 0x0E)
    }

    private func voiceGuidanceSetting(for inquiry: UInt8) -> Setting? {
        switch inquiry {
        case 2 where pendingChanges[.voiceGuidanceLanguage] != nil || unconfirmedChanges[.voiceGuidanceLanguage] != nil:
            .voiceGuidanceLanguage
        case 0...3: .voiceGuidance
        case 0x20, 0x21: .voiceGuidanceVolume
        default: SonyVoiceGuidance.Tone(rawValue: inquiry).map(Setting.voiceGuidanceTone)
        }
    }

    func refreshSoundPressure(automatically: Bool = false) {
        guard canRefreshSoundPressure, let payload = soundPressure.levelQueryPayload,
              !automatically || (!soundPressureAutomaticRefreshSuspended
            && soundPressureReadError == nil && soundPressure.intervalSeconds != nil) else { return }
        if let interval = soundPressure.intervalSeconds, let lastSoundPressureRequest,
           lastSoundPressureRequest.duration(to: .now) < .seconds(interval) { return }
        if !automatically { soundPressureAutomaticRefreshSuspended = false }
        soundPressureReadError = nil
        soundPressureRead = SoundPressureRead(generation: soundPressureGeneration)
        send(payload, type: 0x0E)
    }

    func setSoundPressureMode(_ mode: SonySoundPressureMode) {
        guard canChangeSoundPressureMode, soundPressure.mode != mode,
              let payload = soundPressure.modePayload(mode) else { return }
        sendSetting(payload, setting: .soundPressureMode, type: 0x0E)
    }

    func enableMaxVolume() {
        guard canConfigureMaxVolume, let payload = volumeProtection.enablePayload else { return }
        sendSetting(payload, setting: .maxVolumeEnabled, type: 0x0E)
    }

    var canSetAdaptiveVolumeWithLimitation: Bool {
        adaptiveVolumeWithLimitationWriteIsAvailable && adaptiveVolumeWithLimitation.enabled != nil
            && pendingChanges[.adaptiveVolumeWithLimitation] == nil && unconfirmedChanges[.adaptiveVolumeWithLimitation] == nil
    }

    private var adaptiveVolumeWithLimitationWriteIsAvailable: Bool {
        systemControlContextIsAvailable && hasCurrentTable2Capabilities && fixedAlertsEnabled
            && adaptiveVolumeWithLimitation.available == true
    }

    func setAdaptiveVolumeWithLimitation(_ enabled: Bool) {
        guard canSetAdaptiveVolumeWithLimitation, adaptiveVolumeWithLimitation.enabled != enabled,
              let payload = adaptiveVolumeWithLimitation.setPayload(enabled: enabled) else { return }
        sendSetting(payload, setting: .adaptiveVolumeWithLimitation, type: 0x0E)
    }

    private func adaptiveVolumeWriteIsCurrent(_ frame: SonyFrame) -> Bool {
        let setting = Setting.adaptiveVolumeWithLimitation
        if frame.type == 0x0C {
            guard let reply = adaptiveVolumeCautionReply else { return false }
            return systemControlContextIsAvailable && hasCurrentTable2Capabilities && adaptiveVolumeWithLimitation.isSupported
                && reply.requestID == settingRequests[setting] && reply.payload == frame.payload && pendingChanges[setting] == [0]
        }
        guard adaptiveVolumeWithLimitationWriteIsAvailable, frame.payload.count == 3 else { return false }
        return adaptiveVolumeWithLimitation.setPayload(enabled: frame.payload[2] == 0) == frame.payload
            && pendingChanges[setting] == [frame.payload[2]]
    }

    var adaptiveVolumeCautionRequestID: UUID? {
        adaptiveVolumeCaution == nil ? nil : settingRequests[.adaptiveVolumeWithLimitation]
    }

    func acknowledgeAdaptiveVolumeCaution(_ caution: SonyConnectionAlert, requestID: UUID?) {
        let setting = Setting.adaptiveVolumeWithLimitation
        guard adaptiveVolumeCaution == caution, let requestID, requestID == adaptiveVolumeCautionRequestID,
              systemControlContextIsAvailable, hasCurrentTable2Capabilities else { return }
        adaptiveVolumeCaution = nil
        if let payload = caution.replyPayload(.positive) {
            adaptiveVolumeCautionReply = (payload, requestID)
            send(payload)
        } else {
            unconfirmedChanges[setting] = pendingChanges[setting]
            pendingChanges[setting] = nil
            settingRequests[setting] = nil
            send(SonyAdaptiveVolumeWithLimitation.parameterQuery, type: 0x0E)
        }
    }

    private func receiveAdaptiveVolumeWithLimitation(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[1] == 0x04, [0xF3, 0xF5, 0xF7, 0xF9].contains(payload[0]) else { return false }
        guard hasCurrentTable2Capabilities, adaptiveVolumeWithLimitation.isSupported else { return true }
        let notification = payload[0] == 0xF5 || payload[0] == 0xF9
        let query: [UInt8] = [payload[0] - (notification ? 3 : 1), 0x04]
        let key: [UInt8] = [0x0E] + query
        let read = notification ? nil : systemReads[key]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var updated = adaptiveVolumeWithLimitation
        guard updated.update(payload) else { return true }
        if notification {
            if systemReads[key]?.transmitted == true, receivedAfter(systemReads[key]?.transmissionOrdinal) {
                systemReads[key]?.isObsolete = true
            }
        } else {
            systemReads.removeValue(forKey: key)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query, type: 0x0E)
                return true
            }
        }
        let setting = Setting.adaptiveVolumeWithLimitation
        let isParameter = query == SonyAdaptiveVolumeWithLimitation.parameterQuery
        if isParameter, adaptiveVolumeCaution != nil || adaptiveVolumeCautionReply != nil { return true }
        adaptiveVolumeWithLimitation = updated
        lastSyncDate = Date()
        clearSystemReadError(setting)
        guard isParameter else { return true }
        if notification || (read?.requestID != nil && read?.requestID == settingRequests[setting]) {
            confirmSetting(setting, value: [payload[2]])
        }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
           notification || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if let read, pendingChanges[setting] != nil, read.requestID != settingRequests[setting] { send(query, type: 0x0E) }
        return true
    }

    func setMaxVolumePreset(_ preset: SonyVolumeProtection.LimitPreset) {
        guard canConfigureMaxVolume, let payload = volumeProtection.limitPayload(preset) else { return }
        sendSetting(payload, setting: .maxVolumePreset, type: 0x0E)
    }

    private func receiveVolumeProtection(_ payload: [UInt8]) -> Bool {
        var updated = volumeProtection
        guard updated.update(payload) else { return false }
        if payload[1] == 0x05 {
            switch payload[0] {
            case 0x53 where pendingChanges[.maxVolumeEnabled] != nil || unconfirmedChanges[.maxVolumeEnabled] != nil:
                return true
            case 0x57 where pendingChanges[.maxVolumePreset] != nil || unconfirmedChanges[.maxVolumePreset] != nil:
                return true
            case 0x55: confirmSetting(.maxVolumeEnabled, value: [payload[2]])
            case 0x59: confirmSetting(.maxVolumePreset, value: [payload[2]])
            default: break
            }
        }
        volumeProtection = updated
        return true
    }

    func canAcknowledgeUSBCaution(_ kind: SonyUSBProtection.Kind) -> Bool {
        systemControlContextIsAvailable && hasCurrentTable2Capabilities && commandQueue.pending == nil
            && usbProtection.acknowledgement(kind) != nil
    }

    func acknowledgeUSBCaution(_ kind: SonyUSBProtection.Kind, expectedSession: UInt64) {
        guard expectedSession == controlSession, canAcknowledgeUSBCaution(kind),
              let payload = usbProtection.acknowledgement(kind) else { return }
        send(payload)
    }

    func readExposure(current: Bool) {
        guard canReadExposure, let inquiry = soundPressure.inquiryType,
              let payload = current ? soundPressure.exposureQueryPayload : soundPressure.historyPayload(start: true) else { return }
        let read = ExposureRead(current: current, history: SonyExposureHistory(channelCount: inquiry.isMultiple(of: 2) ? 1 : 2))
        exposureReadError = nil
        exposureRead = read
        exposureRequest = read.id
        send(payload, type: 0x0E)
    }

    private func beginExposureRead() {
        exposureRead?.transmissionOrdinal = completedTransmissionOrdinal
        scheduleExposureTimeout()
    }

    private func scheduleExposureTimeout() {
        guard let id = exposureRequest, let deadline = exposureRead?.deadline else { return }
        exposureReadTimeout?.cancel()
        exposureTimeoutDeadline = min(deadline, .now() + 8)
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.exposureRequest == id, self.exposureTimeoutDeadline <= .now() else { return }
                self.finishExposureRead(error: String(localized: "Listening exposure did not finish loading. Reconnect to try again."))
            }
        }
        exposureReadTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: exposureTimeoutDeadline, execute: timeout)
    }

    private func finishExposureRead(error: String? = nil) {
        guard let read = exposureRead else { return }
        exposureReadTimeout?.cancel()
        exposureReadTimeout = nil
        exposureRead = nil
        exposureRequest = nil
        exposureReadError = error
        if error == nil {
            if read.current { currentExposure = read.history }
            else { exposureHistory = read.history }
        } else {
            exposureRequiresReconnect = true
            if !read.current, let payload = soundPressure.historyPayload(start: false) { send(payload, type: 0x0E) }
        }
    }

    private func receiveExposure(_ payload: [UInt8]) -> Bool {
        guard let batch = soundPressure.exposureBatch(payload) else { return false }
        let current = payload[0] == 0x53
        guard exposureRead?.current == current, receivedAfter(exposureRead?.transmissionOrdinal) else { return true }
        guard !batch.statuses.contains(.error), !batch.statuses.allSatisfy({ $0 == .disconnected }),
              current || !batch.statuses.contains(.notSending) else {
            finishExposureRead(error: String(localized: "The headphones could not return listening exposure. Reconnect to try again."))
            return true
        }
        guard exposureRead?.history.append(batch) == true else {
            finishExposureRead(error: String(localized: "The headphones returned too much listening history."))
            return true
        }
        if current || !batch.statuses.contains(.sending) { finishExposureRead() }
        else { scheduleExposureTimeout() }
        return true
    }

    var supportsEarbudFinding: Bool {
        EarbudFinderController.isSupported(model: deviceInformation.model, firmware: firmwareVersion)
    }

    var hasCurrentTable2Capabilities: Bool {
        guard let protocolInformation else { return false }
        return !protocolInformation.supportsTable2 || table2CapabilitiesSession == controlSession
    }

    var hasFailedTable2Discovery: Bool {
        guard !hasCurrentTable2Capabilities, let read = discoveryReads[[0x0E, 0x06, 0x00]] else { return false }
        return read.retryTransmitted && read.timeout == nil && !read.resolved
    }

    var canRetryDeviceDiscovery: Bool {
        hasFailedTable2Discovery && systemControlContextIsAvailable
            && pendingChanges.isEmpty && pendingPlaybackCommand == nil && !isApplyingChange
            && commandQueue.pending == nil && earbudFinder?.isBusy != true && earbudFinder?.mayBeRinging != true
    }

    func retryDeviceDiscovery() {
        guard canRetryDeviceDiscovery else { return }
        closeSonyLink()
        linkState = .disconnected
        connect()
        refresh()
    }

    var hasPendingWearingStatusRead: Bool { wearingStatusRead != nil }

    func beginEarbudFinder() -> Bool {
        if let earbudFinder {
            if !earbudFinder.needsNewControlSession {
                earbudFinder.prepareForPresentation()
                return true
            }
            if earbudFinder.isBusy || earbudFinder.mayBeRinging { return true }
        }
        guard supportsEarbudFinding else { return false }
        let finder = EarbudFinderController(headphones: self, simulated: isSimulated)
        earbudFinder = finder
        earbudFinderObservation = finder.$session
            .map { $0?.phase }
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
        return true
    }

    @discardableResult
    func refreshWearingStatus() -> UUID? {
        guard systemControlContextIsAvailable, isDeviceConnected, wearingStatus.isSupported,
              wearingStatusRead == nil, commandQueue.pending == nil else { return nil }
        invalidateWearingStatus()
        let read = WearingStatusRead(generation: wearingStatusGeneration)
        wearingStatusRead = read
        send(SonyWearingStatus.queryPayload, type: 0x0E)
        return read.id
    }

    private func invalidateWearingStatus() {
        wearingStatusGeneration += 1
        wearingStatusReadID = nil
        wearingStatus.invalidate()
    }

    private func beginWearingStatusRead() {
        guard let read = wearingStatusRead, !read.transmitted else { return }
        wearingStatusRead?.transmitted = true
        wearingStatusRead?.transmissionOrdinal = completedTransmissionOrdinal
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.wearingStatusRead?.id == read.id else { return }
                self.wearingStatusRead?.timedOut = true
                self.wearingStatusReadTimeout = nil
                self.invalidateWearingStatus()
            }
        }
        wearingStatusReadTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func receiveWearingStatus(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[1] == 0,
              payload[0] == 0xF3 || payload[0] == 0xF5 else { return false }
        guard payload.count == 3 else {
            invalidateWearingStatus()
            return true
        }
        if payload[0] == 0xF5 {
            wearingStatusGeneration += 1
            wearingStatusReadID = nil
            var updated = wearingStatus
            updated.invalidate()
            updated.update(payload)
            wearingStatus = updated
            return true
        }
        guard let read = wearingStatusRead, read.transmitted, receivedAfter(read.transmissionOrdinal) else { return true }
        wearingStatusReadTimeout?.cancel()
        wearingStatusReadTimeout = nil
        wearingStatusRead = nil
        guard !read.timedOut, read.generation == wearingStatusGeneration,
              systemControlContextIsAvailable, isDeviceConnected else { return true }
        if wearingStatus.update(payload) {
            wearingStatusReadID = read.id
        }
        return true
    }

    func invalidateSoundPressureReading() {
        soundPressureGeneration += 1
        soundPressure.invalidateReading()
    }

    private func beginSoundPressureRead() {
        guard let read = soundPressureRead else { return }
        soundPressureRead?.transmitted = true
        soundPressureRead?.transmissionOrdinal = completedTransmissionOrdinal
        lastSoundPressureRequest = .now
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.soundPressureRead?.id == read.id else { return }
                self.soundPressureRead?.timedOut = true
                self.soundPressureReadTimeout = nil
                self.verifyConnectionPreferenceIfNeeded()
                guard read.generation == self.soundPressureGeneration else { return }
                self.soundPressure.invalidateReading()
                self.soundPressureReadError = String(localized: "The listening level was not received. Reconnect the headphones to try again.")
            }
        }
        soundPressureReadTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func receiveSoundPressure(_ payload: [UInt8]) -> Bool {
        var updated = soundPressure
        guard updated.update(payload) else { return false }
        if payload[0] == 0x5B {
            guard let read = soundPressureRead, read.transmitted, receivedAfter(read.transmissionOrdinal) else { return true }
            soundPressureReadTimeout?.cancel()
            soundPressureReadTimeout = nil
            soundPressureRead = nil
            guard !read.timedOut, read.generation == soundPressureGeneration,
                  soundPressure.available == true, !soundPressure.isStopped,
                  connectionTransition?.isFinished != false, multipointTransition?.isFinished != false,
                  sourceTransition?.isFinished != false, deviceActionTransition?.isFinished != false else { return true }
        } else if updated.available != soundPressure.available
            || updated.measurementEnabled != soundPressure.measurementEnabled
            || updated.previewEnabled != soundPressure.previewEnabled
            || (payload[0] == 0x59 && (payload[2] > 1 || payload[3] > 1)) {
            soundPressureGeneration += 1
        }
        soundPressure = updated
        if payload[0] == 0x59, updated.mode != nil {
            confirmSetting(.soundPressureMode, value: Array(payload.dropFirst(2)))
        }
        return true
    }

    func controlPlayback(_ command: SonyPlaybackCommand) {
        guard canControlPlayback, let payload = playback.commandPayload(command) else { return }
        pendingPlaybackCommand = command
        queuedPlaybackSource = multipoint.selectedSource?.address
        send(payload)
    }

    func setPlaybackVolume(_ volume: Int, isCurrent: (() -> Bool)? = nil) {
        guard canControlMusicVolume, playback.volume != volume, let payload = playback.volumePayload(volume) else { return }
        queuedVolumeSource = multipoint.selectedSource?.address
        queuedMusicVolumeIsCurrent = isCurrent
        sendSetting(payload, setting: .playbackVolume)
    }

    func setCallVolume(_ volume: Int) {
        guard canControlCallVolume, playback.callVolume != volume, let payload = playback.callVolumePayload(volume) else { return }
        queuedVolumeSource = multipoint.selectedSource?.address
        sendSetting(payload, setting: .callVolume)
    }

    private func playbackVolumeSetting(_ payload: [UInt8]) -> Setting? {
        guard let query = playback.queryPayload(for: payload) else { return nil }
        if query == playback.musicVolumeQueryPayload { return .playbackVolume }
        return query == playback.callVolumeQueryPayload ? .callVolume : nil
    }

    private func settingValue(_ payload: [UInt8], setting: Setting) -> [UInt8] {
        switch setting {
        case .system(let feature) where protocolInformation?.generation == .v1
            && [.pauseOnRemoval, .speakToChat, .incomingCallVibration, .legacyPowerSavingMode].contains(feature):
            [payload[3] == 1 ? 0 : 1]
        case .voiceGuidance where voiceGuidance.generation == .v1: [payload[3] == 1 ? 0 : 1]
        case .voiceGuidance where payload[1] == 2: Array(payload.dropFirst(2))
        case .voiceGuidanceLanguage: Array(payload.dropFirst(2))
        case .playbackVolume: [payload[playback.generation == .v1 ? 3 : 2]]
        case .system, .voiceGuidance, .voiceGuidanceVolume, .voiceGuidanceTone, .callVolume, .batteryCare, .autoPowerSave, .touchPanelBacklight, .stamina,
             .powerSavingMode, .bluetoothStandby, .autoStandby: [payload[2]]
        case .dsee: protocolInformation?.generation == .v1 ? Array(payload.dropFirst()) : [payload[2]]
        case .automaticPowerOff, .voiceAssistant, .sidetone, .touchAssignments, .speakToChatOptions, .legacySoundEffect, .noiseToggle, .noiseTest: Array(payload.dropFirst())
        case .touchCustomActions: [payload[3], payload[5], payload[6]]
        case .noiseControl:
            if let state = SonyLegacyNoiseState(payload: payload), let standalone = standaloneNoiseControl(state.inquiryType),
               let mode = standalone.validatedMode(state) {
                [state.inquiryType, mode == .off ? 0 : 1] + (state.inquiryType == 3 ? [state.ambientID] : [])
            } else {
                protocolInformation?.generation == .v1 && payload.count == 8 && payload[2] == 0x11
                    ? [payload[1], 0x01] + payload.dropFirst(3) : Array(payload.dropFirst())
            }
        case .equalizer: equalizer.confirmationValue(payload)
        case .equalizerReadback: []
        case .turnKeyEQ: Array(payload[1..<(payload[1] == 0x32 ? 2 : 3)])
        case .ultSoundEffectAssignment: Array(payload.dropFirst(2))
        case .customSoundEffect: Array(payload.dropFirst())
        case .soundEffect, .customEQ: Array(payload.dropFirst(2))
        case .powerSaveEffect, .soundPressureMode, .maxVolumeEnabled, .maxVolumePreset, .musicHandover, .bassBoost, .soundLeakageReduction, .voiceContents,
             .lrBalanceCorrection, .microphoneOperation, .adaptiveVolumeWithLimitation:
            Array(payload.dropFirst(2))
        case .speakerLighting(let parameter): Array(payload.dropFirst(parameter == .customColor && payload[0] == 0xF8 ? 3 : 2))
        case .leAudioStandby, .auracastScan: [payload[2]]
        case .auracastReception: Array(payload[2..<18])
        case .speakerDJ, .speakerKaraoke, .tvSoundBooster, .soundFieldOptimization, .upmix, .backgroundMusic, .listeningModeAssignments:
            Array(payload.dropFirst(2))
        }
    }

    private func sendSetting(_ payload: [UInt8], setting: Setting, type: UInt8 = 0x0C) {
        guard powerOffState == nil, !isRunningHeadphoneTest || setting == .noiseTest else { return }
        guard deviceActionTransition?.isFinished != false else {
            settingErrors[setting] = String(localized: "Finish changing the device connection first.")
            return
        }
        guard connectionTransition?.isFinished != false else {
            settingErrors[setting] = String(localized: "Finish the current connection change first.")
            return
        }
        guard multipointTransition?.isFinished != false else {
            settingErrors[setting] = String(localized: "Finish changing device connections first.")
            return
        }
        settingErrors[setting] = nil
        acknowledgedNoiseSettings.remove(setting)
        noiseSettingConfirmations[setting] = nil
        unconfirmedChanges[setting] = nil
        settingTransmissionOrdinals[setting] = nil
        pendingChanges[setting] = settingValue(payload, setting: setting)
        let requestID = UUID()
        settingRequests[setting] = requestID
        if setting == .speakerLighting(.mode) { lightingModeAlertSeen = false }
        if setting == .adaptiveVolumeWithLimitation { adaptiveVolumeCautionSeen = false }
        if setting == .voiceAssistant { voiceAssistantSideAlertSeen = false }
        if setting == .stamina {
            staminaChange = SonyStaminaChange(requestID: requestID, session: controlSession, enabled: payload[2] == 0)
        }
        if setting == .bluetoothStandby {
            bluetoothStandbyChange = BluetoothStandbyChange(requestID: requestID, session: controlSession)
        }
        if setting == .batteryCare || setting == .autoPowerSave || setting == .powerSaveEffect || setting == .touchPanelBacklight || setting == .stamina
            || setting == .powerSavingMode || setting == .bluetoothStandby || setting == .autoStandby {
            powerRequestIDs[setting] = settingRequests[setting]
        }
        if setting == .equalizer { unconfirmedEqualizerRequestID = nil }
        send(payload, type: type)
    }

    private func beginSettingConfirmation(_ frame: SonyFrame) {
        if isLightingColorPreview(frame) { return }
        let payload: [UInt8]
        var type = frame.type
        if frame.type == 0x0C, let reply = voiceAssistantSideReply, frame.payload == reply.payload,
           reply.requestID == settingRequests[.voiceAssistant], let value = pendingChanges[.voiceAssistant] {
            voiceAssistantSideReply = nil
            if frame.payload.last == SonyVoiceAssistantSideAlert.Action.cancel.rawValue {
                pendingChanges[.voiceAssistant] = nil
                settingRequests[.voiceAssistant] = nil
                settingTransmissionOrdinals[.voiceAssistant] = nil
                send([0xF6, 0x04])
                return
            }
            payload = [0xF8] + value
        } else if frame.type == 0x0C, let reply = lightingModeAlertReply, frame.payload == reply.payload,
           reply.requestID == settingRequests[.speakerLighting(.mode)], let value = pendingChanges[.speakerLighting(.mode)] {
            lightingModeAlertReply = nil
            if frame.payload.last == SonyConnectionAlertAction.negative.rawValue {
                pendingChanges[.speakerLighting(.mode)] = nil
                settingRequests[.speakerLighting(.mode)] = nil
                settingTransmissionOrdinals[.speakerLighting(.mode)] = nil
                send(SonySpeakerLighting.Parameter.mode.query, type: SonySpeakerLighting.frameType)
                return
            }
            payload = [0xF8, SonySpeakerLighting.Parameter.mode.rawValue] + value
            type = SonySpeakerLighting.frameType
        } else if frame.type == 0x0C, let reply = adaptiveVolumeCautionReply, frame.payload == reply.payload,
                  reply.requestID == settingRequests[.adaptiveVolumeWithLimitation],
                  let value = pendingChanges[.adaptiveVolumeWithLimitation] {
            adaptiveVolumeCautionReply = nil
            payload = SonyAdaptiveVolumeWithLimitation.writePrefix + value
            type = 0x0E
        } else if frame.type == 0x0C, let change = staminaChange, frame.payload == change.replyPayload,
           change.requestID == settingRequests[.stamina], change.session == controlSession {
            payload = [0x28, 0x0E, change.enabled ? 0 : 1]
        } else if frame.type == 0x0C, let change = bluetoothStandbyChange, frame.payload == change.replyPayload,
                  change.requestID == settingRequests[.bluetoothStandby], change.session == controlSession,
                  let value = pendingChanges[.bluetoothStandby]?.first {
            payload = [0x28, 0x0D, value]
        } else {
            payload = frame.payload
        }
        guard payload.count >= 2 else { return }
        let setting: Setting
        let query: [UInt8]?
        if frame.type == 0x0C, payload == equalizer.parameterQueryPayload {
            guard equalizerRead?.setting == .equalizerReadback,
                  equalizerRead?.requestID == settingRequests[.equalizerReadback] else { return }
            setting = .equalizerReadback
            query = nil
        } else if payload.count < 3 {
            return
        } else if type == SonySpeakerLighting.frameType, let parameter = SonySpeakerLighting.Parameter.setting(payload) {
            setting = .speakerLighting(parameter)
            query = parameter.query
        } else if type == SonyDJControl.frameType, payload[0] == 0x78, payload[1] == djControl.inquiry {
            setting = .speakerDJ
            query = djControl.parameterQuery
        } else if type == 0x0C, payload.starts(with: SonyLEAudioStandby.writePrefix) {
            setting = .leAudioStandby
            query = SonyLEAudioStandby.Field.setting.inquiry
        } else if let auracastSetting = auracastSetting(type: type, payload: payload) {
            setting = auracastSetting
            query = setting == .auracastReception && auracast.variant == .standard ? SonyAuracast.receptionQuery : nil
        } else if type == SonyKaraoke.frameType, let karaokeSetting = karaoke.setting(forWrite: payload) {
            setting = .speakerKaraoke(karaokeSetting)
            query = karaoke.query(karaokeSetting)
        } else if payload[0] == 0x28, payload.count == 3,
                  frame.type == powerFeatures.batteryCare?.frameType, payload[1] == powerFeatures.batteryCare?.inquiryType {
            setting = .batteryCare
            query = [0x26, payload[1]]
        } else if payload.count == 3, payload[0] == 0x28,
                  let powerSetting = powerQuerySetting([0x26, payload[1]], type: frame.type),
                  [.powerSavingMode, .bluetoothStandby, .autoStandby].contains(powerSetting) {
            setting = powerSetting
            query = [0x26, payload[1]]
        } else if frame.type == 0x0C, payload.count == 3, payload.prefix(2) == [0x28, 0x0E] {
            setting = .stamina
            query = [0x26, 0x0E]
        } else if frame.type == 0x0C, payload.count == 3, payload.prefix(2) == [0x28, 0x0F] {
            setting = .touchPanelBacklight
            query = [0x26, 0x0F]
        } else if frame.type == 0x0C, payload.count == 4, payload.prefix(2) == [0x28, 0x0B] {
            setting = payload[3] == 1 ? .powerSaveEffect : .autoPowerSave
            query = [0x26, 0x0B]
        } else if frame.type == 0x0E, payload.count == 4, payload[0] == 0x58, payload[1] == soundPressure.inquiryType {
            setting = .soundPressureMode
            query = nil
        } else if frame.type == 0x0E, payload.prefix(2) == [0x38, 0x03] {
            setting = .musicHandover
            query = SonyMultipoint.musicHandoverQuery
        } else if frame.type == 0x0E, payload.starts(with: SonyMicrophoneOperation.writePrefix) {
            setting = .microphoneOperation
            query = SonyMicrophoneOperation.parameterQuery
        } else if type == 0x0E, payload.starts(with: SonyAdaptiveVolumeWithLimitation.writePrefix) {
            setting = .adaptiveVolumeWithLimitation
            query = SonyAdaptiveVolumeWithLimitation.parameterQuery
        } else if frame.type == 0x0E, payload.count == 3, payload[1] == 0x05, volumeProtection.supportsMaxVolume,
                  payload[0] == 0x54 || payload[0] == 0x58 {
            setting = payload[0] == 0x54 ? .maxVolumeEnabled : .maxVolumePreset
            query = nil
        } else if frame.type == 0x0E {
            guard payload[0] == 0x48, let voiceSetting = voiceGuidanceSetting(for: payload[1]) else { return }
            setting = voiceSetting
            query = voiceGuidance.parameterQuery(for: payload[1])
        } else if frame.type != 0x0C {
            return
        } else if protocolInformation?.generation == .v1, payload[0] == 0x48, payload.count == 3,
                  let kind = SonyLegacySoundEffect.Kind(rawValue: payload[1]) {
            setting = .legacySoundEffect(kind)
            query = legacySoundEffect(kind).parameterQuery
        } else if payload.count == 3, payload.prefix(2) == [0x64, 0x40], noiseTest?.setPayload(start: payload[2] == 0) == payload {
            setting = .noiseTest
            query = [0x62, 0x40]
        } else if payload[0] == 0x68, payload[1] == 0x30, payload.count == 3, noiseToggle?.setPayload(payload[2]) == payload {
            setting = .noiseToggle
            query = [0x66, 0x30]
        } else if payload[0] == 0x68, decodedNoiseControlMode(payload) != nil || noiseControl?.validatedState(payload) != nil {
            setting = .noiseControl
            query = [0x66, payload[1]]
        } else if payload[0] == 0x58, payload.count == 3, payload[1] == equalizer.bassBoost.inquiryType {
            setting = .bassBoost
            query = [0x56, payload[1]]
        } else if payload.prefix(2) == [0x58, 0x50] {
            setting = .lrBalanceCorrection
            query = SonyLRBalanceCorrection.parameterQuery
        } else if payload[0] == 0x58, [0x32, 0x37].contains(payload[1]) {
            setting = .turnKeyEQ
            query = nil
        } else if payload.prefix(2) == [0x58, 0x40] {
            setting = .ultSoundEffectAssignment
            query = SonyULTSoundEffectAssignment.parameterQuery
        } else if payload[0] == 0x58, (0x33...0x35).contains(payload[1]) {
            setting = .customSoundEffect
            query = SonyCustomSoundEffect.parameterQuery
        } else if let standalone = standaloneEQSetting(for: payload) {
            setting = standalone
            query = standalone == .soundEffect ? SonySoundEffect.parameterQuery : SonyCustomEQ.parameterQuery
        } else if payload[0] == 0x58, payload[1] == equalizer.inquiryType {
            setting = .equalizer
            query = equalizer.parameterQueryPayload
        } else if protocolInformation?.generation == .v1, legacyControls?.dsee.acceptsSetPayload(payload) == true {
            setting = .dsee
            query = [0xE6, 0x02]
        } else if protocolInformation?.generation == .v2, payload[0] == 0xE8, payload[1] == audioFeatures.dseeInquiry {
            setting = .dsee
            query = audioFeatures.dseeParameterQuery
        } else if payload.prefix(2) == [0xE8, SonySoundLeakageReduction.inquiry] {
            setting = .soundLeakageReduction
            query = SonySoundLeakageReduction.parameterQuery
        } else if payload.starts(with: SonyVoiceContents.writePrefix) {
            setting = .voiceContents
            query = SonyVoiceContents.parameterQuery
        } else if payload.starts(with: SonyTVSoundBooster.writePrefix) {
            setting = .tvSoundBooster
            query = SonyTVSoundBooster.parameterQuery
        } else if frame.type == 0x0C, payload.starts(with: SonySoundFieldOptimization.writePrefix) {
            setting = .soundFieldOptimization
            query = SonySoundFieldOptimization.parameterQuery
        } else if payload[0] == 0xE8, payload[1] == audioFeatures.backgroundMusic?.inquiry {
            setting = .backgroundMusic
            query = audioFeatures.backgroundMusic?.parameterQuery
        } else if frame.type == 0x0C, payload.starts(with: SonyListeningModeAssignments.writePrefix) {
            setting = .listeningModeAssignments
            query = SonyListeningModeAssignments.parameterQuery
        } else if payload[0] == 0xE8, let variant = SonyUpmix.Variant(rawValue: payload[1]), audioFeatures.upmix[variant] != nil {
            setting = .upmix(variant)
            query = variant.parameterQuery
        } else if payload[0] == 0xA8, let volumeSetting = playbackVolumeSetting(payload) {
            setting = volumeSetting
            query = playback.queryPayload(for: payload)
        } else if payload[0] == 0xFC, payload[1] == systemFeatures.speakToChatOptions?.variant.inquiry {
            setting = .speakToChatOptions
            query = [0xFA, payload[1]]
        } else if protocolInformation?.generation == .v1, payload.count == 4, payload.prefix(3) == [0xF8, 0x03, 0], payload[3] <= 1 {
            setting = .system(.pauseOnRemoval)
            query = [0xF6, 0x03]
        } else if let state = automaticPowerOff, payload[1] == state.inquiryType,
                  payload[0] == (state.generation == .v1 ? 0xF8 : 0x28),
                  payload.count == (state.generation == .v1 ? 5 : 4), state.generation != .v1 || payload[2] == 1 {
            setting = .automaticPowerOff
            query = state.parameterQueryPayload
        } else if protocolInformation?.generation == .v2, payload.count == 3, payload.prefix(2) == [0xF8, 0x04],
                  systemFeatures.voiceAssistant != nil {
            setting = .voiceAssistant
            query = [0xF6, 0x04]
        } else if payload[0] == 0xF8, payload[1] == touchAssignments.inquiryType {
            setting = .touchAssignments
            query = [0xF6, payload[1]]
        } else if payload.count == 7, payload.prefix(3) == [0xFC, 0x03, 1], payload[4] == 1,
                  touchAssignments.inquiryType == 0x03 {
            setting = .touchCustomActions
            query = [0xFA, 0x03]
        } else if payload[0] == 0xF8, let feature = systemFeature(inquiry: payload[1]) {
            setting = .system(feature)
            query = [0xF6, payload[1]]
        } else if payload[0] == 0xD8, payload.count == 4, payload[1] == systemFeatures.sidetoneSlot,
                  payload[2] == (systemFeatures.generation == .v1 ? 1 : 0) {
            setting = .sidetone
            query = [0xD6, payload[1]]
        } else {
            return
        }
        guard let requestID = settingRequests[setting], pendingChanges[setting] == settingValue(payload, setting: setting) else { return }
        let confirmationOrdinal = completedTransmissionOrdinal
        settingTransmissionOrdinals[setting] = confirmationOrdinal
        let confirmationID = setting == .bluetoothStandby ? UUID() : nil
        if setting == .bluetoothStandby { bluetoothStandbyChange?.confirmationID = confirmationID }
        let session = controlSession
        let refresh = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.settingRequests[setting] == requestID,
                      setting != .bluetoothStandby || self.bluetoothStandbyChange?.confirmationID == confirmationID,
                      setting != .voiceAssistant || (self.voiceAssistantSideAlert == nil && self.voiceAssistantSideReply == nil
                            && self.settingTransmissionOrdinals[setting] == confirmationOrdinal),
                      setting != .adaptiveVolumeWithLimitation
                        || (self.adaptiveVolumeCaution == nil && self.adaptiveVolumeCautionReply == nil
                            && self.settingTransmissionOrdinals[setting] == confirmationOrdinal),
                      setting != .speakerLighting(.mode)
                        || (self.lightingModeAlert == nil && self.lightingModeAlertReply == nil
                            && self.settingTransmissionOrdinals[setting] == confirmationOrdinal) else { return }
                if setting == .leAudioStandby, let query {
                    self.send(query, type: type)
                    return
                }
                #if DEBUG
                if self.isSimulated {
                    if self.simulatesSettingReplies {
                        if setting == .equalizerReadback {
                            return
                        } else if setting == .equalizer, self.equalizer.supportsULT, payload[4] == 0,
                                  let values = self.equalizer.rawValues {
                            self.dispatch([0x59, payload[1], payload[2], payload[3], UInt8(values.count)] + values, type: frame.type)
                        } else if setting == .equalizer, self.equalizer.generation == .v1, payload[2] == 0xFF {
                            self.dispatch([0x59, payload[1], EqualizerPreset.manual.rawValue] + payload.dropFirst(3), type: frame.type)
                        } else if setting == .batteryCare || setting == .autoStandby {
                            self.dispatch([0x29, payload[1], payload[2]], type: frame.type)
                        } else if setting == .touchCustomActions {
                            var records: [UInt8] = []
                            for record in self.touchAssignments.customizedActions ?? [] {
                                records += [record.preset, UInt8(record.actions.count)]
                                for action in record.actions {
                                    records += [action.action, record.preset == payload[3] && action.action == payload[5] ? payload[6] : action.function]
                                }
                            }
                            self.dispatch([0xFD, 0x03, UInt8(self.touchAssignments.customizedActions?.count ?? 0)] + records, type: frame.type)
                        } else if setting == .autoPowerSave || setting == .powerSaveEffect {
                            let effect: UInt8 = setting == .powerSaveEffect ? 1
                                : self.powerFeatures.autoPowerSave?.effectActive == true ? 0 : 1
                            self.dispatch([0x29, 0x0B, payload[2], effect], type: frame.type)
                        } else if setting == .maxVolumeEnabled {
                            self.dispatch([0x55] + payload.dropFirst(), type: frame.type)
                        } else if setting == .maxVolumePreset {
                            self.dispatch([0x59] + payload.dropFirst(), type: frame.type)
                        } else if setting == .musicHandover || setting == .microphoneOperation {
                            self.dispatch([payload[0] + 1] + payload.dropFirst(), type: frame.type)
                        } else if setting == .customSoundEffect {
                            switch payload[1] {
                            case 0x33: self.dispatch([0x59, 0x33, payload[2], 0], type: frame.type)
                            case 0x35: self.dispatch([0x59, 0x35] + payload.dropFirst(3), type: frame.type)
                            default: break
                            }
                        } else if setting == .adaptiveVolumeWithLimitation {
                            if payload[2] == 0, self.adaptiveVolumeWithLimitation.limitationActive == true, !self.adaptiveVolumeCautionSeen {
                                self.dispatch([0x99, 0, 0x5B, 2], type: 0x0C)
                            } else {
                                self.dispatch([0xF9, 0x04, payload[2]] + (self.adaptiveVolumeWithLimitation.limitationActive == true ? [1, 0] : [0]), type: type)
                            }
                        } else if setting == .auracastReception {
                            if let query { self.send(query, type: type) }
                        } else if type == 0x0E, let query {
                            self.send(query, type: type)
                        } else {
                            self.dispatch([payload[0] + 1] + payload.dropFirst(), type: frame.type)
                        }
                    }
                    return
                }
                #endif
                if let query {
                    self.send(query, type: type)
                }
            }
        }
        settingRefreshes[setting] = refresh
        if setting != .noiseToggle && setting != .noiseTest && (setting != .noiseControl || noiseControl == nil) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: refresh)
        }
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.settingRequests[setting] == requestID,
                      setting != .bluetoothStandby || self.bluetoothStandbyChange?.confirmationID == confirmationID,
                      setting != .voiceAssistant || (self.voiceAssistantSideAlert == nil && self.voiceAssistantSideReply == nil
                            && self.settingTransmissionOrdinals[setting] == confirmationOrdinal),
                      setting != .adaptiveVolumeWithLimitation
                        || (self.adaptiveVolumeCaution == nil && self.adaptiveVolumeCautionReply == nil
                            && self.settingTransmissionOrdinals[setting] == confirmationOrdinal),
                      setting != .speakerLighting(.mode)
                        || (self.lightingModeAlert == nil && self.lightingModeAlertReply == nil
                            && self.settingTransmissionOrdinals[setting] == confirmationOrdinal) else { return }
                if setting == .stamina { self.staminaChange = nil }
                if setting == .bluetoothStandby { self.resetBluetoothStandbyChange() }
                self.unconfirmedChanges[setting] = self.pendingChanges[setting]
                if setting == .equalizer { self.unconfirmedEqualizerRequestID = requestID }
                self.pendingChanges[setting] = nil
                self.settingRequests[setting] = nil
                self.settingErrors[setting] = setting == .equalizerReadback
                    ? String(localized: "Headphones did not return equalizer settings.") : String(localized: "Headphones did not confirm the change.")
                if setting == .dsee { self.invalidateExpiredDSEERead() }
                self.settingTimeouts[setting] = nil
                self.settingRefreshes[setting] = nil
                if setting == .equalizer || setting == .equalizerReadback { self.sendRequestedEqualizer() }
                self.finishSettingIntent(setting, requestID: requestID,
                    error: HeadphoneControlError(message: String(localized: "Headphones did not confirm the change.")))
                if setting == .noiseControl {
                    self.sendRequestedNoiseControl()
                }
                if let query {
                    if case .speakerLighting = setting { self.send(query, type: type) }
                    else if case .speakerKaraoke = setting { self.send(query, type: type) }
                    else if setting == .speakerDJ || setting == .auracastReception { self.send(query, type: type) }
                    else if setting == .adaptiveVolumeWithLimitation { self.send(query, type: type) }
                    else if frame.type == 0x0E, query.first == 0x46 || setting == .musicHandover || setting == .microphoneOperation { self.send(query, type: frame.type) }
                    else if self.powerQuerySetting(query, type: frame.type) != nil { self.send(query, type: frame.type) }
                    else if self.systemReadSetting(query) != nil { self.send(query) }
                }
            }
        }
        settingTimeouts[setting] = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
    }

    private func receivedAfter(_ ordinal: UInt64?) -> Bool {
        guard let ordinal else { return false }
        return receivedTransmissionOrdinal.map { $0 >= ordinal } ?? true
    }

    private func confirmSetting(_ setting: Setting, value: [UInt8]?) {
        if setting == .bluetoothStandby, let change = bluetoothStandbyChange, change.receivedAlert, change.confirmationID == nil { return }
        guard receivedAfter(settingTransmissionOrdinals[setting]) else { return }
        let sentValue = settingTimeouts[setting] == nil ? nil : pendingChanges[setting]
        guard let expected = sentValue ?? unconfirmedChanges[setting],
              setting == .equalizer ? equalizer.confirms(expected, value: value) : value == expected else { return }
        if setting == .noiseToggle || setting == .noiseTest || (setting == .noiseControl && noiseControl != nil),
           !acknowledgedNoiseSettings.contains(setting) {
            noiseSettingConfirmations[setting] = value
            return
        }
        acknowledgedNoiseSettings.remove(setting)
        noiseSettingConfirmations[setting] = nil
        recordDiagnostic("setting=\(setting) confirmed")
        if setting == .stamina { staminaChange = nil }
        if setting == .bluetoothStandby { resetBluetoothStandbyChange() }
        let requestID = settingRequests[setting]
        pendingChanges[setting] = nil
        unconfirmedChanges[setting] = nil
        settingTransmissionOrdinals[setting] = nil
        powerRequestIDs[setting] = nil
        if setting == .equalizer { unconfirmedEqualizerRequestID = nil }
        settingRequests[setting] = nil
        settingErrors[setting] = nil
        settingTimeouts.removeValue(forKey: setting)?.cancel()
        settingRefreshes.removeValue(forKey: setting)?.cancel()
        finishSettingIntent(setting, requestID: requestID)
        if setting == .stamina { refresh() }
        if setting == .noiseTest, value == [0x40, 1] {
            noiseTestMayBeActive = false
            let completion = noiseTestCompletion
            noiseTestCompletion = nil
            if completion?.noiseCancellingSS == true { setNoiseCancellingSS() }
            else if let mode = completion?.mode { sendNoiseControl(mode) }
        }
        if setting == .equalizer || setting == .equalizerReadback { sendRequestedEqualizer() }
        if setting == .noiseControl {
            isApplyingChange = false
            commandTimeoutWorkItem?.cancel()
            commandTimeoutWorkItem = nil
            sendRequestedNoiseControl()
        }
    }

    private func resetSettingRequests(preservingTimedOutReads: Bool = false) {
        ultAssignmentBaseline = nil
        customSoundEffectBaseline = nil
        soundEffectSelectionBeforeWrite = nil
        customEQBeforeWrite = nil
        turnKeyImportAlert = nil
        turnKeyImportJudged = false
        turnKeyImportReply = nil
        lightingModeAlert = nil
        lightingModeAlertReply = nil
        lightingModeAlertSeen = false
        adaptiveVolumeCaution = nil
        adaptiveVolumeCautionReply = nil
        adaptiveVolumeCautionSeen = false
        voiceAssistantSideAlert = nil
        voiceAssistantSideReply = nil
        voiceAssistantSideAlertSeen = false
        clearPartyLightingDrag()
        cancelSpeakerLightingColorPreview()
        lightingColorPreviewWasSent = false
        settingTransmissionOrdinals = [:]
        acknowledgedNoiseSettings = []
        noiseSettingConfirmations = [:]
        noiseTestCompletion = nil
        finishSettingIntent(settingIntent?.setting, requestID: settingIntent?.requestID,
            error: HeadphoneControlError(message: String(localized: "The headphone connection changed before the action was confirmed.")))
        requestedNoiseControlPayload = nil
        equalizerWorkItem?.cancel()
        equalizerWorkItem = nil
        equalizerDebounceID = nil
        requestedEqualizerPayload = nil
        requestedEqualizerULTModeChange = false
        equalizerReadTimeout?.cancel()
        equalizerReadTimeout = nil
        equalizerRead = nil
        unconfirmedEqualizerRequestID = nil
        for workItem in settingTimeouts.values { workItem.cancel() }
        for workItem in settingRefreshes.values { workItem.cancel() }
        settingTimeouts = [:]
        settingRefreshes = [:]
        pendingChanges = [:]
        unconfirmedChanges = [:]
        settingRequests = [:]
        if preservingTimedOutReads {
            var retained = Set(systemReads.values.filter { $0.transmitted && $0.timedOut }.compactMap(\.errorSetting))
            for read in powerReads.values where read.transmitted && read.timedOut { retained.insert(read.setting) }
            for (query, read) in voiceGuidanceReads where read.transmitted && read.isObsolete && read.timeout == nil {
                if let setting = voiceGuidanceSetting(for: query[1]) { retained.insert(setting) }
                if query[1] == 2 { retained.insert(.voiceGuidanceLanguage) }
            }
            if legacyDSEEReadTimeouts.values.contains(where: { $0.work == nil }) { retained.insert(.dsee) }
            for (query, timeout) in legacySoundEffectReadTimeouts where timeout.work == nil {
                if let kind = SonyLegacySoundEffect.Kind(rawValue: query[1]) { retained.insert(.legacySoundEffect(kind)) }
            }
            settingErrors = settingErrors.filter { retained.contains($0.key) }
        } else {
            settingErrors = [:]
        }
        queuedSpeakToChatOptions = nil
        queuedTouchChange = nil
        staminaChange = nil
        resetBluetoothStandbyChange()
        resetPowerReads(preservingTimedOutReads: preservingTimedOutReads)
        powerRequestIDs = [:]
        pendingPlaybackCommand = nil
        queuedPlaybackSource = nil
        queuedVolumeSource = nil
        queuedMusicVolumeIsCurrent = nil
    }

    func setCustomEqualizer(_ settings: EqualizerSettings) {
        if ldacEqualizerReport != nil {
            guard let payload = equalizer.settingsPayload(settings) else { return }
            headphoneEqualizerChosen()
            applyLDACEqualizer([EqualizerPreset.manual.rawValue] + payload.dropFirst(3))
            return
        }
        pendingEqualizerRestore = nil
        pendingManualEqualizerRestore = nil
        guard !isULTEqualizerSelectionPending else { return }
        guard let payload = equalizer.settingsPayload(settings) else {
            if isReady { settingErrors[.equalizer] = String(localized: "This equalizer layout is not available on the headphones.") }
            return
        }
        queueEqualizer(payload, debounce: true)
    }

    private func queueEqualizer(_ payload: [UInt8], debounce: Bool, changingULTMode: Bool = false) {
        guard powerOffState == nil, !isRunningHeadphoneTest, !listeningModeExcludesEqualizer,
              multipointTransition?.isFinished != false, deviceActionTransition?.isFinished != false else { return }
        guard stage == .ready, connectionTransition?.isFinished != false else { return }
        equalizerWorkItem?.cancel()
        equalizerWorkItem = nil
        equalizerDebounceID = nil
        requestedEqualizerPayload = payload
        requestedEqualizerULTModeChange = changingULTMode
        settingErrors[.equalizer] = nil
        guard debounce else {
            sendRequestedEqualizer()
            return
        }
        let session = controlSession
        let request = UUID()
        equalizerDebounceID = request
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.equalizerDebounceID == request else { return }
                self.equalizerWorkItem = nil
                self.sendRequestedEqualizer()
            }
        }
        equalizerWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: workItem)
    }

    private func sendRequestedEqualizer() {
        guard stage == .ready, connectionTransition?.isFinished != false,
              deviceActionTransition?.isFinished != false,
              equalizerWorkItem == nil, pendingChanges[.equalizer] == nil,
              pendingChanges[.equalizerReadback] == nil, let payload = requestedEqualizerPayload else { return }
        requestedEqualizerPayload = nil
        guard !listeningModeExcludesEqualizer,
              equalizer.acceptsSetPayload(payload, changingULTMode: requestedEqualizerULTModeChange) else {
            settingErrors[.equalizer] = String(localized: "Equalizer settings changed before the request could be sent.")
            return
        }
        sendSetting(payload, setting: .equalizer)
    }

    private func beginEqualizerRead() {
        guard var read = equalizerRead else { return }
        read.transmitted = true
        read.transmissionOrdinal = completedTransmissionOrdinal
        read.unconfirmedRequestID = unconfirmedEqualizerRequestID
        equalizerRead = read
        let readID = read.id
        let session = controlSession
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.equalizerRead?.id == readID else { return }
                self.equalizerRead?.timedOut = true
                self.equalizerReadTimeout = nil
                if self.settingRequests[.equalizerReadback] != nil { self.failEqualizerReadback() }
                self.verifyConnectionPreferenceIfNeeded()
            }
        }
        equalizerReadTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
        #if DEBUG
        if isSimulated, simulatesSettingReplies {
            guard let type = equalizer.inquiryType else { return }
            let reply: [UInt8]
            if equalizer.supportsULT, let preset = equalizer.presetID, let mode = equalizer.ultMode {
                let rawValues = equalizer.rawValues ?? []
                reply = [0x57, type, preset, mode.rawValue, UInt8(rawValues.count)] + rawValues
            } else if equalizerPreset == .manual, let payload = equalizer.settingsPayload(customEqualizer) {
                reply = [0x57, type, EqualizerPreset.manual.rawValue] + payload.dropFirst(3)
            } else {
                reply = [0x57, type, equalizer.presetID ?? 0x00, 0x00]
            }
            let delay = CommandLine.arguments.contains("-ui-testing") && CommandLine.arguments.contains("--delayed-equalizer-readback") ? 2.0 : 0.25
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlSession == session, self.equalizerRead?.id == readID else { return }
                    self.dispatch(reply, type: 0x0C)
                }
            }
        }
        #endif
    }

    private func failEqualizerReadback(message: String = String(localized: "An equalizer read is still unanswered. Reconnect the headphones to retry.")) {
        pendingChanges[.equalizerReadback] = nil
        unconfirmedChanges[.equalizerReadback] = nil
        settingRequests[.equalizerReadback] = nil
        settingTimeouts.removeValue(forKey: .equalizerReadback)?.cancel()
        settingRefreshes.removeValue(forKey: .equalizerReadback)?.cancel()
        settingErrors[.equalizerReadback] = message
        sendRequestedEqualizer()
    }

    func applyPreset(mode: NoiseControlMode, ambientLevel level: Int, focusOnVoice focus: Bool) {
        guard canApplyNoisePreset(mode: mode, ambientLevel: level, focusOnVoice: focus) else { return }
        ambientWorkItem?.cancel()
        focusOnVoice = focus
        if let range = ambientLevelRange { ambientLevel = max(range.lowerBound, min(range.upperBound, level)) }
        sendNoiseControl(mode)
    }

    var canChangeNoiseControl: Bool { noiseControlUnavailableReason == nil }

    var ambientLevelStep: Int { noiseControl?.ambientStep(focusOnVoice: focusOnVoice) ?? 1 }

    private func normalizedAmbientLevel(_ level: Int) -> Int? {
        guard let range = ambientLevelRange else { return nil }
        if let capability = noiseControl?.ambientCapability(focusOnVoice: focusOnVoice) {
            return capability.normalized(level)
        }
        return min(range.upperBound, max(range.lowerBound, level))
    }

    var ambientLevelRange: ClosedRange<Int>? {
        if protocolInformation?.generation == .v1 {
            return legacyControls?.noiseCapability?.ambientRange(focusOnVoice: focusOnVoice)
        }
        if let noiseControl { return noiseControl.ambientRange(focusOnVoice: focusOnVoice) }
        return 1...20
    }

    var supportsVoiceFocus: Bool {
        if let noiseControl { return noiseControl.supportsFocusOnVoice }
        return protocolInformation?.generation != .v1
            || legacyControls?.noiseCapability?.ambientRange(focusOnVoice: true) != nil
    }

    func canApplyNoisePreset(mode: NoiseControlMode, ambientLevel level: Int, focusOnVoice focus: Bool) -> Bool {
        guard canChangeNoiseControl, availableNoiseModes.contains(mode) else { return false }
        if let noiseControl {
            return noiseControl.setPayload(mode: mode,
                ambientLevel: mode == .ambient && noiseControl.supportsAmbientLevel ? level : nil,
                focusOnVoice: mode == .ambient && noiseControl.supportsFocusOnVoice ? focus : nil) != nil
        }
        guard let legacyControls else { return true }
        return legacyControls.noiseControlPayload(mode: mode, ambientLevel: level, focusOnVoice: focus) != nil
    }

    private func sendNoiseControl(_ mode: NoiseControlMode) {
        ambientWorkItem?.cancel()
        ambientWorkItem = nil
        if let issue = noiseControlUnavailableReason {
            settingErrors[.noiseControl] = issue
            return
        }
        guard availableNoiseModes.contains(mode), let asmType else { return }
        requestedNoiseControlPreservesAdaptation = true
        if let legacyControls {
            guard let range = ambientLevelRange,
                  let payload = legacyControls.noiseControlPayload(mode: mode,
                    ambientLevel: min(range.upperBound, max(range.lowerBound, ambientLevel)), focusOnVoice: focusOnVoice) else { return }
            requestedNoiseControlPayload = payload
            sendRequestedNoiseControl()
            return
        }
        if let noiseControl {
            guard let payload = noiseControl.setPayload(mode: mode,
                    ambientLevel: mode == .ambient && noiseControl.supportsAmbientLevel && ambientLevel > 0 ? normalizedAmbientLevel(ambientLevel) : nil,
                    focusOnVoice: mode == .ambient && noiseControl.supportsFocusOnVoice ? focusOnVoice : nil) else { return }
            requestedNoiseControlPayload = payload
            sendRequestedNoiseControl()
            return
        }
        let noNoiseCancelling = asmType == 0x21 || asmType == 0x22
        let hasWindMode = asmType == 0x15
        var payload: [UInt8] = [0x68, asmType, 0x01, mode == .off ? 0x00 : 0x01]
        if !noNoiseCancelling { payload.append(mode == .ambient ? 0x01 : 0x00) }
        if hasWindMode { payload.append(mode == .wind ? 0x03 : 0x02) }
        payload += [focusOnVoice ? 1 : 0, UInt8(max(1, min(20, ambientLevel)))]
        requestedNoiseControlPayload = payload
        sendRequestedNoiseControl()
    }

    private var noiseControlUnavailableReason: String? {
        guard stage == .ready, isReady, asmType != nil, powerOffState == nil else { return String(localized: "Connect the headphones first.") }
        if noiseControl != nil || legacyControls != nil, unconfirmedChanges[.noiseControl] != nil {
            return String(localized: "Sync noise control before making another change.")
        }
        if noiseControl != nil, noiseControl?.canSet != true {
            return String(localized: "Noise control is unavailable on the headphones.")
        }
        if protocolInformation?.generation == .v1, legacyControls?.canSetNoiseControl != true {
            return String(localized: "Noise control is unavailable on the headphones.")
        }
        guard !isRunningHeadphoneTest else { return String(localized: "Finish the current headphone test first.") }
        guard connectionTransition?.isFinished != false, sourceTransition?.isFinished != false,
              multipointTransition?.isFinished != false, deviceActionTransition?.isFinished != false else {
            return String(localized: "Finish the current connection change first.")
        }
        return nil
    }

    private func sendRequestedNoiseControl() {
        guard pendingChanges[.noiseControl] == nil, var payload = requestedNoiseControlPayload else { return }
        requestedNoiseControlPayload = nil
        if let issue = noiseControlUnavailableReason {
            settingErrors[.noiseControl] = issue
            return
        }
        let mode = decodedNoiseControlMode(payload)
        guard mode.map(availableNoiseModes.contains) == true || noiseControl?.validatedState(payload)?.isNoiseCancellingSS == true else {
            settingErrors[.noiseControl] = String(localized: "Noise controls changed. Choose the setting again.")
            return
        }
        if let noiseControl, requestedNoiseControlPreservesAdaptation {
            guard let requested = SonyNoiseControl.State(payload: payload),
                  let updated = noiseControl.setPayload(mode: mode,
                    ambientLevel: mode == .ambient && noiseControl.supportsAmbientLevel ? requested.ambientLevel : nil,
                    focusOnVoice: mode == .ambient && noiseControl.supportsFocusOnVoice ? requested.focusOnVoice : nil) else { return }
            payload = updated
        }
        noiseControlWriteState = noiseControl?.state
        beginApplyingChange()
        sendSetting(payload, setting: .noiseControl)
    }

    func setAmbientLevel(_ level: Int) {
        guard canChangeNoiseControl, let level = normalizedAmbientLevel(level) else { return }
        ambientLevel = level
        ambientWorkItem?.cancel()
        ambientWorkItem = nil
        guard noiseControlMode == .ambient else { return }
        let session = controlSession
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session else { return }
                self.sendNoiseControl(.ambient)
            }
        }
        ambientWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: workItem)
    }

    func setFocusOnVoice(_ enabled: Bool) {
        guard canChangeNoiseControl, supportsVoiceFocus else { return }
        focusOnVoice = enabled
        if let level = normalizedAmbientLevel(ambientLevel) { ambientLevel = level }
        if noiseControlMode == .ambient { sendNoiseControl(.ambient) }
    }

    func setNoiseAdaptation(enabled: Bool) {
        guard canChangeNoiseControl, pendingChanges[.noiseControl] == nil, ambientWorkItem == nil,
              let payload = noiseControl?.setPayload(adaptationEnabled: enabled) else { return }
        requestedNoiseControlPreservesAdaptation = false
        requestedNoiseControlPayload = payload
        sendRequestedNoiseControl()
    }

    func setNoiseAdaptationSensitivity(_ sensitivity: SonyNoiseControl.Sensitivity) {
        guard canChangeNoiseControl, pendingChanges[.noiseControl] == nil, ambientWorkItem == nil,
              let payload = noiseControl?.setPayload(sensitivity: sensitivity) else { return }
        requestedNoiseControlPreservesAdaptation = false
        requestedNoiseControlPayload = payload
        sendRequestedNoiseControl()
    }

    func setNoiseCancellingSS() {
        guard canChangeNoiseControl, pendingChanges[.noiseControl] == nil, ambientWorkItem == nil,
              let payload = noiseControl?.setPayload(noiseCancellingSS: true) else { return }
        requestedNoiseControlPreservesAdaptation = false
        requestedNoiseControlPayload = payload
        sendRequestedNoiseControl()
    }

    private var canSetNoiseToggleIgnoringPending: Bool {
        isReady && powerOffState == nil && !isRunningHeadphoneTest && noiseToggle?.canSet == true
            && connectionTransition?.isFinished != false && sourceTransition?.isFinished != false
            && multipointTransition?.isFinished != false && deviceActionTransition?.isFinished != false
            && unconfirmedChanges[.noiseToggle] == nil
    }

    var canSetNoiseToggle: Bool {
        canSetNoiseToggleIgnoringPending && pendingChanges[.noiseToggle] == nil
    }

    func setNoiseToggle(_ option: UInt8) {
        guard canSetNoiseToggle, let payload = noiseToggle?.setPayload(option) else { return }
        noiseToggleWriteKey = noiseToggle?.key
        sendSetting(payload, setting: .noiseToggle)
    }

    var canStartNoiseTest: Bool {
        headphoneTestUnavailableReason == nil && noiseControl?.inquiryType == 0x18 && noiseControl?.canSet == true
            && noiseTest?.active == false && commandQueue.pending == nil
    }

    var canFinishNoiseTest: Bool {
        isReady && powerOffState == nil && noiseTest?.active == true && pendingChanges[.noiseTest] == nil
            && unconfirmedChanges[.noiseTest] == nil && commandQueue.pending == nil
    }

    func startNoiseTest() {
        guard canStartNoiseTest, let payload = noiseTest?.setPayload(start: true) else { return }
        noiseTestCompletion = nil
        sendSetting(payload, setting: .noiseTest)
    }

    func finishNoiseTest(mode: NoiseControlMode? = nil, noiseCancellingSS: Bool = false) {
        guard canFinishNoiseTest, let payload = noiseTest?.setPayload(start: false) else { return }
        if noiseCancellingSS || mode != nil {
            guard noiseControl?.setPayload(mode: mode, noiseCancellingSS: noiseCancellingSS ? true : nil) != nil else { return }
            noiseTestCompletion = (mode, noiseCancellingSS)
        }
        sendSetting(payload, setting: .noiseTest)
    }

    func refreshNoiseTest() {
        guard isReady, let query = noiseTest?.queryPayload else { return }
        send(query)
    }

    private func beginApplyingChange() {
        isApplyingChange = true
        commandTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.isApplyingChange = false }
        }
        commandTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: workItem)
    }

    private func cachedSonyRFCOMMChannel(for device: any SonyBluetoothDevice) -> BluetoothRFCOMMChannelID? {
        for bytes in Self.sonyUUIDBytes {
            let uuid = bytes.withUnsafeBytes {
                IOBluetoothSDPUUID(bytes: $0.baseAddress!, length: bytes.count)
            }
            if let record = device.sonyServiceRecord(for: uuid) {
                var channelID: BluetoothRFCOMMChannelID = 0
                if record.getRFCOMMChannelID(&channelID) == kIOReturnSuccess { return channelID }
            }
        }
        return nil
    }

    private func openSonyLink(automatically: Bool = false, discoverServices: Bool = true, cachedChannel: BluetoothRFCOMMChannelID? = nil) {
        guard !isSystemSleeping, !isTerminating, serviceDiscoveryID == nil else { return }
        guard powerOffState == nil, !isRunningHeadphoneTest else { return }
        guard let device else { return }
        if automatically, stage == .idle, deviceActionTransition?.phase == .failed {
            guard canRecoverDeviceAction else { return }
            deviceActionRecoveryAttempts += 1
        }
        stage = .protocolInfo
        linkState = .opening
        scheduleHandshakeTimeout()
        if rfcommCloseCompletion.wait(timeout: .now()) != .success {
            let identifier = UUID()
            let session = controlSession
            pendingClassicOpenID = identifier
            rfcommCloseCompletion.notify(queue: .main) { [weak self] in
                guard let self, self.controlSession == session,
                      self.pendingClassicOpenID == identifier else { return }
                self.pendingClassicOpenID = nil
                self.openSonyLink(automatically: automatically, discoverServices: discoverServices, cachedChannel: cachedChannel)
            }
            return
        }
        pendingClassicOpenID = nil
        guard let channelID = cachedChannel ?? cachedSonyRFCOMMChannel(for: device) else {
            if discoverServices {
                discoverSonyService(on: device, automatically: automatically)
            } else {
                sonyServiceUnavailable(on: device, automatically: automatically)
            }
            return
        }
        cachedServiceOpenIsAutomatic = discoverServices ? automatically : nil
        let (result, openedChannel) = device.openSonyRFCOMMChannel(withChannelID: channelID, delegate: self)
        channel = openedChannel
        if let openedChannel { channelIO = RFCOMMChannelIO(channel: openedChannel, opening: true) }
        guard result == kIOReturnSuccess else {
            channelIO?.didOpen(status: result)
            handleOpenFailure(result)
            return
        }
        controlChannelID = Int(channelID)
        recordDiagnostic("transport=RFCOMM; channel=\(channelID); automatic=\(automatically)")
        Self.logger.info("Opening RFCOMM channel \(channelID)")
    }

    private func discoverSonyService(on target: any SonyBluetoothDevice, automatically: Bool) {
        guard target.isClassicConnected() else {
            isDeviceConnected = false
            closeSonyLink()
            linkState = .disconnected
            return
        }
        guard serviceDiscoveries.isEmpty else {
            sonyServiceUnavailable(on: target, automatically: automatically)
            return
        }
        let identifier = UUID()
        let session = controlSession
        serviceDiscoveryID = identifier
        let discovery = ServiceDiscovery { [weak self] device, status in
            guard let self else { return }
            self.serviceDiscoveries[identifier] = nil
            guard self.serviceDiscoveryID == identifier, self.controlSession == session,
                  self.device === device, !self.isSystemSleeping else { return }
            self.serviceDiscoveryID = nil
            guard device.isClassicConnected() else {
                self.isDeviceConnected = false
                self.closeSonyLink()
                self.linkState = .disconnected
                return
            }
            self.recordDiagnostic("service discovery completed; status=\(status)")
            Self.logger.info("Sony service discovery finished; status=\(status)")
            if status == kIOReturnSuccess {
                self.openSonyLink(automatically: automatically, discoverServices: false)
            } else {
                self.sonyServiceUnavailable(on: device, automatically: automatically)
            }
        }
        serviceDiscoveries[identifier] = discovery
        recordDiagnostic("service discovery requested")
        Self.logger.info("Querying missing Sony control service")
        let result = target.performSonySDPQuery(discovery)
        if result != kIOReturnSuccess { discovery.complete(target, result) }
    }

    private func sonyServiceUnavailable(on device: any SonyBluetoothDevice, automatically: Bool) {
        #if DEBUG
        if multipointTransition?.phase != .recovering, commonConnectionRecoveryAddress == nil,
           openPairedBluetoothLE(for: device, automatically: automatically, allowPairedBootstrap: device.isClassicConnected()) { return }
        #endif
        fail(String(localized: "Could not connect to the headphones’ controls."))
    }

    @MainActor
    private final class ServiceDiscovery: NSObject, SonyServiceDiscoveryDelegate {
        let complete: (any SonyBluetoothDevice, IOReturn) -> Void

        init(complete: @escaping (any SonyBluetoothDevice, IOReturn) -> Void) {
            self.complete = complete
        }

        @objc nonisolated
        func sdpQueryComplete(_ device: IOBluetoothDevice, status: IOReturn) {
            Task { @MainActor in sonySDPQueryComplete(device, status: status) }
        }

        func sonySDPQueryComplete(_ device: any SonyBluetoothDevice, status: IOReturn) {
            complete(device, status)
        }
    }

    private func closeSonyLink() {
        musicHandoverReadOrdinal = nil
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        retainMenuBarControls()
        #endif
        #if DEBUG
        let preparingTransport = preparingBLETransport
        preparingBLETransport = nil
        isPreparingBluetoothLE = false
        preparingTransport?.stop()
        #endif
        let closingSession = controlSession
        if channel != nil {
            recordDiagnostic("RFCOMM retirement requested; opening=\(linkState == .opening)")
        }
        lastReceivedSequence = nil
        earbudFinder?.dismiss(retiringTransport: true)
        classicConnectionID = nil
        pendingClassicOpenID = nil
        serviceDiscoveryID = nil
        cachedServiceOpenIsAutomatic = nil
        announcedAudioSourceAddress = nil
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        nativeAppearanceRefresh?.stop()
        #endif
        legacyOptimizerTransition?.controlLost()
        legacyOptimizerTimeout?.cancel()
        legacyOptimizerTimeout = nil
        legacyOptimizerTimeoutPhase = nil
        headGesturePracticeTransition?.controlLost()
        headGesturePracticeTimeout?.cancel()
        headGesturePracticeTimeout = nil
        headGesturePracticeTimeoutPhase = nil
        if let transition = headGesturePracticeTransition, transition.dismissWhenFinished, transition.phase == .finished {
            dismissHeadGesturePractice(id: transition.id)
        }
        earTipFitTransition?.controlLost()
        earTipFitTimeout?.cancel()
        earTipFitTimeout = nil
        earTipFitTimeoutPhase = nil
        if let transition = earTipFitTransition, transition.dismissWhenFinished, transition.phase == .finished {
            dismissEarTipFit(id: transition.id)
        }
        if powerOffRequestSession == controlSession {
            if powerOffState == .sending { powerOffState = .unconfirmed }
            if powerOffState == .acknowledged { powerOffState = .disconnected }
            powerOffRequestSession = nil
        }
        if multipointTransition?.phase == .complete || multipointTransition?.phase == .cancelled { multipointConnection = nil }
        connectionTransition?.controlLost(session: controlSession)
        sourceTransition?.controlLost(session: controlSession)
        deviceActionTransition?.controlLost(session: controlSession)
        multipointTransition?.controlLost(session: controlSession)
        updateMultipointTimeout()
        controlSession += 1
        pendingInboundAcknowledgments = 0
        cancelScheduledRetry(resetAttempts: false)
        resetCommandQueue()
        #if DEBUG
        let closingBLETransport = bleTransport
        bleTransport = nil
        closingBLETransport?.stop()
        #endif
        usesBluetoothLE = false
        controlPeripheralID = nil
        expectedBLEIdentity = nil
        bluetoothLEIdentityReadOrdinal = nil
        bluetoothLEHash = nil
        controlAddresses = []
        let closingChannel = channel
        channel = nil
        let closingIO = channelIO
        channelIO = nil
        classicIncomingData.removeAll(keepingCapacity: false)
        classicIncomingDataLength = 0
        for write in classicWrites.values { write.timeout.cancel() }
        if let closingChannel, let closingIO {
            let identifier = ObjectIdentifier(closingChannel)
            retiringChannelIO[identifier] = closingIO
            rfcommCloseCompletion.enter()
            let closingWrites = classicWrites.filter { $0.value.channel === closingChannel }
            let finishClosing: @MainActor @Sendable (IOReturn, IOReturn) -> Void = { delegateStatus, closeStatus in
                self.retiringChannelIO[identifier] = nil
                self.recordDiagnostic("RFCOMM retirement completed; retiredSession=\(closingSession); delegateStatus=\(delegateStatus); closeStatus=\(closeStatus)")
                for identifier in closingWrites.keys { self.classicWrites[identifier] = nil }
                self.rfcommCloseCompletion.leave()
            }
            closingIO.close(completion: finishClosing)
        }
        handshakeTimeoutWorkItem?.cancel()
        handshakeTimeoutWorkItem = nil
        handshakeID = nil
        ambientWorkItem?.cancel()
        ambientWorkItem = nil
        commandTimeoutWorkItem?.cancel()
        commandTimeoutWorkItem = nil
        stage = .idle
        updateConnectionModeTimeout()
        asmType = nil
        noiseControlMode = nil
        noiseControl = nil
        noiseToggle = nil
        noiseTest = nil
        noiseTestMayBeActive = false
        noiseTestCompletion = nil
        noiseControlDisplayState = nil
        batteries = SonyBatteries()
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        nativeBatterySnapshot = nil
        #endif
        lowBatteryReadings = []
        caseBatteryObservedAt = nil
        batteryReports = [:]
        chargingCaseTimeout?.cancel()
        chargingCaseTimeout = nil
        isChargingInCase = false
        isApplyingChange = false
        equalizer = SonyEqualizer()
        firmwareVersion = nil
        displayFirmwareVersion = nil
        protocolVersion = nil
        protocolInformation = nil
        legacyControls = nil
        legacySurround = SonyLegacySoundEffect(kind: .surround)
        legacySoundPosition = SonyLegacySoundEffect(kind: .soundPosition)
        legacyOptimizer = SonyLegacyOptimizer()
        legacyIndicators = SonyLegacyIndicators()
        deviceInformation = SonyDeviceInformation()
        resetDiscoveryReads()
        controlChannelID = nil
        equalizerWorkItem?.cancel()
        equalizerWorkItem = nil
        resetSettingRequests()
        audioFeatures = SonyAudioFeatures()
        systemFeatures = SonySystemFeatures()
        powerFeatures = SonyPowerFeatures()
        speakerLighting = SonySpeakerLighting()
        djControl = SonyDJControl()
        karaoke = SonyKaraoke()
        auracast = SonyAuracast()
        karaokeControlsBeforeWrite = nil
        for read in lightingReads.values { read.timeout?.cancel() }
        lightingReads = [:]
        playback = SonyPlayback()
        touchAssignments = SonyTouchAssignments()
        voiceGuidance = SonyVoiceGuidance()
        soundPressure = SonySoundPressure()
        volumeProtection = SonyVolumeProtection()
        usbProtection = SonyUSBProtection()
        wearingStatus = SonyWearingStatus()
        resetWearingPosition()
        earTipFit = SonyEarTipFit()
        headGesturePractice = SonyHeadGesturePractice()
        multipoint = SonyMultipoint()
        linkAutoSwitch = SonyLinkAutoSwitch()
        microphoneOperation = SonyMicrophoneOperation()
        adaptiveVolumeWithLimitation = SonyAdaptiveVolumeWithLimitation()
        leAudioRestrictions = SonyLEAudioRestrictions()
        lastConnectionAlert = nil
        supportedFunctions = []
        supportedFunctions2 = []
        supportsTable2 = false
        supportFunctionsReadOrdinal = nil
        table2CapabilitiesSession = nil
        lastSyncDate = nil
    }

    private func beginHandshake(reusingConnection: Bool = false) {
        guard powerOffState == nil, !isRunningHeadphoneTest else { return }
        if reusingConnection, !expiredLegacyCapabilities.isEmpty || legacyCapabilityReads != nil
            || equalizerRead != nil || !batteryReads.isEmpty || !playbackReads.isEmpty || !lightingReads.isEmpty
            || soundPressureRead != nil || exposureRequest != nil || inventoryRead != nil || noiseControlRead != nil
            || queuedNoiseControlRead || !noiseReadTimeouts.isEmpty || noiseControlRefresh != nil
            || discoveryReads.values.contains(where: { $0.retryTransmitted || ($0.transmitted && !$0.resolved) }) {
            closeSonyLink()
            linkState = .disconnected
            scheduleRetry()
            return
        }
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        retainMenuBarControls()
        #endif
        resetWearingStatusRead(preservingPendingRead: reusingConnection)
        resetLegacyCapabilities()
        protocolInformation = nil
        supportFunctionsReadOrdinal = nil
        bluetoothLEIdentityReadOrdinal = nil
        legacyControls = nil
        legacySurround = SonyLegacySoundEffect(kind: .surround)
        legacySoundPosition = SonyLegacySoundEffect(kind: .soundPosition)
        legacyOptimizer = SonyLegacyOptimizer()
        legacyIndicators = SonyLegacyIndicators()
        noiseControl = nil
        noiseToggle = nil
        noiseTest = nil
        noiseTestMayBeActive = false
        noiseTestCompletion = nil
        noiseControlDisplayState = nil
        if noiseControlRead?.timedOut == true { noiseControlRead = nil }
        noiseControlRefreshAttempted = false
        noiseControlSawValidChanging = false
        noiseMetadataReads = [:]
        legacyReads = reusingConnection ? legacyReads.filter { timedOutLegacyReads.contains($0.key) } : [:]
        queuedLegacyReads = []
        resetLegacyOptionalReads(preservingTimedOutReads: reusingConnection)
        obsoleteLegacyBatteryReads = []
        obsoleteLegacyIndicatorReads = []
        resetLegacyDSEEReads(preservingTimedOutReads: reusingConnection)
        resetLegacySoundEffectReads(preservingTimedOutReads: reusingConnection)
        resetSystemReads(preservingTimedOutReads: reusingConnection)
        resetVoiceGuidanceReads(preservingTimedOutReads: reusingConnection)
        resetBatteryReads()
        resetPowerReads(preservingTimedOutReads: reusingConnection)
        deviceInformation = SonyDeviceInformation()
        resetDiscoveryReads()
        controlAddresses = []
        multipointReadbacks = []
        resetFirmwareUpdateReads()
        multipointQueuedReadSlot = nil
        supportedFunctions2 = []
        speakerLighting = SonySpeakerLighting()
        djControl = SonyDJControl()
        karaoke = SonyKaraoke()
        auracast = SonyAuracast()
        karaokeControlsBeforeWrite = nil
        multipoint = SonyMultipoint()
        linkAutoSwitch = SonyLinkAutoSwitch()
        microphoneOperation = SonyMicrophoneOperation()
        adaptiveVolumeWithLimitation = SonyAdaptiveVolumeWithLimitation()
        leAudioRestrictions.updateTable2([])
        table2CapabilitiesSession = nil
        voiceGuidance = SonyVoiceGuidance()
        soundPressure = SonySoundPressure()
        volumeProtection = SonyVolumeProtection()
        usbProtection = SonyUSBProtection()
        wearingStatus = SonyWearingStatus()
        resetWearingPosition()
        sourceTransition?.controlLost(session: controlSession)
        deviceActionTransition?.controlLost(session: controlSession)
        deviceActionTimeout?.cancel()
        deviceActionTimeout = nil
        sourceTimeout?.cancel()
        sourceTimeout = nil
        inventoryReadTimeout?.cancel()
        inventoryReadTimeout = nil
        inventoryRead = nil
        announcedAudioSourceAddress = nil
        resetLegacyPeripheralReads()
        controlSession += 1
        classicIncomingData.removeAll(keepingCapacity: false)
        classicIncomingDataLength = 0
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        nativeBatterySnapshot = nil
        #endif
        lowBatteryReadings = []
        caseBatteryObservedAt = nil
        batteryReports = [:]
        chargingCaseTimeout?.cancel()
        chargingCaseTimeout = nil
        isChargingInCase = false
        if connectionTransition?.isFinished == true, connectionTransition?.phase != .failed {
            connectionTransition = nil
            connectionRequestID = nil
            connectionTransmissionOrdinal = nil
            transitionDevice = nil
            transitionAddress = nil
            transitionHash = nil
            transitionPeripheralID = nil
            transitionControlAddresses = []
            recoveryUsesBLE = nil
            recoveryClassicAddress = nil
        }
        if reusingConnection {
            resetSettingRequests(preservingTimedOutReads: true)
            resetPlaybackReads()
            resetSoundPressureRead()
            fixedAlertsEnabled = false
            connectionTransition?.controlReady(session: controlSession)
        } else {
            resetCommandQueue()
            stream = SonyFrameStream()
            lastReceivedSequence = nil
        }
        stage = .protocolInfo
        linkState = .handshaking
        updateConnectionModeTimeout()
        scheduleHandshakeTimeout()
        send([0x00, 0x00])
    }

    #if !ACOUPLET_PUBLIC_APIS_ONLY
    private func retainMenuBarControls() {
        guard isReady, powerOffState == nil, !headphoneTestNeedsRecovery, !isSystemSleeping else { return }
        lastReadyMenuBarControls = MenuBarHeadphoneControls(self)
    }
    #endif

    private func scheduleHandshakeTimeout() {
        handshakeTimeoutWorkItem?.cancel()
        let identifier = UUID()
        handshakeID = identifier
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.handshakeID == identifier else { return }
                if self.linkState == .opening {
                    self.recordDiagnostic("control transport open timeout; waitingForRetirement=\(self.pendingClassicOpenID != nil)", failure: true)
                } else {
                    self.recordDiagnostic("handshake timeout; stage=\(self.stage)", failure: true)
                }
                if self.linkState == .opening, self.cachedServiceOpenIsAutomatic != nil {
                    self.handleOpenFailure(kIOReturnTimeout)
                } else if self.linkState == .opening {
                    self.fail(String(localized: "Could not connect to the headphones’ controls."))
                } else {
                    self.fail(String(localized: "The headphones did not respond."))
                }
            }
        }
        handshakeTimeoutWorkItem = timeout
        let deadline: DispatchTime = .now() + (linkState == .opening ? 10 : 30)
        #if DEBUG
        simulatedHandshakeTimeoutDeadline = deadline
        #endif
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: timeout)
    }

    private func resetPlaybackReads() {
        for timeout in playbackReadTimeouts.values { timeout.cancel() }
        playbackReadTimeouts = [:]
        playbackReads = [:]
        queuedPlaybackQueries = []
        playbackReadSequence = nil
        pendingPlaybackRefresh = []
        playbackSourceGeneration = 0
        playbackFreshQueries = []
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        musicVolumeReadbackID = nil
        musicStatusReadbackID = nil
        #endif
        playbackReadError = nil
    }

    private func resetSoundPressureRead() {
        soundPressureReadTimeout?.cancel()
        soundPressureReadTimeout = nil
        soundPressureRead = nil
        soundPressureReadError = nil
        lastSoundPressureRequest = nil
        invalidateSoundPressureReading()
        resetExposureRead()
    }

    private func resetExposureRead() {
        exposureReadTimeout?.cancel()
        exposureReadTimeout = nil
        exposureRead = nil
        exposureRequest = nil
        exposureHistory = nil
        currentExposure = nil
        exposureReadError = nil
        exposureRequiresReconnect = false
    }

    private func resetWearingStatusRead(preservingPendingRead: Bool = false) {
        wearingStatusReadTimeout?.cancel()
        wearingStatusReadTimeout = nil
        if preservingPendingRead, wearingStatusRead != nil {
            wearingStatusRead?.transmitted = true
            wearingStatusRead?.timedOut = true
        } else {
            wearingStatusRead = nil
        }
        invalidateWearingStatus()
    }

    private func resetCommandQueue() {
        connectionTimeAcknowledgment = nil
        codecRead = nil
        codecRepliesAreAmbiguous = false
        resetLegacyCapabilities()
        initialFeatureReadTimeout?.cancel()
        initialFeatureReadTimeout = nil
        initialFeatureReads = nil
        resetFirmwareUpdateReads()
        noiseControlRefresh?.work.cancel()
        noiseControlRefresh = nil
        noiseControlRefreshAttempted = false
        noiseControlSawValidChanging = false
        for timeout in noiseReadTimeouts.values { timeout.work?.cancel() }
        noiseReadTimeouts = [:]
        noiseMetadataReads = [:]
        legacyReads = [:]
        queuedLegacyReads = []
        resetLegacyOptionalReads()
        obsoleteLegacyBatteryReads = []
        obsoleteLegacyIndicatorReads = []
        resetLegacyDSEEReads()
        noiseAvailabilityReadObsolete = false
        resetLegacySoundEffectReads()
        resetSystemReads()
        resetVoiceGuidanceReads()
        resetBatteryReads()
        resetPowerReads()
        noiseControlRead = nil
        noiseControlReadSequence = nil
        queuedNoiseControlRead = false
        resetPlaybackReads()
        resetSoundPressureRead()
        resetWearingStatusRead()
        multipointReadbacks = []
        multipointQueuedReadSlot = nil
        sourceTransition?.controlLost(session: controlSession)
        deviceActionTransition?.controlLost(session: controlSession)
        deviceActionTimeout?.cancel()
        deviceActionTimeout = nil
        sourceTimeout?.cancel()
        sourceTimeout = nil
        inventoryReadTimeout?.cancel()
        inventoryReadTimeout = nil
        inventoryRead = nil
        commandQueue = SonyCommandQueue()
        resetLegacyPeripheralReads()
        modeReadbacks = []
        fixedAlertsEnabled = false
        transmittedFrame = nil
        acknowledgmentTimeout?.cancel()
        acknowledgmentTimeout = nil
        transmissionID = nil
    }

    private func send(_ payload: [UInt8], type: UInt8 = 0x0C, retryingDiscovery: Bool = false, prioritizing: Bool = false) {
        let isPowerOff = powerOffState == .sending && type == SonyPowerOffCommand.frameType && payload == powerOffPayload
        guard powerOffState == nil || isPowerOff else { return }
        if type == 0x0C, payload == SonyVoiceAssistantSetup.query, !canReadVoiceAssistantSetup { return }
        guard !isRunningHeadphoneTest
            || (checkingWearingPosition && type == SonyWearingPosition.frameType && payload == SonyWearingPosition.startPayload)
            || (type == 0x0C
            && (earTipFitTransition?.initialQueries.contains(payload) == true
                || payload == earTipFitTransition?.expectedPayload
                || headGesturePracticeTransition?.initialQueries.contains(payload) == true
                || payload == headGesturePracticeTransition?.expectedPayload
                || legacyOptimizerTransition?.pendingQueries.contains(payload) == true
                || payload == legacyOptimizerTransition?.expectedPayload
                || payload == noiseTest?.queryPayload
                || (payload.count == 3 && payload.prefix(2) == [0x64, 0x40]
                    && pendingChanges[.noiseTest] == Array(payload.dropFirst())))) else { return }
        #if DEBUG
        guard isSimulated || channel != nil || bleTransport?.isReady == true else { return }
        #else
        guard channel != nil else { return }
        #endif
        if type == 0x0C, legacyCapabilityReads?.currentQuery == payload {
            guard legacyCapabilityReads?.queued == false else { return }
            legacyCapabilityReads?.prepare(payload)
            if let frame = commandQueue.enqueue(payload: payload) { transmit(frame) }
            return
        }
        if type == 0x0C, legacyCapabilityQueries.contains(payload) { return }
        if legacyCapabilityReads != nil {
            deferredCapabilityCommands.append((payload, type, retryingDiscovery))
            return
        }
        if protocolInformation?.generation == .v1 {
            let isEqualizerQuery = equalizer.queryPayloads.contains(payload)
            let isSoundEffectQuery = legacySoundEffectQueryKind(payload) != nil
            let isIndicatorQuery = legacyIndicators.queryPayloads.contains(payload)
            let isConnectionAlert: Bool
            if payload == [0x94, 0x01, 0x00], protocolVersion.map({ $0 >= 0x4000 }) == true {
                isConnectionAlert = true
            } else if let transition = connectionTransition, transition.generation == .v1,
                      case .replyQueued(let alert, let action) = transition.phase {
                isConnectionAlert = payload == alert.replyPayload(action)
            } else {
                isConnectionAlert = false
            }
            let isTouchAssignment = touchAssignments.queryPayloads.contains(payload)
                || (payload.count >= 3 && payload.prefix(2) == [0xF8, 0x06]
                    && pendingChanges[.touchAssignments] == settingValue(payload, setting: .touchAssignments))
            let isVoiceGuidance = type == 0x0E && voiceGuidance.generation == .v1 && voiceGuidance.supportsGuidance
                && (voiceGuidance.queryPayloads.contains(payload)
                    || (payload.count == 4 && payload.prefix(3) == [0x48, 1, 1]
                        && voiceGuidance.setEnabledPayload(payload[3] == 1) == payload))
            let isLegacyDeviceList = type == 0x0E && multipoint.supportsLegacyInventory
                && (multipoint.queryPayloads.contains(payload) || payload == deviceActionTransition?.expectedPayload
                    || payload == legacyPairingModeRequest.flatMap { multipoint.legacyPairingModePayload($0) })
            let isSidetone = payload.count == 4 && payload[0] == 0xD8 && payload[1] == systemFeatures.sidetoneSlot
                && systemFeatures.sidetoneSetPayload(enabled: payload[3] == 1) == payload
            let isSpeakToChat = payload.count >= 4 && payload[1] == systemFeatures.speakToChatOptions?.variant.inquiry
                && (payload[0] == 0xF8 && pendingChanges[.system(.speakToChat)] == settingValue(payload, setting: .system(.speakToChat))
                    || payload[0] == 0xFC && pendingChanges[.speakToChatOptions] == settingValue(payload, setting: .speakToChatOptions))
            let isLegacyOnOff = payload.count == 4 && payload[0] == 0xF8
                && systemFeatures.legacyOnOffFeature(inquiry: payload[1]).flatMap { systemFeatures.setPayload($0, enabled: payload[3] == 1) } == payload
            guard isPowerOff || isVoiceGuidance || isLegacyDeviceList || (type == 0x0C && (
                  (legacyControls?.allows(payload) ?? [[0x04, 0x01], [0x04, 0x03], [0x06, 0x00]].contains(payload))
                    || isEqualizerQuery || equalizer.acceptsSetPayload(payload) || isTouchAssignment || isConnectionAlert
                    || equalizer.bassBoost.queryPayloads.contains(payload)
                    || (payload.count == 3 && payload[0] == 0x58 && payload[1] == equalizer.bassBoost.inquiryType)
                    || isIndicatorQuery || isSoundEffectQuery || legacySurround.acceptsSetPayload(payload) || legacySoundPosition.acceptsSetPayload(payload)
                    || systemFeatures.queryPayloads.contains(payload) || isSidetone || isSpeakToChat || isLegacyOnOff
                    || payload == multipointTransition?.expectedPayload
                    || playback.queryPayloads.contains(payload)
                    || (payload.first == 0xA4 && pendingPlaybackCommand.flatMap { playback.commandPayload($0) } == payload)
                    || (payload.first == 0xA8 && payload.last.flatMap { playback.volumePayload(Int($0)) } == payload)
                    || firmwareUpdateQueries[payload] != nil
                    || (legacyOptimizer.isSupported && (legacyOptimizerTransition?.pendingQueries.contains(payload) == true
                        || payload == legacyOptimizerTransition?.expectedPayload)))) else { return }
            if type == 0x0C, (payload.count == 2 && [0x06, 0x10, 0x60, 0x62, 0xE0, 0xE2, 0xE6].contains(payload[0])
                && legacyControls?.connectionQuality.queryPayloads.contains(payload) != true
                && standaloneNoiseControl(payload[1])?.queryPayloads.contains(payload) != true)
                || payload == [0x04, 0x02] || (isEqualizerQuery && payload != equalizer.parameterQueryPayload) || isSoundEffectQuery || isIndicatorQuery {
                guard legacyReads[payload] == nil, queuedLegacyReads.insert(payload).inserted else { return }
            }
        }
        if (type == 0x0C && ([[0x04, 0x01], [0x04, 0x03]].contains(payload) || payload == displayFirmwareQuery))
            || (type == 0x0C && payload == SonyVoiceAssistantSetup.query)
            || (type == 0x0E && payload == [0x06, 0x00] && supportsTable2)
            || (type == 0x0E && linkAutoSwitch.queryPayloads.contains(payload))
            || (type == SonyWearingPosition.frameType && wearingPosition.queryPayloads.contains(payload))
            || leAudioRestrictions.queryPayloads(frameType: type).contains(payload)
            || (protocolInformation?.generation == .v2
                && SonyConnectionIdentity.queryPayloads(frameType: type, supportedFunctions: supportedFunctions,
                                                       supportedFunctions2: supportedFunctions2).contains(payload)) {
            let key = [type] + payload
            if let read = discoveryReads[key] {
                guard retryingDiscovery, !read.retried, !read.resolved else { return }
                discoveryReads[key]?.retried = true
            } else {
                discoveryReads[key] = DiscoveryRead()
            }
        }
        if type == 0x0C, let inquiry = noiseControl?.inquiryType, payload == [0x60, inquiry] || payload == [0x62, inquiry] {
            guard noiseMetadataReads[payload] == nil else { return }
            noiseMetadataReads[payload] = 0
        }
        if type == 0x0C, payload.count == 2, payload[0] == 0x66, standaloneNoiseControl(payload[1]) == nil, payload[1] != 0x30 {
            guard noiseControlRead == nil, !queuedNoiseControlRead else { return }
            queuedNoiseControlRead = true
        }
        if type == 0x0C, systemReads[payload] != nil { return }
        if type == 0x0E, (microphoneOperation.queryPayloads + adaptiveVolumeWithLimitation.queryPayloads + auracast.queryPayloads + leAudioCapabilities.queryPayloads).contains(payload) {
            let key = [type] + payload
            guard systemReads[key] == nil else { return }
            systemReads[key] = SystemRead()
        }
        if type == 0x0C, payload == SonyAudioFeatures.codecQueryPayload, audioFeatures.supportsCodecStatus {
            if let codecRead {
                guard codecRead.transmissionOrdinal != nil else { return }
                codecRepliesAreAmbiguous = true
                invalidateCodecSource()
            }
            codecRead = CodecRead()
        }
        if type == 0x0C, (leAudioStandbyQueries.contains(payload)
            || payload.count == 2 && standaloneNoiseControl(payload[1])?.queryPayloads.contains(payload) == true)
            || noiseToggle?.queryPayloads.contains(payload) == true
            || payload == noiseTest?.queryPayload
            || legacyControls?.connectionQuality.queryPayloads.contains(payload) == true
            || legacyControls?.wearingControl.queryPayloads.contains(payload) == true
            || (protocolInformation?.generation == .v2 && payload.count == 2 && [0xE0, 0xE2].contains(payload[0])
                && audioFeatures.queryPayloads.contains(payload))
            || (payload == SonyAudioFeatures.upscalingQueryPayload && audioFeatures.supportsUpscalingStatus)
            || (earTipFit.supportsEarpieceSelection && (payload == SonyEarTipFit.selectionStatusQueryPayload
                || (payload == SonyEarTipFit.selectionQueryPayload && earTipFitTransition?.blocksCommands != true)))
            || systemReadSetting(payload) == .dsee || systemReadSetting(payload) == .soundLeakageReduction || systemReadSetting(payload) == .bassBoost
            || systemReadSetting(payload) == .voiceContents
            || (payload.count == 2 && SonyUpmix.Variant(rawValue: payload[1]).map {
                audioFeatures.upmix[$0] != nil && $0.queryPayloads.contains(payload)
            } == true)
            || systemReadSetting(payload) == .lrBalanceCorrection || systemReadSetting(payload) == .turnKeyEQ
            || systemReadSetting(payload) == .ultSoundEffectAssignment
            || systemReadSetting(payload) == .customSoundEffect
            || systemReadSetting(payload) == .soundEffect || systemReadSetting(payload) == .customEQ
            || (audioFeatures.tvSoundBooster != nil && SonyTVSoundBooster.queryPayloads.contains(payload))
            || (audioFeatures.soundFieldOptimization != nil && SonySoundFieldOptimization.queryPayloads.contains(payload))
            || audioFeatures.backgroundMusic?.queryPayloads.contains(payload) == true
            || systemReadSetting(payload) == .listeningModeAssignments
            || touchAssignments.queryPayloads.contains(payload)
            || automaticPowerOff?.queryPayloads.contains(payload) == true
            || systemFeatures.voiceAssistant?.queryPayloads.contains(payload) == true
            || (payload.first == 0xD0 && systemFeatures.queryPayloads.contains(payload))
            || (payload.count == 2 && [0xD2, 0xD6].contains(payload[0]) && payload[1] == systemFeatures.sidetoneSlot)
            || (payload.count == 2 && [0xF0, 0xF2, 0xF6, 0xFA].contains(payload[0]) && systemFeatures.queryPayloads.contains(payload)) {
            systemReads[payload] = SystemRead()
        }
        if protocolInformation?.generation == .v2, type == 0x0C, payload.count == 2, payload[0] == 0x22,
           SonyBatteries.queryTypes(supportedFunctions: supportedFunctions).contains(payload[1]) {
            guard batteryReads[payload] == nil else { return }
            batteryReads[payload] = BatteryRead()
        }
        if type == 0x0E, voiceGuidance.queryPayloads.contains(payload) {
            guard voiceGuidanceReads[payload] == nil else { return }
            voiceGuidanceReads[payload] = SystemRead()
        }
        if type == SonySpeakerLighting.frameType,
           speakerLighting.queryPayloads.contains(payload) || djControl.queryPayloads.contains(payload)
            || karaoke.queryPayloads.contains(payload) {
            guard lightingReads[payload] == nil else { return }
            lightingReads[payload] = SystemRead()
        }
        if let setting = powerQuerySetting(payload, type: type) {
            let key = [type] + payload
            guard powerReads[key] == nil, powerFeatures.queryPayloads(frameType: type).contains(payload) else { return }
            powerReads[key] = PowerRead(features: powerFeatures, setting: setting)
        }
        if type == 0x0C, playback.queryPayloads.contains(payload) {
            if playbackReads[payload] != nil {
                playbackReads[payload]?.refreshRequested = true
                return
            }
            guard queuedPlaybackQueries.insert(payload).inserted else { return }
        }
        if type == 0x0C, payload.count == 2, payload[0] == 0xD6, payload[1] == systemFeatures.multipointSlot {
            guard multipointQueuedReadSlot != payload[1] else { return }
            guard multipointReadbacks.isEmpty || multipointTransition?.phase == .queuedReadback else { return }
            multipointQueuedReadSlot = payload[1]
        }
        if type == 0x0E, multipoint.supportsLegacyInventory, payload == [0x30, 1] || payload == [0x32, 1] {
            guard legacyPeripheralReads[payload] == nil else { return }
            legacyPeripheralReads[payload] = SystemRead()
        }
        if type == 0x0E, payload.count == 2, payload[0] == 0x36, payload[1] == multipoint.deviceInventoryInquiryType {
            guard inventoryRead == nil else { return }
            let request = deviceActionTransition?.phase == .queuedReadback ? deviceActionTransition?.requestID
                : sourceTransition?.phase == .queuedReadback ? sourceTransition?.requestID : nil
            inventoryRead = InventoryRead(requestID: request)
        }
        if type == 0x0C, payload == equalizer.parameterQueryPayload {
            if let equalizerRead {
                if equalizerRead.timedOut, settingRequests[.equalizerReadback] != nil { failEqualizerReadback() }
                return
            }
            let setting: Setting? = settingRequests[.equalizerReadback] != nil ? .equalizerReadback
                : settingRequests[.equalizer] != nil ? .equalizer : nil
            equalizerRead = EqualizerRead(setting: setting, requestID: setting.flatMap { settingRequests[$0] })
        }
        if type == 0x0C, !(payload.count == 2 && payload[0] == 0xE6
            && payload[1] == audioFeatures.connectionModeInquiryType && initialFeatureReads?.queued == true) {
            initialFeatureReads?.prepare(payload)
        }
        if type == 0x0C { noiseControlReadSequence?.prepare(payload) }
        let isVolumeWrite = type == 0x0C && payload.first == 0xA8 && playbackVolumeSetting(payload) == .playbackVolume
        if let frame = commandQueue.enqueue(payload: payload, type: type, prioritizing: prioritizing || isVolumeWrite) { transmit(frame) }
    }

    private func transmit(_ frame: SonyFrame) {
        if frame.type == 0x0C, frame.payload.starts(with: SonyVoiceAssistantSideAlert.replyPrefix),
           !(systemControlContextIsAvailable && supportedFunctions.contains(SonyVoiceAssistantSideAlert.capability)
             && voiceAssistantSideReply?.payload == frame.payload
             && voiceAssistantSideReply?.requestID == settingRequests[.voiceAssistant]) {
            voiceAssistantSideReply = nil
            discardUnsentSetting(.voiceAssistant, error: String(localized: "Voice assistant settings changed before the change could be sent."))
            return
        }
        if frame.type == 0x0C, frame.payload.starts(with: [0xF8, SonySystemFeature.adaptiveVolume.rawValue]),
           !systemFeatureIsAvailable(.adaptiveVolume) {
            discardUnsentSetting(.system(.adaptiveVolume), error: String(localized: "Adaptive Volume Control became unavailable before the change could be sent."))
            return
        }
        let isMusicHandoverWrite = frame.type == 0x0E && frame.payload.prefix(2) == [0x38, 0x03]
        let isAdaptiveVolumeWrite = frame.type == 0x0E && frame.payload.starts(with: SonyAdaptiveVolumeWithLimitation.writePrefix)
        let isAdaptiveVolumeCautionReply = frame.type == 0x0C
            && (frame.payload.starts(with: [0x98, 0, 0x5A]) || frame.payload.starts(with: [0x98, 0, 0x5B]))
        if (isAdaptiveVolumeWrite || isAdaptiveVolumeCautionReply), !adaptiveVolumeWriteIsCurrent(frame) {
            adaptiveVolumeCautionReply = nil
            discardUnsentSetting(.adaptiveVolumeWithLimitation, error: String(localized: "Adaptive Volume Control became unavailable before the change could be sent."))
            return
        }
        let isMicrophoneOperationWrite = frame.type == 0x0E && frame.payload.starts(with: SonyMicrophoneOperation.writePrefix)
        if isMicrophoneOperationWrite, !microphoneOperationWriteIsCurrent(frame.payload) {
            discardUnsentSetting(.microphoneOperation, error: String(localized: "Microphone settings changed before the command could be sent."))
            return
        }
        let isTVSoundBoosterWrite = frame.type == 0x0C && frame.payload.starts(with: SonyTVSoundBooster.writePrefix)
        if isTVSoundBoosterWrite, !tvSoundBoosterWriteIsCurrent(frame.payload) {
            discardUnsentSetting(.tvSoundBooster, error: String(localized: "TV Sound Booster became unavailable before the change could be sent."))
            return
        }
        let isSoundFieldOptimizationWrite = frame.type == 0x0C && frame.payload.count == 3
            && frame.payload.starts(with: SonySoundFieldOptimization.writePrefix)
        if isSoundFieldOptimizationWrite, !soundFieldOptimizationWriteIsCurrent(frame.payload) {
            discardUnsentSetting(.soundFieldOptimization, error: String(localized: "Sound Field Optimization became unavailable before the change could be sent."))
            return
        }
        let upmixWrite = frame.type == 0x0C && frame.payload.count == 3 && frame.payload[0] == 0xE8
            ? SonyUpmix.Variant(rawValue: frame.payload[1]) : nil
        if let upmixWrite, !upmixWriteIsCurrent(frame.payload, variant: upmixWrite) {
            discardUnsentSetting(.upmix(upmixWrite), error: String(localized: "Upmix became unavailable before the change could be sent."))
            return
        }
        let isBackgroundMusicWrite = frame.type == 0x0C && frame.payload.count == 4
            && frame.payload[0] == 0xE8 && [0x03, 0x09].contains(frame.payload[1])
        if isBackgroundMusicWrite, !backgroundMusicWriteIsCurrent(frame.payload) {
            discardUnsentSetting(.backgroundMusic, error: String(localized: "Background Music settings changed before the command could be sent."))
            return
        }
        let isListeningModeAssignmentWrite = frame.type == 0x0C && frame.payload.starts(with: SonyListeningModeAssignments.writePrefix)
        if isListeningModeAssignmentWrite, !listeningModeAssignmentWriteIsCurrent(frame.payload) {
            discardUnsentSetting(.listeningModeAssignments, error: String(localized: "Listening mode assignments changed before the command could be sent."))
            return
        }
        if frame.type == 0x0E, frame.payload.count == 3, frame.payload[1] == 0x05,
           frame.payload[0] == 0x54 || frame.payload[0] == 0x58 {
            let enabling = frame.payload[0] == 0x54
            let setting: Setting = enabling ? .maxVolumeEnabled : .maxVolumePreset
            let expected = enabling ? volumeProtection.enablePayload
                : SonyVolumeProtection.LimitPreset(rawValue: frame.payload[2]).flatMap(volumeProtection.limitPayload)
            guard systemControlContextIsAvailable, hasCurrentTable2Capabilities,
                  frame.payload == expected, pendingChanges[setting] == [frame.payload[2]] else {
                discardUnsentSetting(setting, error: String(localized: "The volume limit changed before the command could be sent."))
                return
            }
        }
        let lightingSetting: Setting?
        if frame.type == SonySpeakerLighting.frameType, let parameter = SonySpeakerLighting.Parameter.setting(frame.payload) {
            lightingSetting = .speakerLighting(parameter)
        } else if frame.type == SonyDJControl.frameType, frame.payload.count >= 5, frame.payload[0] == 0x78,
                  [0, 3].contains(frame.payload[1]) {
            lightingSetting = .speakerDJ
        } else if frame.type == SonyKaraoke.frameType, let setting = SonyKaraoke.settingForCommand(frame.payload) {
            lightingSetting = .speakerKaraoke(setting)
        } else if frame.type == 0x0C, frame.payload.prefix(3) == [0x98, 0, 0x88] {
            lightingSetting = .speakerLighting(.mode)
        } else {
            lightingSetting = nil
        }
        if let lightingSetting, !lightingWriteIsCurrent(frame, setting: lightingSetting) {
            discardLightingWrite(frame, setting: lightingSetting)
            return
        }
        let isPartyLightingWrite = frame.type == SonySpeakerLighting.frameType
            && (frame.payload.count == 8 && frame.payload.prefix(2) == [0x7C, 1]
                || frame.payload.count == 5 && frame.payload.first == 0x7C && [0, 3].contains(frame.payload[1]))
        let isLEAudioStandbyWrite = frame.type == 0x0C && frame.payload.count == 4
            && frame.payload.starts(with: SonyLEAudioStandby.writePrefix)
        if isLEAudioStandbyWrite, !leAudioStandbyWriteIsCurrent(frame.payload) {
            discardUnsentSetting(.leAudioStandby, error: String(localized: "LE Audio preference became unavailable before the command could be sent."))
            return
        }
        let auracastSetting = auracastSetting(type: frame.type, payload: frame.payload)
        if let auracastSetting, !auracastWriteIsCurrent(frame.payload, setting: auracastSetting) {
            discardUnsentSetting(auracastSetting, error: String(localized: "Auracast became unavailable before the command could be sent."))
            return
        }
        let isKaraokeSample = frame.type == SonyKaraoke.frameType && frame.payload.count == 3
            && frame.payload[0] == 0x7C && [2, 4].contains(frame.payload[1])
        if isKaraokeSample, !karaokeSampleIsCurrent(frame.payload) {
            if let next = commandQueue.discardUnsentPending() { transmit(next) }
            return
        }
        if isPartyLightingWrite, !partyLightingWriteIsCurrent(frame) {
            discardPartyLightingWrite(frame)
            return
        }
        if discoveryReads[[frame.type] + frame.payload]?.resolved == true {
            if let next = commandQueue.discardUnsentPending() { transmit(next) }
            return
        }
        if frame.type == 0x0C, frame.payload.first == 0x66, frame.payload.last == noiseControlRead?.asmType,
           noiseControlRead?.timedOut == true {
            queuedNoiseControlRead = false
            if let next = commandQueue.discardUnsentPending() { transmit(next) }
            return
        }
        if frame.type == 0x0C, frame.payload.first == 0xA8, playbackVolumeSetting(frame.payload) == .playbackVolume,
           queuedMusicVolumeIsCurrent?() == false {
            discardQueuedMusicVolume()
            return
        }
        if frame.type == 0x0E, frame.payload.count >= 3, frame.payload[0] == 0x48,
           let setting = voiceGuidanceSetting(for: frame.payload[1]) {
            let enabled = voiceGuidance.generation == .v1 ? frame.payload.last == 1 : frame.payload[2] == 0
            let expected: [UInt8]?
            switch setting {
            case .voiceGuidance: expected = voiceGuidance.setEnabledPayload(enabled)
            case .voiceGuidanceLanguage: expected = voiceGuidance.setLanguagePayload(frame.payload[3])
            case .voiceGuidanceTone(let tone): expected = voiceGuidance.setTonePayload(tone, enabled: enabled)
            default:
                expected = voiceGuidance.setVolumePayload(Int(Int8(bitPattern: frame.payload[2])), playTestAudio: frame.payload.last == 0)
            }
            guard systemControlContextIsAvailable, unconfirmedChanges[setting] == nil,
                  pendingChanges[setting] == settingValue(frame.payload, setting: setting), expected == frame.payload else {
                discardUnsentSetting(setting, error: String(localized: "Voice guidance settings changed before the change could be sent."))
                return
            }
        }
        if protocolInformation?.generation == .v2, frame.type == 0x0C, frame.payload.count == 3,
           frame.payload.prefix(2) == [0xF8, 0x04] {
            guard voiceAssistantIsAvailable, unconfirmedChanges[.voiceAssistant] == nil,
                  pendingChanges[.voiceAssistant] == settingValue(frame.payload, setting: .voiceAssistant),
                  systemFeatures.voiceAssistant?.setPayload(SonyVoiceAssistantOption(rawValue: frame.payload[2])) == frame.payload else {
                discardUnsentSetting(.voiceAssistant, error: String(localized: "Voice assistant settings changed before the change could be sent."))
                return
            }
        }
        if frame.type == 0x0C, frame.payload.count == 4, frame.payload[0] == 0xD8,
           pendingChanges[.sidetone] == Array(frame.payload.dropFirst()) || frame.payload[1] == systemFeatures.sidetoneSlot {
            guard sidetoneIsAvailable, unconfirmedChanges[.sidetone] == nil,
                  pendingChanges[.sidetone] == settingValue(frame.payload, setting: .sidetone),
                  systemFeatures.sidetoneSetPayload(enabled: frame.payload[3] == (systemFeatures.generation == .v1 ? 1 : 0)) == frame.payload else {
                discardUnsentSetting(.sidetone, error: String(localized: "Sidetone controls changed before the change could be sent."))
                return
            }
        }
        if frame.type == 0x0C, frame.payload.count >= 2, let state = automaticPowerOff,
           frame.payload[1] == state.inquiryType, frame.payload[0] == (state.generation == .v1 ? 0xF8 : 0x28) {
            guard automaticPowerOffIsAvailable, unconfirmedChanges[.automaticPowerOff] == nil,
                  pendingChanges[.automaticPowerOff] == settingValue(frame.payload, setting: .automaticPowerOff),
                  state.acceptsSetPayload(frame.payload) else {
                discardUnsentSetting(.automaticPowerOff, error: String(localized: "Automatic power-off settings changed before the change could be sent."))
                return
            }
        }
        if frame.type == 0x0C, frame.payload.count >= 3, frame.payload[0] == 0xF8,
           let feature = systemFeature(inquiry: frame.payload[1]) {
            let enabled = protocolInformation?.generation == .v1 ? frame.payload.last == 1 : frame.payload[2] == 0
            guard systemFeatureIsAvailable(feature),
                  systemFeaturePayload(feature, enabled: enabled) == frame.payload,
                  pendingChanges[.system(feature)] == settingValue(frame.payload, setting: .system(feature)),
                  unconfirmedChanges[.system(feature)] == nil,
                  feature != .speakToChat || (pendingChanges[.speakToChatOptions] == nil && unconfirmedChanges[.speakToChatOptions] == nil) else {
                discardUnsentSetting(.system(feature), error: String(localized: "System settings changed before the command could be sent."))
                return
            }
        }
        if frame.type == 0x0C, frame.payload.count >= 3,
           frame.payload[1] == touchAssignments.inquiryType, frame.payload[0] == 0xF8 || frame.payload[0] == 0xFC {
            let setting: Setting = frame.payload[0] == 0xF8 ? .touchAssignments : .touchCustomActions
            guard systemControlContextIsAvailable, let change = queuedTouchChange,
                  unconfirmedChanges[.touchAssignments] == nil, unconfirmedChanges[.touchCustomActions] == nil else {
                discardUnsentSetting(setting, error: String(localized: "Touch controls changed before the command could be sent."))
                return
            }
            let expected: [UInt8]?
            if frame.payload[0] == 0xF8 {
                if touchAssignments.selectedPresets == change.selection,
                   let index = touchAssignments.keys?.firstIndex(where: { $0.key == change.key }),
                   frame.payload.count > index + 3 {
                    expected = touchAssignments.setPayload(key: change.key, preset: frame.payload[index + 3])
                } else {
                    expected = nil
                }
            } else {
                expected = frame.payload.count == 7 && touchAssignments.selectedPreset(key: change.key) == frame.payload[3]
                    && Set(touchAssignments.keysUsingPreset(frame.payload[3]).map(\.key)) == change.sharedKeys
                    ? touchAssignments.setActionPayload(key: change.key, action: frame.payload[5], function: frame.payload[6]) : nil
            }
            guard expected == frame.payload, pendingChanges[setting] == settingValue(frame.payload, setting: setting) else {
                discardUnsentSetting(setting, error: String(localized: "Touch controls changed before the command could be sent."))
                return
            }
        }
        if protocolInformation?.generation == .v1, frame.type == 0x0C, frame.payload.first == 0x48 {
            guard frame.payload.count == 3, let kind = SonyLegacySoundEffect.Kind(rawValue: frame.payload[1]) else {
                fail(String(localized: "Sound effects became unavailable before the change could be sent."))
                return
            }
            guard legacySoundEffect(kind).acceptsSetPayload(frame.payload) else {
                discardUnsentSetting(.legacySoundEffect(kind), error: String(localized: "Sound effects became unavailable before the change could be sent."))
                return
            }
        }
        if frame.type == 0x0C, frame.payload.first == 0x84 {
            guard let transition = legacyOptimizerTransition, transition.session == controlSession, isReady,
                  protocolInformation?.generation == transition.inquiry.generation,
                  legacyOptimizer.inquiry == transition.inquiry,
                  frame.payload == transition.expectedPayload,
                  frame.payload != transition.inquiry.startPayload || legacyOptimizer.canStart else {
                fail(String(localized: "NC Optimizer changed before the command could be sent."))
                return
            }
        }
        if protocolInformation?.generation == .v1, frame.payload.prefix(2) == [0xE8, 0x02],
           legacyControls?.dsee.acceptsSetPayload(frame.payload) != true {
            discardUnsentSetting(.dsee, error: String(localized: "DSEE became unavailable before the change could be sent."))
            return
        }
        if frame.type == 0x0C, let inquiry = audioFeatures.dseeInquiry, frame.payload.prefix(2) == [0xE8, inquiry] {
            guard !listeningModeExcludesDSEE, frame.payload.count == 3,
                  audioFeatures.dseeSetPayload(SonyDSEEMode(rawValue: frame.payload[2])) == frame.payload else {
                discardUnsentSetting(.dsee, error: String(localized: "DSEE became unavailable before the change could be sent."))
                return
            }
        }
        let isVoiceContentsWrite = frame.type == 0x0C && frame.payload.starts(with: SonyVoiceContents.writePrefix)
        if isVoiceContentsWrite, !voiceContentsWriteIsCurrent(frame.payload) {
            discardUnsentSetting(.voiceContents, error: String(localized: "Sound effects became unavailable before the change could be sent."))
            return
        }
        if frame.type == 0x0C, frame.payload.prefix(2) == [0xE8, SonySoundLeakageReduction.inquiry] {
            guard unconfirmedChanges[.soundLeakageReduction] == nil,
                  soundLeakageReductionPayload(enabled: frame.payload[2] == 0) == frame.payload,
                  pendingChanges[.soundLeakageReduction] == Array(frame.payload.dropFirst(2)) else {
                discardUnsentSetting(.soundLeakageReduction, error: String(localized: "Sound effects became unavailable before the change could be sent."))
                return
            }
        }
        if frame.type == 0x0C, frame.payload.prefix(2) == [0x64, 0x40] {
            guard isReady, powerOffState == nil, frame.payload.count == 3,
                  noiseTest?.setPayload(start: frame.payload[2] == 0) == frame.payload,
                  noiseTest?.active == (frame.payload[2] == 1),
                  frame.payload[2] == 1 || noiseControl?.canSet == true,
                  pendingChanges[.noiseTest] == Array(frame.payload.dropFirst()),
                  connectionTransition?.isFinished != false, sourceTransition?.isFinished != false,
                  multipointTransition?.isFinished != false, deviceActionTransition?.isFinished != false else {
                discardUnsentSetting(.noiseTest, error: String(localized: "The noise-control test changed before the command could be sent."))
                noiseTestCompletion = nil
                return
            }
        }
        if frame.type == 0x0C, frame.payload.first == 0x68 {
            if frame.payload[1] == 0x30 {
                guard canSetNoiseToggleIgnoringPending, noiseToggle?.key == noiseToggleWriteKey,
                      frame.payload.count == 3, noiseToggle?.setPayload(frame.payload[2]) == frame.payload else {
                    discardUnsentSetting(.noiseToggle, error: String(localized: "Noise controls changed before the command could be sent."))
                    return
                }
            } else if let standalone = standaloneNoiseControl(frame.payload[1]) {
                guard isReady, powerOffState == nil, !isRunningHeadphoneTest,
                      connectionTransition?.isFinished != false, sourceTransition?.isFinished != false,
                      multipointTransition?.isFinished != false, deviceActionTransition?.isFinished != false,
                      standalone.acceptsSetPayload(frame.payload), unconfirmedChanges[.noiseControl] == nil else {
                    fail(String(localized: "Noise controls changed before the command could be sent."))
                    return
                }
            } else {
                guard noiseControlUnavailableReason == nil,
                  noiseControl == nil || noiseControl?.state == noiseControlWriteState,
                  noiseControl?.validatedState(frame.payload) != nil || decodedNoiseControlMode(frame.payload).map(availableNoiseModes.contains) == true else {
                    fail(String(localized: "Noise controls changed before the command could be sent."))
                    return
                }
            }
        }
        if frame.type == 0x0C, frame.payload.first == 0x58 {
            if frame.payload.prefix(2) == [0x58, 0x50] {
                guard systemControlContextIsAvailable,
                      equalizer.lrBalanceCorrection.setPayload(enabled: frame.payload[2] == 0) == frame.payload,
                      pendingChanges[.lrBalanceCorrection] == Array(frame.payload.dropFirst(2)) else {
                    discardUnsentSetting(.lrBalanceCorrection, error: String(localized: "Sound effects became unavailable before the change could be sent."))
                    return
                }
            } else if frame.payload.count == 3, frame.payload[1] == equalizer.bassBoost.inquiryType {
                guard systemControlContextIsAvailable,
                      equalizer.bassBoost.setPayload(Int(Int8(bitPattern: frame.payload[2]))) == frame.payload,
                      pendingChanges[.bassBoost] == [frame.payload[2]] else {
                    discardUnsentSetting(.bassBoost, error: String(localized: "Sound effects became unavailable before the change could be sent."))
                    return
                }
            } else if frame.payload.count >= 2, [0x32, 0x37].contains(frame.payload[1]) {
                guard turnKeyWriteIsCurrent(frame.payload) else {
                    discardUnsentSetting(.turnKeyEQ, error: String(localized: "Equalizer settings became unavailable before the command could be sent."))
                    return
                }
            } else if frame.payload.prefix(2) == [0x58, 0x40] {
                guard ultAssignmentWriteIsCurrent(frame.payload) else {
                    discardUnsentSetting(.ultSoundEffectAssignment, error: String(localized: "Sound effects became unavailable before the change could be sent."))
                    return
                }
            } else if frame.payload.count >= 2, (0x33...0x35).contains(frame.payload[1]) {
                guard customSoundEffectWriteIsCurrent(frame.payload) else {
                    discardUnsentSetting(.customSoundEffect, error: String(localized: "Sound effects became unavailable before the change could be sent."))
                    return
                }
            } else if let standalone = standaloneEQSetting(for: frame.payload) {
                guard standaloneEQWriteIsCurrent(frame.payload, setting: standalone) else {
                    discardUnsentSetting(standalone, error: String(localized: "Sound effects became unavailable before the change could be sent."))
                    return
                }
            } else if listeningModeExcludesEqualizer {
                discardUnsentSetting(.equalizer, error: String(localized: "Equalizer settings became unavailable before the command could be sent."))
                return
            } else if !equalizer.acceptsSetPayload(frame.payload, changingULTMode: requestedEqualizerULTModeChange) {
                let message = String(localized: "Equalizer settings became unavailable before the command could be sent.")
                if equalizer.supportsULT {
                    discardUnsentSetting(.equalizer, error: message)
                    sendRequestedEqualizer()
                } else {
                    fail(message)
                }
                return
            }
        }
        if frame.type == 0x0C, frame.payload.prefix(2) == [0xF4, 0x10] {
            guard let transition = headGesturePracticeTransition, transition.session == controlSession,
                  frame.payload == transition.expectedPayload, isReady,
                  frame.payload != SonyHeadGesturePractice.enterPayload
                    || (headGesturePractice.available == true && headGesturePractice.mode != .in
                        && systemFeatures[.headGestures]?.available != false) else {
                fail(String(localized: "Head-gesture practice changed before the command could be sent."))
                return
            }
        }
        if protocolInformation?.generation == .v2, frame.type == 0x0C, frame.payload.count >= 2, frame.payload[1] == 0x06,
           frame.payload[0] == 0xF4 || frame.payload[0] == 0xF8 {
            guard let transition = earTipFitTransition, transition.session == controlSession,
                  frame.payload == transition.expectedPayload, isReady,
                  earTipFit.status?.mode != .in || earTipFit.status?.count == 1 else {
                fail(String(localized: "The fit-test state changed before the command could be sent."))
                return
            }
            if frame.payload == SonyEarTipFit.startPayload(series: transition.series) {
                guard earTipFit.status?.available == true, earTipFit.status?.mode == .in,
                      earTipFit.status?.result == .noError else {
                    fail(String(localized: "The fit test became unavailable before it could start."))
                    return
                }
            }
        }
        if SonyPowerOffCommand.matches(frame) {
            guard isReady, frame.payload == powerOffPayload, powerOffState == .sending,
                  powerOffRequestSession == controlSession else {
                fail(String(localized: "The headphone connection changed before the power-off command could be sent."))
                return
            }
        }
        if frame.type == 0x0C, frame.payload.first == 0xA4 || frame.payload.first == 0xA8 {
            let isAction = frame.payload.first == 0xA4
            let expected = isAction ? pendingPlaybackCommand.flatMap { playback.commandPayload($0) }
                : frame.payload.last.flatMap {
                    playbackVolumeSetting(frame.payload) == .callVolume ? playback.callVolumePayload(Int($0)) : playback.volumePayload(Int($0))
                }
            let source = isAction ? queuedPlaybackSource : queuedVolumeSource
            guard connectionTransition?.isFinished != false, multipointTransition?.isFinished != false,
                  sourceTransition?.isFinished != false, deviceActionTransition?.isFinished != false,
                  !multipoint.inventoryIsStale, expected == frame.payload,
                  source == multipoint.selectedSource?.address else {
                fail(String(localized: "Playback controls changed while waiting. Reconnect the headphones and try again."))
                return
            }
        }
        if frame.type == 0x0C, frame.payload.count == 4, frame.payload.prefix(2) == [0x98, 0x00],
           (0x82...0x85).contains(frame.payload[2]) {
            guard let change = staminaChange, change.replyPayload == frame.payload,
                  change.requestID == settingRequests[.stamina], change.session == controlSession,
                  systemControlContextIsAvailable, fixedAlertsEnabled,
                  powerFeatures.stamina?.setPayload(enabled: change.enabled) != nil else {
                unconfirmedChanges[.stamina] = pendingChanges[.stamina]
                discardUnsentSetting(.stamina, error: String(localized: "STAMINA settings changed before the confirmation could be sent."))
                send([0x26, 0x0E])
                return
            }
        }
        if frame.type == 0x0C, frame.payload.count == 4, frame.payload.prefix(3) == [0x98, 0x06, 0x0A] {
            guard let change = bluetoothStandbyChange, change.replyPayload == frame.payload,
                  change.requestID == settingRequests[.bluetoothStandby], change.session == controlSession,
                  systemControlContextIsAvailable, powerFeatures.bluetoothStandby?.setPayload(enabled: false) != nil else {
                unconfirmedChanges[.bluetoothStandby] = pendingChanges[.bluetoothStandby]
                discardUnsentSetting(.bluetoothStandby, error: String(localized: "Bluetooth Standby became unavailable before the confirmation could be sent."))
                send([0x26, 0x0D])
                return
            }
        }
        if frame.payload.first == 0x28, frame.payload.count >= 3 {
            if (frame.type == 0x0C && frame.payload[1] == 0x0C) || (frame.type == 0x0E && frame.payload[1] == 0x01) {
                guard systemControlContextIsAvailable, unconfirmedChanges[.batteryCare] == nil,
                      pendingChanges[.batteryCare] == settingValue(frame.payload, setting: .batteryCare),
                      powerFeatures.batteryCare?.frameType == frame.type,
                      powerFeatures.batteryCare?.setPayload(enabled: frame.payload[2] == 0) == frame.payload else {
                    discardUnsentSetting(.batteryCare, error: String(localized: "Battery Care became unavailable before the change could be sent."))
                    return
                }
            } else if let setting = powerQuerySetting([0x26, frame.payload[1]], type: frame.type),
                      [.powerSavingMode, .bluetoothStandby, .autoStandby].contains(setting) {
                let expected: [UInt8]?
                switch setting {
                case .powerSavingMode: expected = powerFeatures.powerSavingMode?.setPayload(enabled: frame.payload[2] == 0)
                case .bluetoothStandby: expected = powerFeatures.bluetoothStandby?.setPayload(enabled: frame.payload[2] == 0)
                default: expected = powerFeatures.autoStandby?.setPayload(enabled: frame.payload[2] == 0)
                }
                guard systemControlContextIsAvailable, unconfirmedChanges[setting] == nil,
                      pendingChanges[setting] == settingValue(frame.payload, setting: setting), expected == frame.payload else {
                    discardUnsentSetting(setting, error: String(localized: "Power settings became unavailable before the change could be sent."))
                    return
                }
            } else if frame.type == 0x0C, frame.payload[1] == 0x0E {
                guard systemControlContextIsAvailable, fixedAlertsEnabled, supportedFunctions.contains(0x90),
                      unconfirmedChanges[.stamina] == nil,
                      pendingChanges[.stamina] == settingValue(frame.payload, setting: .stamina),
                      powerFeatures.stamina?.setPayload(enabled: frame.payload[2] == 0) == frame.payload else {
                    discardUnsentSetting(.stamina, error: String(localized: "STAMINA became unavailable before the change could be sent."))
                    return
                }
            } else if frame.type == 0x0C, frame.payload[1] == 0x0F {
                guard systemControlContextIsAvailable, unconfirmedChanges[.touchPanelBacklight] == nil,
                      pendingChanges[.touchPanelBacklight] == settingValue(frame.payload, setting: .touchPanelBacklight),
                      powerFeatures.touchPanelBacklight?.setPayload(enabled: frame.payload[2] == 0) == frame.payload else {
                    discardUnsentSetting(.touchPanelBacklight, error: String(localized: "Touch-panel backlight settings became unavailable before the change could be sent."))
                    return
                }
            } else if frame.type == 0x0C, frame.payload[1] == 0x0B, frame.payload.count == 4 {
                let setting: Setting = frame.payload[3] == 1 ? .powerSaveEffect : .autoPowerSave
                let other: Setting = setting == .powerSaveEffect ? .autoPowerSave : .powerSaveEffect
                let expected = frame.payload[3] == 1 ? powerFeatures.autoPowerSave?.cancelEffectPayload
                    : powerFeatures.autoPowerSave?.setPayload(enabled: frame.payload[2] == 0)
                guard systemControlContextIsAvailable,
                      unconfirmedChanges[setting] == nil, unconfirmedChanges[other] == nil,
                      pendingChanges[other] == nil,
                      pendingChanges[setting] == settingValue(frame.payload, setting: setting),
                      expected == frame.payload else {
                    discardUnsentSetting(setting, error: String(localized: "Power-saving settings changed before the command could be sent."))
                    return
                }
            }
        }
        if frame.type == 0x0C, frame.payload.count >= 2, frame.payload[0] == 0xFC,
           let options = systemFeatures.speakToChatOptions, frame.payload[1] == options.variant.inquiry {
            guard systemFeatureIsAvailable(.speakToChat),
                  pendingChanges[.system(.speakToChat)] == nil, unconfirmedChanges[.system(.speakToChat)] == nil,
                  unconfirmedChanges[.speakToChatOptions] == nil,
                  pendingChanges[.speakToChatOptions] == settingValue(frame.payload, setting: .speakToChatOptions),
                  let current = options.sensitivity, let delay = options.delay,
                  let currentPayload = options.setPayload(sensitivity: current, delay: delay),
                  options == queuedSpeakToChatOptions || currentPayload == frame.payload else {
                discardUnsentSetting(.speakToChatOptions, error: String(localized: "Speak-to-Chat settings changed. Try again."))
                return
            }
            queuedSpeakToChatOptions = nil
        }
        if frame.type == 0x0C, frame.payload == multipointTransition?.expectedPayload,
           multipointTransition?.validateForTransmission(model: systemFeatures, session: controlSession) == false {
            fail(multipointTransition?.failureMessage ?? String(localized: "Device connection controls became unavailable."))
            return
        }
        if frame.type == 0x0E, frame.payload.count == 19, frame.payload.starts(with: [0x3C, 0x01]),
           frame.payload != sourceTransition?.expectedPayload {
            if let next = commandQueue.discardUnsentPending() { transmit(next) }
            return
        }
        if frame.type == 0x0E, frame.payload == sourceTransition?.expectedPayload,
           sourceTransition?.validateForTransmission(model: multipoint, session: controlSession) == false {
            if frame.payload.first == 0x38 || frame.payload.first == 0x3C {
                advanceSourceTransition()
                if let next = commandQueue.discardUnsentPending() { transmit(next) }
            } else {
                fail(sourceTransition?.failureMessage ?? String(localized: "Audio source controls became unavailable."))
            }
            return
        }
        if frame.type == 0x0E, frame.payload == deviceActionTransition?.expectedPayload,
           deviceActionTransition?.validateForTransmission(model: multipoint, session: controlSession,
                                                           unavailableReason: leAudioUnavailableReason(.pairedDevices)) == false {
            advanceDeviceActionTransition()
            if let next = commandQueue.discardUnsentPending() { transmit(next) }
            return
        }
        if frame.type == 0x0E, multipoint.supportsLegacyInventory, frame.payload.first == 0x34,
           frame.payload != legacyPairingModeRequest.flatMap({ multipoint.legacyPairingModePayload($0) })
            || leAudioUnavailableReason(.pairedDevices) != nil {
            finishLegacyPairingMode(error: leAudioUnavailableReason(.pairedDevices))
            if let next = commandQueue.discardUnsentPending() { transmit(next) }
            return
        }
        if frame.type == 0x0C, let transition = connectionTransition,
           transition.phase == .queued, frame.payload == transition.requestPayload {
            let issue = protocolInformation?.generation != transition.generation
                || (transition.generation == .v1 && connectionMode != transition.originalMode)
                || (transition.generation == .v2 && audioFeatures.connectionModeInquiryType != transition.connectionModeInquiryType)
                ? String(localized: "The connection preference changed before the command could be sent.")
                : connectionModePrerequisiteIssue(transition.targetMode)
            if let issue {
                connectionModeError = issue
                fail(issue)
                return
            }
        }
        let identifier = UUID()
        let session = controlSession
        let playbackGeneration = playbackSourceGeneration
        transmissionID = identifier
        transmissionOrdinal += 1
        let ordinal = transmissionOrdinal
        let volumeRequest = frame.type == 0x0C && frame.payload.first == 0xA8 && playbackVolumeSetting(frame.payload) == .playbackVolume
            ? settingRequests[.playbackVolume] : nil
        let volumeSource = queuedVolumeSource
        let musicVolumeIsCurrent = queuedMusicVolumeIsCurrent
        let retryVolumeIsCurrent: (() -> Bool)? = frame.type == 0x0C && frame.payload.first == 0xA8 ? { [weak self] in
            guard let self, self.playbackSourceGeneration == playbackGeneration,
                  self.multipoint.selectedSource?.address == volumeSource else { return false }
            return volumeRequest == nil || musicVolumeIsCurrent?() != false
        } : nil
        let volumeIsCurrent: (() -> Bool)? = volumeRequest.map { requestID in
            { [weak self] in
                guard let self, self.controlSession == session, self.transmissionID == identifier,
                      self.playbackSourceGeneration == playbackGeneration,
                      self.settingRequests[.playbackVolume] == requestID else { return false }
                return self.queuedMusicVolumeIsCurrent?() != false
            }
        }
        let speakerSetting: Setting?
        let isBluetoothStandbyReply = frame.type == 0x0C && frame.payload.count == 4 && frame.payload.prefix(3) == [0x98, 0x06, 0x0A]
        if isBluetoothStandbyReply {
            speakerSetting = .bluetoothStandby
        } else if isLEAudioStandbyWrite {
            speakerSetting = .leAudioStandby
        } else if isVoiceContentsWrite {
            speakerSetting = .voiceContents
        } else if isTVSoundBoosterWrite {
            speakerSetting = .tvSoundBooster
        } else if isSoundFieldOptimizationWrite {
            speakerSetting = .soundFieldOptimization
        } else if let upmixWrite {
            speakerSetting = .upmix(upmixWrite)
        } else if isBackgroundMusicWrite {
            speakerSetting = .backgroundMusic
        } else if isListeningModeAssignmentWrite {
            speakerSetting = .listeningModeAssignments
        } else if isMicrophoneOperationWrite {
            speakerSetting = .microphoneOperation
        } else if isAdaptiveVolumeWrite || isAdaptiveVolumeCautionReply {
            speakerSetting = .adaptiveVolumeWithLimitation
        } else if frame.type == 0x0C, frame.payload.count >= 3, frame.payload[0] == 0x58, [0x32, 0x37].contains(frame.payload[1]) {
            speakerSetting = .turnKeyEQ
        } else if frame.type == 0x0C, frame.payload.prefix(3) == [0x98, 0, 0x93] {
            speakerSetting = .turnKeyEQ
        } else if frame.type == 0x0C, frame.payload.prefix(2) == [0x58, 0x40] {
            speakerSetting = .ultSoundEffectAssignment
        } else if frame.type == 0x0C, frame.payload.first == 0x58, frame.payload.count >= 2, (0x33...0x35).contains(frame.payload[1]) {
            speakerSetting = .customSoundEffect
        } else if frame.type == 0x0C, let standalone = standaloneEQSetting(for: frame.payload) {
            speakerSetting = standalone
        } else if frame.payload.count == 3, frame.payload[0] == 0x28,
                  let setting = powerQuerySetting([0x26, frame.payload[1]], type: frame.type),
                  [.powerSavingMode, .bluetoothStandby, .autoStandby].contains(setting) {
            speakerSetting = setting
        } else {
            speakerSetting = nil
        }
        let speakerIsCurrent: (() -> Bool)? = speakerSetting.map { setting in
            let requestID = settingRequests[setting]
            return { [weak self] in
                guard let self, self.controlSession == session, self.transmissionID == identifier,
                      self.settingRequests[setting] == requestID, self.systemControlContextIsAvailable else { return false }
                if isBluetoothStandbyReply {
                    return self.bluetoothStandbyChange?.replyPayload == frame.payload
                        && self.powerFeatures.bluetoothStandby?.setPayload(enabled: false) != nil
                }
                let expected: [UInt8]?
                switch setting {
                case .leAudioStandby: return self.leAudioStandbyWriteIsCurrent(frame.payload)
                case .voiceContents: return self.voiceContentsWriteIsCurrent(frame.payload)
                case .tvSoundBooster: return self.tvSoundBoosterWriteIsCurrent(frame.payload)
                case .soundFieldOptimization: return self.soundFieldOptimizationWriteIsCurrent(frame.payload)
                case .upmix(let variant): return self.upmixWriteIsCurrent(frame.payload, variant: variant)
                case .backgroundMusic: return self.backgroundMusicWriteIsCurrent(frame.payload)
                case .listeningModeAssignments: return self.listeningModeAssignmentWriteIsCurrent(frame.payload)
                case .microphoneOperation: return self.microphoneOperationWriteIsCurrent(frame.payload)
                case .adaptiveVolumeWithLimitation: return self.adaptiveVolumeWriteIsCurrent(frame)
                case .turnKeyEQ:
                    if frame.payload.first == 0x98 {
                        return self.pendingChanges[.turnKeyEQ] == [0x32] && self.turnKeyImportReply == frame.payload
                    }
                    return self.turnKeyWriteIsCurrent(frame.payload)
                case .ultSoundEffectAssignment: return self.ultAssignmentWriteIsCurrent(frame.payload)
                case .customSoundEffect: return self.customSoundEffectWriteIsCurrent(frame.payload)
                case .soundEffect, .customEQ: return self.standaloneEQWriteIsCurrent(frame.payload, setting: setting)
                case .powerSavingMode: expected = self.powerFeatures.powerSavingMode?.setPayload(enabled: frame.payload[2] == 0)
                case .bluetoothStandby: expected = self.powerFeatures.bluetoothStandby?.setPayload(enabled: frame.payload[2] == 0)
                default: expected = self.powerFeatures.autoStandby?.setPayload(enabled: frame.payload[2] == 0)
                }
                return expected == frame.payload
            }
        }
        let noiseSetting: Setting? = frame.type == 0x0C && frame.payload.first == 0x68
            ? frame.payload[1] == 0x30 ? .noiseToggle : noiseControl != nil ? .noiseControl : nil
            : frame.type == 0x0C && frame.payload.prefix(2) == [0x64, 0x40] ? .noiseTest : nil
        let noiseIsCurrent: (() -> Bool)? = noiseSetting.map { setting in
            let requestID = settingRequests[setting]
            return { [weak self] in
                guard let self, self.controlSession == session, self.transmissionID == identifier,
                      self.settingRequests[setting] == requestID, self.isReady,
                      self.pendingChanges[setting] == self.settingValue(frame.payload, setting: setting) else { return false }
                switch setting {
                case .noiseToggle:
                    return self.canSetNoiseToggleIgnoringPending && self.noiseToggle?.key == self.noiseToggleWriteKey
                        && self.noiseToggle?.setPayload(frame.payload[2]) == frame.payload
                case .noiseTest:
                    return self.noiseTest?.setPayload(start: frame.payload[2] == 0) == frame.payload
                        && (frame.payload[2] == 1 || self.noiseControl?.canSet == true)
                        && self.connectionTransition?.isFinished != false && self.sourceTransition?.isFinished != false
                        && self.multipointTransition?.isFinished != false && self.deviceActionTransition?.isFinished != false
                        && (self.settingTransmissionOrdinals[setting] != nil || self.noiseTest?.active == (frame.payload[2] == 1))
                default:
                    return self.noiseControlUnavailableReason == nil && self.noiseControl?.validatedState(frame.payload) != nil
                        && (self.noiseControl?.state == self.noiseControlWriteState
                            || (self.settingTransmissionOrdinals[setting] != nil
                                && self.noiseControl?.state?.payload.dropFirst() == frame.payload.dropFirst()))
                }
            }
        }
        let lightingIsCurrent: (() -> Bool)? = lightingSetting.map { setting in
            { [weak self] in
                guard let self, self.controlSession == session, self.transmissionID == identifier else { return false }
                return self.lightingWriteIsCurrent(frame, setting: setting)
            }
        }
        let partyLightingIsCurrent: (() -> Bool)? = isPartyLightingWrite ? { [weak self] in
            guard let self, self.controlSession == session, self.transmissionID == identifier else { return false }
            return self.partyLightingWriteIsCurrent(frame)
        } : nil
        let auracastIsCurrent: (() -> Bool)? = auracastSetting.map { setting in
            { [weak self] in
                guard let self, self.controlSession == session, self.transmissionID == identifier else { return false }
                return self.auracastWriteIsCurrent(frame.payload, setting: setting)
            }
        }
        let karaokeSampleIsCurrent: (() -> Bool)? = isKaraokeSample ? { [weak self] in
            guard let self, self.controlSession == session, self.transmissionID == identifier else { return false }
            return self.karaokeSampleIsCurrent(frame.payload)
        } : nil
        let sourceSelection = frame.type == 0x0E && frame.payload == sourceSelectionAuthorization?.payload
            ? sourceSelectionAuthorization : nil
        let sourceSelectionIsCurrent: (() -> Bool)? = sourceSelection.map { authorization in
            { [weak self] in
                guard let self, self.controlSession == session, self.transmissionID == identifier,
                      self.sourceTransition?.requestID == authorization.requestID,
                      frame.payload == self.sourceTransition?.expectedPayload else { return false }
                return authorization.isCurrent()
            }
        }
        let musicHandoverRequest = isMusicHandoverWrite ? settingRequests[.musicHandover] : nil
        let musicHandoverIsCurrent: (() -> Bool)? = isMusicHandoverWrite ? { [weak self] in
            guard let self, let musicHandoverRequest, self.controlSession == session, self.transmissionID == identifier,
                  self.settingRequests[.musicHandover] == musicHandoverRequest else { return false }
            return self.musicHandoverWriteContextIsAvailable
        } : nil
        let wearingPositionStart = frame.type == SonyWearingPosition.frameType && frame.payload == SonyWearingPosition.startPayload
        let wearingPositionIsCurrent: (() -> Bool)? = wearingPositionStart ? { [weak self] in
            guard let self, self.controlSession == session, self.transmissionID == identifier else { return false }
            return self.checkingWearingPosition && self.hasCurrentTable2Capabilities && self.wearingPosition.available == true
        } : nil
        let accepted = write(frame, isCurrent: volumeIsCurrent ?? speakerIsCurrent ?? noiseIsCurrent ?? lightingIsCurrent ?? partyLightingIsCurrent
            ?? auracastIsCurrent ?? karaokeSampleIsCurrent ?? sourceSelectionIsCurrent ?? musicHandoverIsCurrent ?? wearingPositionIsCurrent, onCancelled: { [weak self] in
            guard let self, self.controlSession == session, self.transmissionID == identifier else { return }
            self.transmissionID = nil
            if wearingPositionStart {
                self.finishWearingPositionCheck()
                if let next = self.commandQueue.discardUnsentPending() { self.transmit(next) }
            } else if let noiseSetting {
                self.discardUnsentSetting(noiseSetting, error: String(localized: "Noise controls changed before the command could be sent."))
                if noiseSetting == .noiseTest { self.noiseTestCompletion = nil }
            } else if let speakerSetting {
                if isBluetoothStandbyReply { self.unconfirmedChanges[speakerSetting] = self.pendingChanges[speakerSetting] }
                let error = switch speakerSetting {
                case .leAudioStandby: String(localized: "LE Audio preference became unavailable before the command could be sent.")
                case .voiceContents: String(localized: "Sound effects became unavailable before the change could be sent.")
                case .ultSoundEffectAssignment, .customSoundEffect, .soundEffect, .customEQ:
                    String(localized: "Sound effects became unavailable before the change could be sent.")
                case .tvSoundBooster: String(localized: "TV Sound Booster became unavailable before the change could be sent.")
                case .soundFieldOptimization: String(localized: "Sound Field Optimization became unavailable before the change could be sent.")
                case .upmix: String(localized: "Upmix became unavailable before the change could be sent.")
                case .backgroundMusic: String(localized: "Background Music settings changed before the command could be sent.")
                case .listeningModeAssignments: String(localized: "Listening mode assignments changed before the command could be sent.")
                case .microphoneOperation: String(localized: "Microphone settings changed before the command could be sent.")
                case .adaptiveVolumeWithLimitation: String(localized: "Adaptive Volume Control became unavailable before the change could be sent.")
                default: String(localized: "Power settings became unavailable before the change could be sent.")
                }
                self.discardUnsentSetting(speakerSetting, error: error)
                if isBluetoothStandbyReply { self.send([0x26, 0x0D]) }
            } else if let lightingSetting {
                self.discardLightingWrite(frame, setting: lightingSetting)
            } else if isPartyLightingWrite {
                self.discardPartyLightingWrite(frame)
            } else if let auracastSetting {
                self.discardUnsentSetting(auracastSetting, error: String(localized: "Auracast became unavailable before the command could be sent."))
            } else if isKaraokeSample {
                if let next = self.commandQueue.discardUnsentPending() { self.transmit(next) }
            } else if isMusicHandoverWrite {
                self.discardUnsentSetting(.musicHandover, error: String(localized: "Playback switching became unavailable before the change could be sent."))
            } else if let sourceSelection {
                if self.sourceSelectionAuthorization?.requestID == sourceSelection.requestID { self.sourceSelectionAuthorization = nil }
                if self.sourceTransition?.requestID == sourceSelection.requestID {
                    self.sourceTransition?.cancelUnsentSelection()
                    self.advanceSourceTransition()
                }
                if let next = self.commandQueue.discardUnsentPending() { self.transmit(next) }
            } else {
                self.discardQueuedMusicVolume()
            }
        }, completion: { [weak self] in
            guard let self, self.controlSession == session, self.transmissionID == identifier else { return }
            self.transmittedFrame = frame
            self.completedTransmissionOrdinal = ordinal
            if frame.type == 0x0C, frame.payload.starts(with: [0x18, 0x05]) {
                self.connectionTimeAcknowledgment = (ordinal, .now() + 2)
            }
            if self.recordsDiagnosticCommands { self.recordDiagnosticCommand("TX", frame: frame) }
            if Self.tracesControlFrames { Self.traceFrame("TX", frame) }
            self.beginDiscoveryRead(frame.payload, type: frame.type)
            if wearingPositionStart { self.beginWearingPositionCheck() }
            if frame.type == 0x0E, (self.microphoneOperation.queryPayloads + self.adaptiveVolumeWithLimitation.queryPayloads + self.auracast.queryPayloads + self.leAudioCapabilities.queryPayloads).contains(frame.payload) {
                self.beginSystemRead(frame.payload, type: frame.type)
            }
            if isAdaptiveVolumeWrite || isAdaptiveVolumeCautionReply {
                let key: [UInt8] = [0x0E] + SonyAdaptiveVolumeWithLimitation.parameterQuery
                if self.systemReads[key]?.transmitted == true { self.systemReads[key]?.isObsolete = true }
            }
            if isMicrophoneOperationWrite, self.systemReads[[0x0E] + SonyMicrophoneOperation.parameterQuery]?.transmitted == true {
                self.systemReads[[0x0E] + SonyMicrophoneOperation.parameterQuery]?.isObsolete = true
            }
            if auracastSetting == .auracastReception {
                let key = [SonyAuracast.frameType] + SonyAuracast.receptionQuery
                if self.systemReads[key]?.transmitted == true { self.systemReads[key]?.isObsolete = true }
            }
            if isMusicHandoverWrite {
                self.musicHandoverReadOrdinal = nil
            } else if frame.type == 0x0E, frame.payload == SonyMultipoint.musicHandoverQuery {
                self.musicHandoverReadOrdinal = ordinal
            }
            if frame.type == SonySpeakerLighting.frameType {
                self.beginLightingRead(frame.payload)
                if isPartyLightingWrite {
                    if frame.payload[2] == 0 { self.partyLightingDrag?.started = true }
                    else if frame.payload[2] == 1 { self.clearPartyLightingDrag() }
                }
                if self.isLightingColorPreview(frame) {
                    self.lightingColorPreviewWasSent = true
                } else if let parameter = SonySpeakerLighting.Parameter.setting(frame.payload) {
                    if parameter == .customColor { self.lightingColorPreviewWasSent = false }
                    if self.lightingReads[parameter.query]?.transmitted == true {
                        self.lightingReads[parameter.query]?.isObsolete = true
                    }
                } else if case .speakerKaraoke(let setting) = lightingSetting, let query = self.karaoke.query(setting),
                          self.lightingReads[query]?.transmitted == true {
                    self.lightingReads[query]?.isObsolete = true
                } else if lightingSetting == .speakerDJ, let query = self.djControl.parameterQuery,
                          self.lightingReads[query]?.transmitted == true {
                    self.lightingReads[query]?.isObsolete = true
                }
            }
            if frame.type == 0x0C {
                if self.legacyCapabilityReads?.currentQuery == frame.payload {
                    self.legacyCapabilityReads?.transmissionOrdinal = ordinal
                }
                self.beginInitialFeatureRead(frame.payload)
                if self.noiseControlReadSequence?.currentQuery == frame.payload {
                    self.noiseControlReadSequence?.transmissionOrdinal = self.completedTransmissionOrdinal
                }
            }
            if frame.type == 0x0C, frame.payload == [0x10, 0x04] {
                self.bluetoothLEIdentityReadOrdinal = self.completedTransmissionOrdinal
            }
            if frame.type == 0x0C, frame.payload == [0x06, 0x00],
               self.protocolInformation?.generation == .v2, self.stage == .supportFunctions {
                self.supportFunctionsReadOrdinal = self.completedTransmissionOrdinal
            }
            if frame.type == 0x0C, self.firmwareUpdateQueries[frame.payload] == 0 {
                self.firmwareUpdateQueries[frame.payload] = self.completedTransmissionOrdinal
            }
            if frame.type == 0x0E {
                self.beginVoiceGuidanceRead(frame.payload)
                if frame.payload.count >= 2, frame.payload[0] == 0x48,
                   let query = self.voiceGuidance.parameterQuery(for: frame.payload[1]) {
                    if self.voiceGuidanceReads[query]?.transmitted == true { self.voiceGuidanceReads[query]?.isObsolete = true }
                }
            }
            self.beginPowerRead(frame.payload, type: frame.type)
            if frame.payload.count >= 2, frame.payload[0] == 0x28 {
                let key: [UInt8] = [frame.type, 0x26, frame.payload[1]]
                if self.powerReads[key]?.transmitted == true { self.powerReads[key]?.isObsolete = true }
            }
            if frame.type == 0x0C {
                self.beginBatteryRead(frame.payload)
                self.beginSystemRead(frame.payload)
                if frame.payload == SonyAudioFeatures.codecQueryPayload { self.beginCodecRead() }
                if frame.payload.count >= 2, [0x28, 0x48, 0x58, 0x64, 0x68, 0x88, 0xD8, 0xE8, 0xF8, 0xFC].contains(frame.payload[0]) {
                    let query: [UInt8] = [frame.payload[0] - 2, frame.payload[1]]
                    if self.systemReadSetting(query) != nil, self.systemReads[query]?.transmitted == true {
                        self.systemReads[query]?.isObsolete = true
                    }
                }
            }
            if frame.type == 0x0C, frame.payload == [0x64, 0x40, 0] { self.noiseTestMayBeActive = true }
            if frame.type == 0x0C, self.noiseMetadataReads[frame.payload] == 0 {
                self.noiseMetadataReads[frame.payload] = self.completedTransmissionOrdinal
                if frame.payload.first == 0x62 { self.noiseAvailabilityReadObsolete = false }
            }
            if frame.type == 0x0C, self.noiseControl != nil || self.legacyControls != nil, frame.payload.first == 0x68,
               self.noiseControlRead?.asmType == frame.payload[1] {
                self.noiseControlRead?.isObsolete = true
            }
            if self.protocolInformation?.generation == .v1, self.queuedLegacyReads.remove(frame.payload) != nil {
                self.legacyReads[frame.payload] = self.completedTransmissionOrdinal
                if frame.payload == [0x04, 0x02] || self.legacyControls?.batteryQueries.contains(frame.payload) == true
                    || self.legacyIndicators.queryPayloads.contains(frame.payload)
                    || (self.equalizer.queryPayloads.contains(frame.payload) && frame.payload != self.equalizer.parameterQueryPayload) {
                    self.beginLegacyOptionalReadTimeout(frame.payload)
                }
                if let kind = self.legacySoundEffectQueryKind(frame.payload) {
                    self.beginLegacySoundEffectRead(frame.payload, kind: kind)
                }
                if frame.payload == [0x62, 0x02] { self.noiseAvailabilityReadObsolete = false }
                if frame.payload == [0xE2, 0x02] { self.legacyDSEEAvailabilityReadObsolete = false }
                if frame.payload == [0xE6, 0x02] {
                    self.legacyDSEERead = LegacySettingRead(
                        transmissionOrdinal: self.completedTransmissionOrdinal, requestID: self.settingTimeouts[.dsee] != nil ? self.settingRequests[.dsee] : nil,
                        resolvesUnconfirmed: self.unconfirmedChanges[.dsee] != nil)
                }
                if frame.payload.count == 2, [0xE0, 0xE2, 0xE6].contains(frame.payload[0]), frame.payload[1] == 0x02 {
                    self.beginLegacyDSEEReadTimeout(frame.payload)
                }
            }
            if self.protocolInformation?.generation == .v1, frame.type == 0x0C, frame.payload.prefix(2) == [0xE8, 0x02] {
                self.legacyDSEERead?.isObsolete = true
            }
            if self.protocolInformation?.generation == .v1, frame.type == 0x0C,
               frame.payload.count == 3, frame.payload[0] == 0x48 {
                self.legacySoundEffectReads[[0x46, frame.payload[1]]]?.isObsolete = true
            }
            if frame.type == 0x0C {
                self.earTipFitTransition?.transmitted(frame.payload, session: session, transmissionOrdinal: self.completedTransmissionOrdinal)
                self.headGesturePracticeTransition?.transmitted(frame.payload, session: session, transmissionOrdinal: self.completedTransmissionOrdinal)
                if frame.payload.count >= 2,
                   (self.earTipFitTransition != nil && [0x06, 0x07].contains(frame.payload[1]))
                    || (self.headGesturePracticeTransition != nil && frame.payload[1] == 0x10) {
                    let bytes = frame.payload.map { String(format: "%02X", $0) }.joined(separator: " ")
                    Self.logger.notice("Headphone test TX; session=\(session) sequence=\(frame.sequence) payload=\(bytes, privacy: .private)")
                }
            }
            if frame.type == 0x0C, frame.payload[0] == 0xA8, let query = self.playback.queryPayload(for: frame.payload) {
                self.playbackReads[query]?.isObsolete = true
            }
            if frame.type == 0x0C, self.legacyCapabilityReads?.currentQuery != frame.payload,
               self.playback.queryPayloads.contains(frame.payload) {
                let query = frame.payload
                self.playbackReadSequence?.transmitted(query)
                let setting = self.playbackVolumeSetting(query)
                let read = PlaybackRead(transmissionOrdinal: self.completedTransmissionOrdinal, sourceGeneration: playbackGeneration,
                    requestID: setting.flatMap { self.settingTimeouts[$0] != nil ? self.settingRequests[$0] : nil },
                    resolvesUnconfirmed: setting.map { self.unconfirmedChanges[$0] != nil } ?? false)
                self.queuedPlaybackQueries.remove(query)
                self.playbackReads[query] = read
                let timeout = DispatchWorkItem { [weak self] in
                    Task { @MainActor in
                        guard let self, self.controlSession == session, self.playbackReads[query]?.id == read.id else { return }
                        self.playbackReads[query]?.timedOut = true
                        self.playbackFreshQueries.remove(query)
                        self.playbackReadTimeouts[query] = nil
                        if !self.playback.legacyMetadataQueryPayloads.contains(query) {
                            self.playbackReadError = String(localized: "Playback information was not received. Reconnect the headphones to try again.")
                        }
                        if self.playbackReadSequence?.currentQuery == query {
                            if self.playback.legacyMetadataQueryPayloads.contains(query) {
                                self.playbackReadSequence?.discardCurrentQuery()
                                self.advancePlaybackReadSequence()
                            } else {
                                self.finishPlaybackReadSequence()
                            }
                        }
                        self.verifyConnectionPreferenceIfNeeded()
                    }
                }
                self.playbackReadTimeouts[query] = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
            }
            if self.connectionTransition?.isFinished == false {
                let payload = frame.payload.map { String(format: "%02X", $0) }.joined(separator: " ")
                Self.logger.notice("Connection change TX; type=\(frame.type, format: .hex) sequence=\(frame.sequence) session=\(session) payload=\(payload, privacy: .private)")
            }
            self.scheduleAcknowledgmentTimeout(frame, identifier: identifier, session: session, allowRetry: true,
                                               volumeIsCurrent: retryVolumeIsCurrent ?? noiseIsCurrent)
            if frame.type == 0x0C, frame.payload.count == 4, frame.payload.prefix(2) == [0x98, 0x00],
               frame.payload[2] == 0x91 || frame.payload[2] == 0x95 {
                self.usbProtection.didSendAcknowledgement(frame.payload)
            }
            if frame.type == 0x0E, frame.payload == self.soundPressure.levelQueryPayload { self.beginSoundPressureRead() }
            if frame.type == 0x0E, let read = self.exposureRead,
               frame.payload == (read.current ? self.soundPressure.exposureQueryPayload : self.soundPressure.historyPayload(start: true)) {
                self.beginExposureRead()
            }
            if frame.type == 0x0E, frame.payload == SonyWearingStatus.queryPayload { self.beginWearingStatusRead() }
            if frame.type == 0x0C, frame.payload.count == 2, frame.payload[0] == 0x66,
               self.standaloneNoiseControl(frame.payload[1]) == nil, frame.payload[1] != 0x30 {
                self.queuedNoiseControlRead = false
                if self.noiseControlRead?.timedOut != true {
                    self.noiseControlRead = NoiseControlRead(transmissionOrdinal: self.completedTransmissionOrdinal, asmType: frame.payload[1],
                        requestID: self.settingTimeouts[.noiseControl] != nil ? self.settingRequests[.noiseControl] : nil,
                        resolvesUnconfirmed: self.unconfirmedChanges[.noiseControl] != nil)
                }
            }
            if frame.type == 0x0C, self.noiseControl != nil || self.legacyControls != nil, frame.payload.count == 2,
               [0x60, 0x62, 0x66].contains(frame.payload[0]), frame.payload[1] == self.asmType,
               self.noiseControlRead?.timedOut != true {
                self.beginNoiseReadTimeout(frame.payload)
            }
            if frame.type == 0x0C {
                self.legacyOptimizerTransition?.transmitted(frame.payload, session: self.controlSession, transmissionOrdinal: self.completedTransmissionOrdinal)
                self.advanceLegacyOptimizer()
            }
            if speakerSetting == .ultSoundEffectAssignment {
                let query = SonyULTSoundEffectAssignment.parameterQuery
                if self.systemReads[query]?.transmitted == true { self.systemReads[query]?.isObsolete = true }
            }
            if speakerSetting == .customSoundEffect {
                let query = SonyCustomSoundEffect.parameterQuery
                if self.systemReads[query]?.transmitted == true { self.systemReads[query]?.isObsolete = true }
            }
            if speakerSetting == .soundEffect || speakerSetting == .customEQ {
                let query = speakerSetting == .soundEffect ? SonySoundEffect.parameterQuery : SonyCustomEQ.parameterQuery
                if self.systemReads[query]?.transmitted == true { self.systemReads[query]?.isObsolete = true }
            }
            self.beginSettingConfirmation(frame)
            if frame.type == 0x0C, frame.payload == self.equalizer.parameterQueryPayload { self.beginEqualizerRead() }
            self.beginConnectionConfirmation(frame)
            self.beginSourceConfirmation(frame)
            if let sourceSelection, self.sourceSelectionAuthorization?.requestID == sourceSelection.requestID {
                self.sourceSelectionAuthorization = nil
            }
            self.beginDeviceActionConfirmation(frame)
            self.beginLegacyPeripheralConfirmation(frame)
            self.beginMultipointConfirmation(frame)
            #if DEBUG
            if self.isSimulated, self.simulatesSettingReplies {
                if wearingPositionStart {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self, self.controlSession == session else { return }
                        self.dispatch([0xF9, 8, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0] + Array(repeating: 0, count: 12),
                                      type: SonyWearingPosition.frameType)
                    }
                }
                if frame.type == 0x0C, frame.payload.count == 2, let noise = self.noiseControl,
                   frame.payload[1] == noise.inquiryType {
                    switch frame.payload[0] {
                    case 0x60:
                        if let capabilities = noise.capabilities {
                            let modes = capabilities.keys.sorted()
                            let records = modes.flatMap { mode -> [UInt8] in
                                if [0x11, 0x12, 0x21].contains(noise.inquiryType) { return [mode] }
                                let value = capabilities[mode]!
                                return [mode, UInt8(value.minimum), UInt8(value.maximum), UInt8(value.step)]
                            }
                            self.dispatch([0x61, noise.inquiryType] + (noise.inquiryType == 1 ? [] : [UInt8(modes.count)] + records), type: 0x0C)
                        }
                    case 0x62:
                        if let available = noise.available { self.dispatch([0x63, noise.inquiryType, available ? 0 : 1], type: 0x0C) }
                    case 0x66:
                        if let state = noise.state { self.dispatch(state.payload, type: 0x0C) }
                    default: break
                    }
                }
                if frame.type == 0x0C, frame.payload.count == 2, frame.payload[1] == 0x30, let toggle = self.noiseToggle {
                    switch frame.payload[0] {
                    case 0x60:
                        if let key = toggle.key { self.dispatch([0x61, 0x30, key], type: 0x0C) }
                    case 0x62:
                        if let available = toggle.available { self.dispatch([0x63, 0x30, available ? 0 : 1], type: 0x0C) }
                    case 0x66:
                        if let selected = toggle.selected { self.dispatch([0x67, 0x30, selected], type: 0x0C) }
                    default: break
                    }
                }
                if frame.type == 0x0C, frame.payload == self.noiseTest?.queryPayload, let active = self.noiseTest?.active {
                    self.dispatch([0x63, 0x40, active ? 0 : 1], type: 0x0C)
                }
                if frame.type == 0x0E, self.voiceGuidanceReads[frame.payload]?.transmitted == true {
                    let inquiry = frame.payload[1]
                    switch frame.payload[0] {
                    case 0x40:
                        if let languages = self.voiceGuidance.supportedLanguages {
                            let supported: UInt8 = self.voiceGuidance.supportsOnOffSwitch.map { $0 ? 1 : 0 } ?? 0xFF
                            if self.voiceGuidance.generation == .v1 {
                                self.dispatch([0x41, inquiry, supported, 1, UInt8(languages.count)] + languages, type: frame.type)
                            } else if inquiry == 0 {
                                self.dispatch([0x41, inquiry, 0, 0, 0, 0, supported], type: frame.type)
                            } else if inquiry == 1 {
                                self.dispatch([0x41, inquiry, 0, 0, 0, 0, supported, UInt8(languages.count)] + languages, type: frame.type)
                            } else {
                                self.dispatch([0x41, inquiry, supported, UInt8(languages.count)] + languages, type: frame.type)
                            }
                        }
                    case 0x42:
                        let value = frame.payload == [0x42, 2, 1] ? self.voiceGuidance.languageAvailable : self.voiceGuidance.availability(for: inquiry)
                        let availability = value.map { $0 ? UInt8(0) : 1 } ?? 0xFF
                        self.dispatch([0x43] + frame.payload.dropFirst() + [availability], type: frame.type)
                    case 0x46:
                        guard let setting = self.voiceGuidanceSetting(for: inquiry) else { break }
                        let current = self.voiceGuidance.parameter(for: inquiry)
                        let requested = self.voiceGuidanceReads[frame.payload]?.requestID == self.settingRequests[setting]
                            ? self.pendingChanges[setting] : nil
                        let value = requested?.first ?? current ?? (setting == .voiceGuidanceVolume ? 3 : 0xFF)
                        if self.voiceGuidance.generation == .v1 {
                            self.dispatch([0x47, inquiry, 1, value <= 1 ? 1 - value : value], type: frame.type)
                        } else {
                            let language: [UInt8] = (1...2).contains(inquiry) ? [requested?.dropFirst().first ?? self.voiceGuidance.currentLanguage ?? 0xFF] : []
                            self.dispatch([0x47, inquiry, value] + language, type: frame.type)
                        }
                    default: break
                    }
                }
                if frame.type == 0x0C, self.batteryReads[frame.payload]?.transmitted == true {
                    let readings: [BatteryReading?]
                    switch frame.payload[1] {
                    case 0x00, 0x08: readings = [self.batteries.single]
                    case 0x01, 0x09: readings = [self.batteries.left, self.batteries.right]
                    default: readings = [self.batteries.caseBattery]
                    }
                    let values: [UInt8] = readings.flatMap { [$0.map { UInt8($0.level) } ?? 0xFF, $0.map { $0.isCharging ? 1 : 0 } ?? 0xFF] }
                    let threshold: [UInt8] = [0x08, 0x09, 0x0A].contains(frame.payload[1])
                        ? readings.map { $0?.lowBatteryThreshold ?? 0xFF } : []
                    self.dispatch([0x23, frame.payload[1]] + values + threshold, type: 0x0C)
                }
                if frame.payload.count == 2, let state = self.powerFeatures.batteryCare,
                   frame.type == state.frameType, frame.payload[1] == state.inquiryType {
                    switch frame.payload[0] {
                    case 0x20:
                        if let threshold = state.threshold { self.dispatch([0x21, state.inquiryType, threshold], type: frame.type) }
                    case 0x22:
                        let notice: [UInt8] = state.includesThreshold ? [state.noticeNecessary.map { $0 ? 0 : 1 } ?? 0xFF] : []
                        self.dispatch([0x23, state.inquiryType, state.available.map { $0 ? 0 : 1 } ?? 0xFF] + notice, type: frame.type)
                    case 0x26:
                        self.dispatch([0x27, state.inquiryType, state.enabled.map { $0 ? 0 : 1 } ?? 0xFF], type: frame.type)
                    default: break
                    }
                }
                if frame.type == 0x0C, frame.payload.count == 2,
                   let state = [UInt8(0x06): self.powerFeatures.powerSavingMode, 0x0D: self.powerFeatures.bluetoothStandby,
                                0x0E: self.powerFeatures.stamina, 0x0F: self.powerFeatures.touchPanelBacklight][frame.payload[1]] ?? nil {
                    if frame.payload[0] == 0x22 {
                        self.dispatch([0x23, state.inquiryType, state.available.map { $0 ? 0 : 1 } ?? 0xFF], type: frame.type)
                    } else if frame.payload[0] == 0x26 {
                        self.dispatch([0x27, state.inquiryType, state.enabled.map { $0 ? 0 : 1 } ?? 0xFF], type: frame.type)
                    }
                }
                if frame.type == 0x0E, frame.payload.count == 2, frame.payload[1] == 0,
                   let state = self.powerFeatures.autoStandby {
                    switch frame.payload[0] {
                    case 0x20:
                        if let candidate = state.candidate { self.dispatch([0x21, 0, candidate], type: frame.type) }
                    case 0x22:
                        self.dispatch([0x23, 0, state.available.map { $0 ? 0 : 1 } ?? 0xFF], type: frame.type)
                    case 0x26:
                        self.dispatch([0x27, 0, state.enabled.map { $0 ? 0 : 1 } ?? 0xFF], type: frame.type)
                    default: break
                    }
                }
                if frame.type == 0x0C, frame.payload.count == 2, frame.payload[1] == 0x0B,
                   let state = self.powerFeatures.autoPowerSave {
                    if frame.payload[0] == 0x20, let threshold = state.threshold {
                        self.dispatch([0x21, 0x0B, threshold, UInt8(state.affectedFunctions.count)] + state.affectedFunctions
                            + [UInt8(state.affectedFunctions2.count)] + state.affectedFunctions2, type: frame.type)
                    } else if frame.payload[0] == 0x26 {
                        self.dispatch([0x27, 0x0B, state.enabled.map { $0 ? 0 : 1 } ?? 0xFF,
                            state.effectActive.map { $0 ? 0 : 1 } ?? 0xFF], type: frame.type)
                    }
                }
                if frame.type == 0x0C {
                    if self.protocolInformation?.generation == .v1, frame.payload.count == 2, frame.payload[1] == 1,
                       let quality = self.legacyControls?.connectionQuality, quality.isSupported {
                        switch frame.payload[0] {
                        case 0xE0:
                            if let type = quality.settingType { self.dispatch([0xE1, 1, type], type: 0x0C) }
                        case 0xE2:
                            self.dispatch([0xE3, 1, quality.available.map { $0 ? 0 : 1 } ?? 0xFF], type: 0x0C)
                        case 0xE6:
                            if let type = quality.parameterSettingType, let mode = self.simulatedMode.sonyValue {
                                self.dispatch([0xE7, 1, type, mode], type: 0x0C)
                            }
                        default: break
                        }
                    }
                    if self.protocolInformation?.generation == .v2, frame.payload.count == 2, frame.payload[1] == 0x04,
                       let state = self.systemFeatures.voiceAssistant {
                        switch frame.payload[0] {
                        case 0xF0:
                            if let keyType = state.keyType, let options = state.options {
                                self.dispatch([0xF1, 0x04, keyType, UInt8(options.count)] + options.map(\.rawValue), type: 0x0C)
                            }
                        case 0xF2:
                            self.dispatch([0xF3, 0x04, state.available.map { $0 ? 0 : 1 } ?? 0xFF], type: 0x0C)
                        case 0xF6:
                            if let current = state.current { self.dispatch([0xF7, 0x04, current.rawValue], type: 0x0C) }
                        default: break
                        }
                    }
                    if frame.payload.count == 2, let state = self.automaticPowerOff, frame.payload[1] == state.inquiryType {
                        let base: UInt8 = state.generation == .v1 ? 0xF0 : 0x20
                        switch frame.payload[0] {
                        case base:
                            if let options = state.options {
                                self.dispatch([base + 1, state.inquiryType, UInt8(options.count)] + options.map(\.rawValue), type: 0x0C)
                            }
                        case base + 2:
                            self.dispatch([base + 3, state.inquiryType, state.available.map { $0 ? 0 : 1 } ?? 0xFF], type: 0x0C)
                        case base + 6:
                            if let current = state.current, let last = state.last {
                                let type: [UInt8] = state.generation == .v1 ? [state.parameterType ?? 0xFF] : []
                                self.dispatch([base + 7, state.inquiryType] + type + [current.rawValue, last.rawValue], type: 0x0C)
                            }
                        default: break
                        }
                    }
                    if self.protocolInformation?.generation == .v1, frame.payload.count == 2, frame.payload[1] == 0x03,
                       let wearing = self.legacyControls?.wearingControl, wearing.isSupported {
                        switch frame.payload[0] {
                        case 0xF0:
                            if let type = wearing.settingType { self.dispatch([0xF1, 0x03, type], type: 0x0C) }
                        case 0xF2:
                            if let status = wearing.status { self.dispatch([0xF3, 0x03, status], type: 0x0C) }
                        case 0xF6:
                            if let type = wearing.parameterSettingType, let value = wearing.value {
                                self.dispatch([0xF7, 0x03, type, value], type: 0x0C)
                            }
                        default: break
                        }
                    }
                    if frame.payload.count == 2, frame.payload[1] == self.touchAssignments.inquiryType {
                        let command = frame.payload[0]
                        if command == 0xF2, let statuses = self.touchAssignments.statuses {
                            self.dispatch([0xF3, frame.payload[1], UInt8(statuses.count)] + statuses, type: 0x0C)
                        } else if command == 0xF6, let selected = self.touchAssignments.selectedPresets {
                            self.dispatch([0xF7, frame.payload[1], UInt8(selected.count)] + selected, type: 0x0C)
                        } else if command == 0xFA, let custom = self.touchAssignments.customizedActions {
                            let records = custom.flatMap { record in
                                [record.preset, UInt8(record.actions.count)] + record.actions.flatMap { [$0.action, $0.function] }
                            }
                            self.dispatch([0xFB, frame.payload[1], UInt8(custom.count)] + records, type: 0x0C)
                        }
                    }
                    if self.protocolInformation?.generation == .v2, frame.payload.count == 2, let feature = SonySystemFeature(rawValue: frame.payload[1]),
                       let state = self.systemFeatures[feature] {
                        let suffix: [UInt8] = feature == .speakToChat ? [1] : []
                        if frame.payload[0] == 0xF2 {
                            let status: UInt8 = state.isVisible == false ? 2 : state.available.map { $0 ? 0 : 1 } ?? 0xFF
                            self.dispatch([0xF3, feature.rawValue, status] + suffix, type: 0x0C)
                        } else if frame.payload[0] == 0xF6 {
                            self.dispatch([0xF7, feature.rawValue, state.enabled.map { $0 ? 0 : 1 } ?? 0xFF] + suffix, type: 0x0C)
                        } else if frame.payload[0] == 0xFA, feature == .speakToChat,
                                  let options = self.systemFeatures.speakToChatOptions,
                                  let sensitivity = options.sensitivity, let delay = options.delay {
                            self.dispatch([0xFB, 0x0C, sensitivity.rawValue, delay.rawValue], type: 0x0C)
                        }
                    }
                    if frame.payload.count == 2, frame.payload[1] == self.systemFeatures.sidetoneSlot,
                       let state = self.systemFeatures.sidetone {
                        if frame.payload[0] == 0xD2 {
                            self.dispatch([0xD3, frame.payload[1], state.available.map { $0 ? 0 : 1 } ?? 0xFF], type: 0x0C)
                        } else if frame.payload[0] == 0xD6 {
                            self.dispatch([0xD7, frame.payload[1], 0, state.enabled.map { $0 ? 0 : 1 } ?? 0xFF], type: 0x0C)
                        }
                    }
                    if let inquiry = self.legacyOptimizerTransition?.inquiry {
                        let type = inquiry.type
                        switch frame.payload {
                        case inquiry.capabilityQuery:
                            let fields: [UInt8] = inquiry.generation == .v1 ? [5, 1, 3, 1, 4] : type == 0 ? [5, 3, 4] : [5, 3]
                            self.dispatch([0x81, type] + fields, type: 0x0C)
                        case inquiry.statusQuery:
                            let phase: UInt8 = self.legacyOptimizerTransition?.phase == .starting || self.legacyOptimizerTransition?.phase == .running ? 1 : 0
                            self.dispatch([0x83, type, 0, phase], type: 0x0C)
                        case inquiry.measurementsQuery:
                            let fields: [UInt8] = inquiry.generation == .v1 ? [1, 1, 1, 10] : type == 0 ? [1, 10] : [type == 1 ? 1 : 10]
                            self.dispatch([0x87, type] + fields, type: 0x0C)
                        case inquiry.startPayload:
                            self.dispatch([0x85, type, 0, 1], type: 0x0C)
                            self.simulateLegacyOptimizerResult()
                        case inquiry.cancelPayload: self.dispatch([0x85, type, 0, 0], type: 0x0C)
                        default: break
                        }
                    }
                    switch frame.payload {
                    case SonyHeadGesturePractice.queryPayload: self.dispatch([0xF3, 0x10, 0], type: 0x0C)
                    case SonyHeadGesturePractice.enterPayload:
                        self.dispatch([0xF5, 0x10, 0, 0], type: 0x0C)
                        self.simulateHeadGesturePracticeEvents()
                    case SonyHeadGesturePractice.exitPayload: self.dispatch([0xF5, 0x10, 1, 0], type: 0x0C)
                    case [0xF0, 0x06] where self.protocolInformation?.generation == .v2: self.dispatch([0xF1, 0x06, 5, 1, 1, 4, 0, 1, 2, 3], type: 0x0C)
                    case [0xF2, 0x06] where self.protocolInformation?.generation == .v2: self.dispatch([0xF3, 0x06, 0, 0, 1, 0], type: 0x0C)
                    case [0xF6, 0x06] where self.protocolInformation?.generation == .v2: self.dispatch([0xF7, 0x06, 0, 0, 1, 0, 1, 0xFF], type: 0x0C)
                    case [0xF2, 0x07]: self.dispatch([0xF3, 0x07, 0], type: 0x0C)
                    case [0xF6, 0x07]: self.dispatch([0xF7, 0x07, 1], type: 0x0C)
                    case self.playback.capabilityQueryPayload:
                        self.dispatch(self.playback.generation == .v1 ? [0xA1, 1, 31, 1, 0]
                            : [0xA1, self.playback.playbackInquiryType, 31] + (self.playback.supportsCallVolume ? [16] : []), type: 0x0C)
                    case self.playback.statusQueryPayload:
                        self.dispatch([0xA3, self.playback.playbackInquiryType, 0, self.playback.state?.rawValue ?? 2]
                            + (self.playback.supportsCallVolume ? [self.playback.musicCallStatus ?? 0] : [])
                            + (self.playback.playbackInquiryType == 1 ? [] : [0]), type: 0x0C)
                    case self.playback.musicVolumeQueryPayload:
                        self.dispatch([0xA7] + self.playback.musicVolumeQueryPayload.dropFirst() + [UInt8(self.playback.volume ?? 12)]
                            + (self.playback.supportsMute ? [self.playback.musicMuted == true ? 0 : 1] : []), type: 0x0C)
                    case let query where query == self.playback.callVolumeQueryPayload:
                        self.dispatch([0xA7] + query.dropFirst() + [UInt8(self.playback.callVolume ?? 7)]
                            + (self.playback.supportsMute ? [self.playback.callMuted == true ? 0 : 1] : []), type: 0x0C)
                    case [0xA6, self.playback.playbackInquiryType]:
                        self.dispatch([0xA7, self.playback.playbackInquiryType, 1, 0, 1, 0, 1, 0, 1, 0], type: 0x0C)
                    default: break
                    }
                }
                if self.protocolInformation?.generation == .v2, frame.type == 0x0C, frame.payload.count == 4, frame.payload.prefix(2) == [0xF4, 0x06] {
                    self.dispatch([0xF5, 0x06, 0, frame.payload[2], 1, 0], type: 0x0C)
                }
                if self.protocolInformation?.generation == .v2, frame.type == 0x0C, frame.payload.count == 6, frame.payload.prefix(2) == [0xF8, 0x06] {
                    self.dispatch([0xF9, 0x06, frame.payload[2] == 0 ? 1 : 0, 0, 1, 0, frame.payload[4], 0xFF], type: 0x0C)
                    if frame.payload[2] == 0 { self.simulateEarTipFitResult() }
                }
                if frame.type == 0x0E, frame.payload == self.soundPressure.levelQueryPayload {
                    self.dispatch([0x5B, frame.payload[1], 80, 0xFF], type: 0x0E)
                }
                self.receive(SonyFrameCodec.encode(type: 0x01, sequence: 1 - frame.sequence, payload: []))
            }
            #endif
        })
        if !accepted, powerOffState == .sending, powerOffRequestSession == session {
            fail(String(localized: "The power-off command could not be sent. Its outcome is unknown."))
        }
    }

    func canRetryRead(_ frame: SonyFrame) -> Bool {
        let payload = frame.payload
        if leAudioRestrictions.queryPayloads(frameType: frame.type).contains(payload) { return true }
        if frame.type == 0x0E {
            return (payload == [0x06, 0x00] && supportsTable2)
                || wearingPosition.queryPayloads.contains(payload)
                || (protocolInformation?.generation == .v2
                    && SonyConnectionIdentity.queryPayloads(frameType: frame.type, supportedFunctions: supportedFunctions,
                                                           supportedFunctions2: supportedFunctions2).contains(payload))
                || [voiceGuidance.queryPayloads, multipoint.queryPayloads, soundPressure.queryPayloads, speakerLighting.queryPayloads, djControl.queryPayloads, karaoke.queryPayloads, volumeProtection.queryPayloads, usbProtection.queryPayloads,
                    wearingStatus.queryPayloads, linkAutoSwitch.queryPayloads, microphoneOperation.queryPayloads,
                    adaptiveVolumeWithLimitation.queryPayloads, auracast.queryPayloads, leAudioCapabilities.queryPayloads, powerFeatures.queryPayloads(frameType: frame.type)]
                    .contains { $0.contains(payload) }
                || payload == soundPressure.levelQueryPayload || payload == soundPressure.exposureQueryPayload
        }
        guard frame.type == 0x0C else { return false }
        if payload == displayFirmwareQuery || leAudioStandbyQueries.contains(payload) { return true }
        if legacyCapabilityReads?.currentQuery == payload { return true }
        if [[0x00, 0x00], [0x04, 0x01], [0x04, 0x02], [0x04, 0x03], [0x06, 0x00], [0x10, 0x04]].contains(payload) { return true }
        if payload.count == 2, [0x60, 0x62, 0x66].contains(payload[0]), payload[1] == asmType { return true }
        if noiseToggle?.queryPayloads.contains(payload) == true || payload == noiseTest?.queryPayload { return true }
        if [equalizer.queryPayloads, touchAssignments.queryPayloads, playback.queryPayloads,
            legacySurround.queryPayloads, legacySoundPosition.queryPayloads, legacyOptimizer.queryPayloads, legacyIndicators.queryPayloads,
            earTipFit.queryPayloads].contains(where: { $0.contains(payload) }) { return true }
        if equalizer.bassBoost.queryPayloads.contains(payload) { return true }
        if headGesturePractice.isSupported, payload == SonyHeadGesturePractice.queryPayload { return true }
        if firmwareUpdateQueries[payload] != nil { return true }
        if systemFeatures.speakToChatOptions?.variant.queryPayloads.contains(payload) == true { return true }
        if let legacyControls {
            return [legacyControls.batteryQueries, legacyControls.dsee.queryPayloads,
                    legacyControls.standaloneNoiseCancel?.queryPayloads ?? [], legacyControls.standaloneAmbient?.queryPayloads ?? [],
                    legacyControls.connectionQuality.queryPayloads, legacyControls.wearingControl.queryPayloads,
                    legacyControls.automaticPowerOff?.queryPayloads ?? []].contains { $0.contains(payload) }
        }
        guard protocolInformation?.generation == .v2 else { return false }
        return [audioFeatures.queryPayloads, systemFeatures.queryPayloads, powerFeatures.queryPayloads(frameType: frame.type),
                equalizer.lrBalanceCorrection.queryPayloads, equalizer.turnKey.queryPayloads,
                equalizer.ultSoundEffectAssignment.queryPayloads, equalizer.customSoundEffect.queryPayloads,
                equalizer.soundEffect.queryPayloads, equalizer.customEQ.queryPayloads]
            .contains { $0.contains(payload) }
            || SonyBatteries.queryTypes(supportedFunctions: supportedFunctions).contains { payload == [0x22, $0] }
            || SonyConnectionIdentity.queryPayloads(frameType: frame.type, supportedFunctions: supportedFunctions,
                                                   supportedFunctions2: supportedFunctions2).contains(payload)
    }

    func canRetryBasicCommand(_ frame: SonyFrame) -> Bool {
        guard frame.type == 0x0C else { return false }
        let payload = frame.payload
        if let protocolVersion, protocolVersion >= 0x4000 {
            if protocolInformation?.generation == .v1, payload == [0x94, 1, 0] { return true }
            if protocolInformation?.generation == .v2, supportedFunctions.contains(0x90), payload == [0x94, 0, 0] { return true }
        }
        let setting: Setting
        switch payload.first {
        case 0x64:
            guard payload.count == 3, payload[1] == 0x40, noiseTest?.setPayload(start: payload[2] == 0) == payload else { return false }
            setting = .noiseTest
        case 0x68:
            if payload.count == 3, payload[1] == 0x30 {
                guard noiseToggle?.setPayload(payload[2]) == payload else { return false }
                setting = .noiseToggle
                break
            }
            if payload.count >= 2, let standalone = standaloneNoiseControl(payload[1]) {
                guard standalone.acceptsSetPayload(payload) else { return false }
            } else {
                guard noiseControl?.validatedState(payload) != nil || decodedNoiseControlMode(payload).map(availableNoiseModes.contains) == true else { return false }
            }
            setting = .noiseControl
        case 0x58:
            guard equalizer.acceptsSetPayload(payload, changingULTMode: requestedEqualizerULTModeChange) else { return false }
            setting = .equalizer
        case 0xE8:
            if protocolInformation?.generation == .v1 {
                guard legacyControls?.dsee.acceptsSetPayload(payload) == true else { return false }
            } else {
                guard protocolInformation?.generation == .v2, payload.count == 3,
                      audioFeatures.dseeSetPayload(SonyDSEEMode(rawValue: payload[2])) == payload else { return false }
            }
            setting = .dsee
        case 0xA8:
            guard let volumeSetting = playbackVolumeSetting(payload), let value = payload.last,
                  (volumeSetting == .callVolume ? playback.callVolumePayload(Int(value)) : playback.volumePayload(Int(value))) == payload else { return false }
            setting = volumeSetting
        default: return false
        }
        return settingRequests[setting] != nil && pendingChanges[setting] == settingValue(payload, setting: setting)
    }

    private func scheduleAcknowledgmentTimeout(_ frame: SonyFrame, identifier: UUID, session: UInt64, allowRetry: Bool,
                                               volumeIsCurrent: (() -> Bool)?, deadline: DispatchTime? = nil) {
        let retryableRead = canRetryRead(frame)
        let retryableBasicCommand = canRetryBasicCommand(frame)
        let deadline = deadline ?? .now() + 3
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.controlSession == session, self.transmissionID == identifier,
                      self.commandQueue.pending == frame else { return }
                let payload = frame.payload.prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ")
                if allowRetry, retryableRead || retryableBasicCommand {
                    self.recordDiagnosticCommand(retryableRead ? "ACK timeout; retrying read" : "ACK timeout; retrying basic command", frame: frame)
                    Self.logger.notice("Retrying unacknowledged command; sequence=\(frame.sequence) session=\(session) payload=\(payload, privacy: .private)")
                    if retryableBasicCommand {
                        self.scheduleAcknowledgmentTimeout(frame, identifier: identifier, session: session, allowRetry: false,
                                                           volumeIsCurrent: volumeIsCurrent, deadline: deadline)
                    }
                    _ = self.write(frame, isCurrent: { [weak self] in
                        guard let self, self.controlSession == session, self.transmissionID == identifier,
                              self.commandQueue.pending == frame else { return false }
                        return volumeIsCurrent?() != false
                    }, completion: { [weak self] in
                        guard let self, retryableRead, self.controlSession == session,
                              self.transmissionID == identifier, self.commandQueue.pending == frame else { return }
                        self.scheduleAcknowledgmentTimeout(frame, identifier: identifier, session: session, allowRetry: false,
                                                           volumeIsCurrent: volumeIsCurrent)
                    })
                    return
                }
                self.recordDiagnosticCommand("ACK timeout; exhausted", frame: frame)
                Self.logger.error("Command ACK timeout; type=\(frame.type, format: .hex) sequence=\(frame.sequence) session=\(session) length=\(frame.payload.count) payloadPrefix=\(payload, privacy: .private)")
                if frame.type == 0x0E, frame.payload == self.soundPressure.levelQueryPayload {
                    self.soundPressureAutomaticRefreshSuspended = true
                }
                self.fail(SonyPowerOffCommand.matches(frame)
                          ? String(localized: "The power-off command was not acknowledged. Its outcome is unknown.")
                          : String(localized: "Headphones did not acknowledge a command."))
            }
        }
        acknowledgmentTimeout?.cancel()
        acknowledgmentTimeout = timeout
        let timeoutDeadline = allowRetry && retryableBasicCommand ? .now() + 0.75 : deadline
        #if DEBUG
        simulatedAcknowledgmentTimeoutDeadline = timeoutDeadline
        #endif
        DispatchQueue.main.asyncAfter(deadline: timeoutDeadline, execute: timeout)
    }

    private func discardQueuedMusicVolume() {
        let requestID = settingRequests[.playbackVolume]
        pendingChanges[.playbackVolume] = nil
        settingRequests[.playbackVolume] = nil
        settingTransmissionOrdinals[.playbackVolume] = nil
        queuedMusicVolumeIsCurrent = nil
        queuedVolumeSource = nil
        finishSettingIntent(.playbackVolume, requestID: requestID, error: CancellationError())
        if let next = commandQueue.discardUnsentPending() { transmit(next) }
    }

    private func discardUnsentSetting(_ setting: Setting, error: String) {
        let requestID = settingRequests[setting]
        pendingChanges[setting] = nil
        settingRequests[setting] = nil
        if unconfirmedChanges[setting] == nil { settingTransmissionOrdinals[setting] = nil }
        powerRequestIDs[setting] = nil
        settingErrors[setting] = error
        if setting == .touchAssignments || setting == .touchCustomActions { queuedTouchChange = nil }
        if setting == .speakToChatOptions { queuedSpeakToChatOptions = nil }
        if setting == .stamina { staminaChange = nil }
        if setting == .bluetoothStandby { resetBluetoothStandbyChange() }
        if setting == .adaptiveVolumeWithLimitation { adaptiveVolumeCautionReply = nil }
        if setting == .turnKeyEQ {
            turnKeyImportAlert = nil
            turnKeyImportJudged = false
            turnKeyImportReply = nil
        }
        if setting == .noiseTest {
            noiseTestCompletion = nil
            if noiseTest?.active == false, unconfirmedChanges[.noiseTest] == nil { noiseTestMayBeActive = false }
        }
        finishSettingIntent(setting, requestID: requestID, error: HeadphoneControlError(message: error))
        if let next = commandQueue.discardUnsentPending() { transmit(next) }
    }

    private func write(_ frame: SonyFrame, isCurrent: (() -> Bool)? = nil, onCancelled: @escaping () -> Void = {},
                       onQueued: (() -> Void)? = nil, completion: @escaping () -> Void = {}) -> Bool {
        #if DEBUG
        if isSimulated, channel == nil {
            let completed = { [weak self] in
                guard isCurrent?() != false else { onCancelled(); return }
                self?.simulatedTransmittedFrames.append(frame)
                completion()
            }
            if defersSimulatedWrites {
                simulatedWriteCompletions.append(completed)
                onQueued?()
            } else {
                onQueued?()
                completed()
            }
            return true
        }
        #endif
        let data = SonyFrameCodec.encode(type: frame.type, sequence: frame.sequence, payload: frame.payload)
        #if DEBUG
        if let bleTransport {
            guard bleTransport.write(data, isCurrent: isCurrent, onCancelled: onCancelled, onQueued: onQueued, completion: completion) else {
                fail(String(localized: "Could not send the command to the headphones. Try again."))
                return false
            }
            return true
        }
        #endif
        guard isCurrent?() != false else { onCancelled(); return true }
        guard let channel, let channelIO else { return false }
        guard data.count <= Int(channel.getMTU()), classicWrites.count < 64 else {
            fail(String(localized: "Could not send to headphones (\(kIOReturnNoSpace))"))
            return false
        }
        nextClassicWriteID += 1
        let identifier = nextClassicWriteID
        let session = controlSession
        let buffer = NSMutableData(data: data)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.controlSession == session, self.classicWrites[identifier] != nil else { return }
            self.fail(String(localized: "Could not send to headphones (\(kIOReturnTimeout))"))
        }
        classicWrites[identifier] = ClassicWrite(data: buffer, channel: channel, session: session, waitsForResponse: frame.type != 0x01,
                                                timeout: timeout, completion: completion)
        channelIO.write(data, willSend: { [weak self] in
            guard let self, self.channel === channel, self.controlSession == session,
                  let write = self.classicWrites[identifier] else { return false }
            guard isCurrent?() != false else {
                self.classicWrites[identifier] = nil
                write.timeout.cancel()
                self.drainClassicIncomingData(channel, session: session)
                onCancelled()
                return false
            }
            self.classicWrites[identifier]?.hasStarted = true
            return true
        }) { [weak self] result in
            DispatchQueue.main.async {
                self?.classicChannelWriteComplete(channel, identifier: identifier, status: result)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
        onQueued?()
        return true
    }

    private func receiveClassic(_ data: Data) {
        let writeStarted = classicWrites.values.contains { $0.session == controlSession && $0.waitsForResponse && $0.hasStarted }
        let ordinal = writeStarted ? transmissionOrdinal : completedTransmissionOrdinal
        if writeStarted {
            guard classicIncomingDataLength + data.count <= SonyFrameStream.maximumFrameLength else {
                fail(String(localized: "Could not send to headphones (\(kIOReturnNoSpace))"))
                return
            }
            classicIncomingData.append((data, transmissionID, ordinal))
            classicIncomingDataLength += data.count
        } else {
            receive(data)
        }
    }

    private func receive(_ data: Data) {
        receive(data, transmissionID: transmittedFrame == commandQueue.pending ? transmissionID : nil,
                transmissionOrdinal: completedTransmissionOrdinal)
    }

    private func receive(_ data: Data, transmissionID receivedTransmissionID: UUID?, transmissionOrdinal: UInt64) {
        let session = controlSession
        for received in stream.append(data, transmissionID: receivedTransmissionID, transmissionOrdinal: transmissionOrdinal) {
            guard session == controlSession else { return }
            let frame = received.frame
            if Self.tracesControlFrames { Self.traceFrame("RX", frame) }
            if frame.type == 0x01 {
                guard frame.payload.isEmpty, let sent = transmittedFrame,
                      received.transmissionID == transmissionID, sent == commandQueue.pending else { continue }
                let acknowledgment = commandQueue.handleAcknowledgment(sequence: frame.sequence)
                guard acknowledgment.accepted else { continue }
                if recordsDiagnosticCommands { recordDiagnosticCommand("ACK", frame: sent) }
                if multipointTransition?.isFinished == false, sent.type == 0x0C,
                   sent.payload.count >= 2, [0xD8, 0xD6].contains(sent.payload[0]),
                   sent.payload[1] == systemFeatures.multipointSlot {
                    let setter = sent.payload[0] == 0xD8
                    let owned = multipointTransition?.commandAcknowledged(sent.payload, session: session) == true
                    if owned, multipointTransition?.phase == .awaitingResponse { updateMultipointTimeout() }
                    let enabled = setter ? sent.payload.last == (systemFeatures.generation == .v1 ? 1 : 0) : multipointTransition?.targetEnabled == true
                    Self.logger.notice("Multipoint ACK; session=\(self.controlSession) setter=\(setter) slot=\(sent.payload[1]) target_enabled=\(enabled) setter_owned=\(owned) phase=\(self.multipointTransition?.diagnosticPhase ?? "none", privacy: .public)")
                }
                if sent.type == 0x0C, sent.payload.first == 0x98,
                   multipointTransition?.commandAcknowledged(sent.payload, session: session) == true,
                   multipointTransition?.phase == .awaitingResponse {
                    Self.logger.notice("Multipoint alert reply ACK; session=\(self.controlSession) message=\(sent.payload[2]) action=\(sent.payload[3])")
                    updateMultipointTimeout()
                }
                if connectionTransition?.isFinished == false {
                    let payload = sent.payload.map { String(format: "%02X", $0) }.joined(separator: " ")
                    Self.logger.notice("Connection change ACK; type=\(sent.type, format: .hex) sentSequence=\(sent.sequence) ackSequence=\(frame.sequence) session=\(session) payload=\(payload, privacy: .private)")
                }
                acknowledgmentTimeout?.cancel()
                acknowledgmentTimeout = nil
                transmissionID = nil
                transmittedFrame = nil
                if SonyPowerOffCommand.matches(sent),
                   powerOffState == .sending, powerOffRequestSession == session {
                    powerOffState = .acknowledged
                }
                if sent.type == 0x0C, sent.payload == turnKeyImportReply {
                    turnKeyImportReply = nil
                    turnKeyImportJudged = false
                    pendingChanges[.turnKeyEQ] = nil
                    settingRequests[.turnKeyEQ] = nil
                    settingTransmissionOrdinals[.turnKeyEQ] = nil
                    if sent.payload.last == SonyConnectionAlertAction.positive.rawValue {
                        equalizer.turnKey.lastCompletedOperation = 0x32
                        refreshTurnKeyEqualizer()
                    }
                }
                if sent.type == 0x0C, sent.payload == [0x94, protocolInformation?.generation == .v1 ? 0x01 : 0x00, 0x00] {
                    fixedAlertsEnabled = true
                    Self.logger.notice("Connection alerts enabled; sequence=\(sent.sequence) ackSequence=\(frame.sequence) session=\(session)")
                }
                let playbackAcknowledged = sent.type == 0x0C && sent.payload.first == 0xA4
                if playbackAcknowledged {
                    pendingPlaybackCommand = nil
                    queuedPlaybackSource = nil
                    #if DEBUG
                    if isSimulated, simulatesSettingReplies, sent.payload.last == 1 || sent.payload.last == 7 {
                        playback.update([0xA5, playback.playbackInquiryType, 0x00, sent.payload.last == 7 ? 1 : 2]
                            + (playback.supportsCallVolume ? [0x00] : [])
                            + (playback.playbackInquiryType == 1 ? [] : [0x00]))
                    }
                    #endif
                }
                let playbackReadCompleted = sent.type == 0x0C && playbackReadSequence?.acknowledge(sent.payload) == true
                let initialFeatureReadCompleted = sent.type == 0x0C && initialFeatureReads?.acknowledge(sent.payload) == true
                let noiseControlReadCompleted = sent.type == 0x0C && noiseControlReadSequence?.acknowledge(sent.payload) == true
                if sent.type == 0x0C,
                   (sent.payload.first == 0x68 && (noiseControl != nil || sent.payload[1] == 0x30))
                    || sent.payload.prefix(2) == [0x64, 0x40] {
                    let setting: Setting = sent.payload[1] == 0x40 ? .noiseTest
                        : sent.payload[1] == 0x30 ? .noiseToggle : .noiseControl
                    if pendingChanges[setting] == settingValue(sent.payload, setting: setting) {
                        acknowledgedNoiseSettings.insert(setting)
                        if let value = noiseSettingConfirmations[setting] { confirmSetting(setting, value: value) }
                        if pendingChanges[setting] != nil {
                            #if DEBUG
                            if isSimulated, simulatesSettingReplies { settingRefreshes[setting]?.perform() }
                            else { send([setting == .noiseTest ? 0x62 : 0x66, sent.payload[1]]) }
                            #else
                            send([setting == .noiseTest ? 0x62 : 0x66, sent.payload[1]])
                            #endif
                        }
                    }
                }
                if let next = acknowledgment.nextFrame { transmit(next) }
                if sent.type == 0x0C { acknowledgeLegacyCapabilityRead(sent.payload) }
                if playbackReadCompleted { advancePlaybackReadSequence() }
                if initialFeatureReadCompleted { finishInitialFeatureRead() }
                if noiseControlReadCompleted { advanceNoiseControlRead() }
                if playbackAcknowledged, isReady {
                    send(playback.statusQueryPayload)
                    if playback.generation == .v2 { send([0xA6, playback.playbackInquiryType]) }
                }
                advanceEarTipFit()
                advanceHeadGesturePractice()
                advanceLegacyOptimizer()
                verifyConnectionPreferenceIfNeeded()
                continue
            }
            let type = frame.mdrType
            let protocolReply = type == 0x0C && SonyProtocolInfo(payload: frame.payload)?.generation == .v2
            let shouldDispatch = frame.sequence != lastReceivedSequence || protocolReply
            if shouldDispatch { lastReceivedSequence = frame.sequence }
            let firmwareIdentityReadOwned = type != 0x0C || frame.payload.count < 2 || frame.payload[0] != 0x37
                || firmwareUpdateQueries[[0x36, frame.payload[1]]].map { $0 > 0 && received.transmissionOrdinal >= $0 } == true
            let waitsForAcknowledgment = type == 0x0C && (protocolInformation?.generation != .v1 && frame.payload.first == 0x49
                || protocolInformation?.generation == .v2 && SonyCommonConnection.parse(frame.payload, supportedFunctions: supportedFunctions) != nil)
            let received = { [weak self] in
                guard let self, self.controlSession == session else { return }
                if let type, shouldDispatch, !frame.payload.isEmpty, firmwareIdentityReadOwned {
                    self.dispatch(frame.payload, type: type, transmissionOrdinal: received.transmissionOrdinal)
                }
            }
            guard frame.requiresAcknowledgment else {
                received()
                continue
            }
            pendingInboundAcknowledgments += 1
            guard write(SonyFrame(type: 0x01, sequence: 1 - frame.sequence, payload: []),
                        onQueued: waitsForAcknowledgment ? nil : received, completion: { [weak self] in
                guard let self, self.controlSession == session else { return }
                self.pendingInboundAcknowledgments -= 1
                if waitsForAcknowledgment { received() }
                self.verifyConnectionPreferenceIfNeeded()
            }) else { return }
        }
    }

    private func powerQuerySetting(_ payload: [UInt8], type: UInt8) -> Setting? {
        guard payload.count == 2, [0x20, 0x22, 0x26].contains(payload[0]) else { return nil }
        if (type == 0x0C && payload[1] == 0x0C) || (type == 0x0E && payload[1] == 1) { return .batteryCare }
        if type == 0x0C, payload[1] == 0x06, payload[0] != 0x20 { return .powerSavingMode }
        if type == 0x0C, payload[1] == 0x0D, payload[0] != 0x20 { return .bluetoothStandby }
        if type == 0x0E, payload[1] == 0x00 { return .autoStandby }
        if type == 0x0C, payload[1] == 0x0E, payload[0] != 0x20 { return .stamina }
        if type == 0x0C, payload[1] == 0x0F, payload[0] != 0x20 { return .touchPanelBacklight }
        return type == 0x0C && payload[1] == 0x0B && payload[0] != 0x22 ? .autoPowerSave : nil
    }

    private func powerReplyIsKnown(_ payload: [UInt8], type: UInt8, features: SonyPowerFeatures) -> Bool {
        if let state = features.batteryCare, state.frameType == type, payload[1] == state.inquiryType {
            switch payload[0] {
            case 0x21: return state.threshold != nil
            case 0x23, 0x25: return state.available != nil
            default: return state.enabled != nil
            }
        }
        if let state = features.autoStandby, type == 0x0E, payload[1] == 0x00 {
            switch payload[0] {
            case 0x21: return state.candidate != nil
            case 0x23, 0x25: return state.available != nil
            default: return state.enabled != nil
            }
        }
        if type == 0x0C, let state = payload[1] == 0x06 ? features.powerSavingMode
            : payload[1] == 0x0D ? features.bluetoothStandby : nil {
            return payload[0] == 0x23 || payload[0] == 0x25 ? state.available != nil : state.enabled != nil
        }
        if let state = features.stamina, type == 0x0C, payload[1] == 0x0E {
            return payload[0] == 0x23 || payload[0] == 0x25 ? state.available != nil : state.enabled != nil
        }
        if let state = features.touchPanelBacklight, type == 0x0C, payload[1] == 0x0F {
            return payload[0] == 0x23 || payload[0] == 0x25 ? state.available != nil : state.enabled != nil
        }
        guard let state = features.autoPowerSave, type == 0x0C, payload[1] == 0x0B else { return false }
        return payload[0] == 0x21 ? state.threshold != nil : state.enabled != nil && state.effectActive != nil
    }

    private func resetLegacyPeripheralReads() {
        for read in legacyPeripheralReads.values { read.timeout?.cancel() }
        legacyPeripheralReads = [:]
        deviceActionTransmissionOrdinal = nil
        finishLegacyPairingMode()
    }

    private func beginLegacyPeripheralConfirmation(_ frame: SonyFrame) {
        guard frame.type == 0x0E, multipoint.supportsLegacyInventory else { return }
        let payload = frame.payload
        let session = controlSession
        if let read = legacyPeripheralReads[payload] {
            legacyPeripheralReads[payload]?.transmitted = true
            legacyPeripheralReads[payload]?.transmissionOrdinal = completedTransmissionOrdinal
            let timeout = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlSession == session, self.legacyPeripheralReads[payload]?.id == read.id else { return }
                    self.legacyPeripheralReads[payload]?.isObsolete = true
                    self.legacyPeripheralReads[payload]?.timeout = nil
                }
            }
            legacyPeripheralReads[payload]?.timeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
        }
        if payload.first == 0x34, let requested = legacyPairingModeRequest {
            let ordinal = completedTransmissionOrdinal
            legacyPairingModeTransmissionOrdinal = ordinal
            let timeout = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlSession == session, self.legacyPairingModeRequest == requested,
                          self.legacyPairingModeTransmissionOrdinal == ordinal else { return }
                    self.finishLegacyPairingMode(error: String(localized: "The headphones did not confirm the pairing mode change."))
                    self.send([0x32, 1], type: 0x0E)
                }
            }
            legacyPairingModeTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
        }
    }

    private func receiveLegacyDeviceList(_ payload: [UInt8]) -> Bool {
        guard multipoint.supportsLegacyInventory, payload.count >= 2 else { return false }
        let query: [UInt8]?
        switch (payload[0], payload[1]) {
        case (0x31, 0x01): query = [0x30, 1]
        case (0x33, 0x01): query = [0x32, 1]
        case (0x35, 0x01), (0x37, 0x01), (0x39, 0x01), (0x3D, 0x01): query = nil
        default: return false
        }
        if let query {
            guard let read = legacyPeripheralReads[query], read.transmitted, receivedAfter(read.transmissionOrdinal) else { return true }
        }
        if payload[0] == 0x37 {
            guard let read = inventoryRead, read.transmitted, receivedAfter(read.transmissionOrdinal) else { return true }
        }
        if payload[0] == 0x3D, !receivedAfter(deviceActionTransmissionOrdinal) { return true }
        var received = multipoint
        guard received.update(payload) else {
            if inventoryRead?.isObsolete != true || payload[0] == 0x39, multipoint != received { multipoint = received }
            return true
        }
        if let query, let read = legacyPeripheralReads.removeValue(forKey: query) {
            read.timeout?.cancel()
            if read.isObsolete {
                if read.timeout == nil, multipoint.queryPayloads.contains(query) { send(query, type: 0x0E) }
                return true
            }
        }
        if payload[0] == 0x37, inventoryRead?.isObsolete == true {
            receiveMultipoint(payload)
            return true
        }
        if payload[0] == 0x35, let read = legacyPeripheralReads[[0x32, 1]], read.transmitted, receivedAfter(read.transmissionOrdinal) {
            legacyPeripheralReads[[0x32, 1]]?.isObsolete = true
        }
        if payload[0] == 0x39, let read = inventoryRead, read.transmitted, receivedAfter(read.transmissionOrdinal) {
            inventoryRead?.isObsolete = true
        }
        if multipoint != received { multipoint = received }
        if payload[0] == 0x35, let requested = legacyPairingModeRequest, received.pairingMode == requested,
           receivedAfter(legacyPairingModeTransmissionOrdinal) {
            finishLegacyPairingMode()
        }
        lastSyncDate = Date()
        receiveMultipoint(payload)
        return true
    }

    private func receiveVoiceGuidance(_ payload: [UInt8]) {
        guard payload.count >= 2, let relatedQuery = voiceGuidance.replyQuery(for: payload) else { return }
        let isNotification = payload[0] == 0x45 || payload[0] == 0x49
        let read = isNotification ? nil : voiceGuidanceReads[relatedQuery]
        var guidance = voiceGuidance
        let owned = isNotification || (read?.transmitted == true && receivedAfter(read?.transmissionOrdinal))
        let parsed = owned && guidance.update(payload)
        let bytes = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
        Self.logger.notice("Voice guidance RX; session=\(self.controlSession) owned=\(owned) valid=\(parsed) payload=\(bytes, privacy: .private)")
        guard parsed else { return }
        if isNotification {
            if voiceGuidanceReads[relatedQuery]?.transmitted == true, receivedAfter(voiceGuidanceReads[relatedQuery]?.transmissionOrdinal) {
                voiceGuidanceReads[relatedQuery]?.isObsolete = true
            }
        } else {
            voiceGuidanceReads.removeValue(forKey: relatedQuery)?.timeout?.cancel()
        }
        let setting = voiceGuidanceSetting(for: payload[1])
        let isParameter = relatedQuery[0] == 0x46
        if let read, read.isObsolete || (isParameter && setting.flatMap { unconfirmedChanges[$0] } != nil
            && read.requestID == nil && !read.resolvesUnconfirmed) {
            if voiceGuidance.queryPayloads.contains(relatedQuery) { send(relatedQuery, type: 0x0E) }
            return
        }
        if voiceGuidance != guidance { voiceGuidance = guidance }
        lastSyncDate = Date()
        if voiceGuidance.generation == .v1, payload[0] == 0x41 {
            for query in voiceGuidance.queryPayloads { send(query, type: 0x0E) }
        }
        guard isParameter, let setting, let value = guidance.parameter(for: payload[1]) else { return }
        let confirmsNotification = isNotification
            && (settingTimeouts[setting] != nil || unconfirmedChanges[setting] != nil)
        if confirmsNotification || (read?.requestID != nil && read?.requestID == settingRequests[setting]) {
            let confirmed: [UInt8] = payload[1] == 2 ? Array(payload.dropFirst(2)) : [value]
            confirmSetting(setting, value: confirmed)
        }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil, confirmsNotification || read?.requestID != nil || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if !isNotification, pendingChanges[setting] != nil, read?.requestID != settingRequests[setting] { send(relatedQuery, type: 0x0E) }
    }

    private func receiveSpeakerLighting(_ payload: [UInt8], type: UInt8) -> Bool {
        guard type == SonySpeakerLighting.frameType, table2CapabilitiesSession == controlSession,
              let response = SonySpeakerLighting.readQuery(for: payload),
              speakerLighting.queryPayloads.contains(response.query) else { return false }
        let query = response.query
        let read = response.notification ? nil : lightingReads[query]
        if !response.notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var lighting = speakerLighting
        guard lighting.update(payload, frameType: type) else { return true }
        if response.notification {
            if lightingReads[query]?.transmitted == true, receivedAfter(lightingReads[query]?.transmissionOrdinal) {
                lightingReads[query]?.isObsolete = true
            }
        } else {
            lightingReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query, type: type)
                return true
            }
        }
        if speakerLighting.colorType != lighting.colorType {
            cancelSpeakerLightingColorPreview()
            lightingColorPreviewWasSent = false
        }
        if speakerLighting != lighting { speakerLighting = lighting }
        if case .lighting(let item) = partyLightingDrag?.target,
           item != lighting.partyItem || lighting.partyAvailable == false {
            finishPartyLightingDrag()
        }
        lastSyncDate = Date()
        guard let parameter = SonySpeakerLighting.Parameter(rawValue: query[1]), parameter.query == query else { return true }
        let setting = Setting.speakerLighting(parameter)
        if parameter == .mode, lightingModeAlert != nil || lightingModeAlertReply != nil { return true }
        if response.notification || (read?.requestID != nil && read?.requestID == settingRequests[setting]) {
            confirmSetting(setting, value: lighting.value(parameter))
        }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
           response.notification || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if let read, pendingChanges[setting] != nil, settingTimeouts[setting] != nil,
           settingRequests[setting] != read.requestID { send(query, type: type) }
        return true
    }

    private func receiveKaraoke(_ payload: [UInt8], type: UInt8) -> Bool {
        guard type == SonyKaraoke.frameType, table2CapabilitiesSession == controlSession,
              let response = karaoke.readQuery(for: payload) else { return false }
        let query = response.query
        let read = response.notification ? nil : lightingReads[query]
        if !response.notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var updated = karaoke
        guard updated.update(payload, frameType: type) else { return true }
        if response.notification {
            if lightingReads[query]?.transmitted == true, receivedAfter(lightingReads[query]?.transmissionOrdinal) {
                lightingReads[query]?.isObsolete = true
            }
        } else {
            lightingReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query, type: type)
                return true
            }
        }
        if updated != karaoke { karaoke = updated }
        lastSyncDate = Date()
        guard let kind = updated.setting(forQuery: query), let value = updated.current(kind) else { return true }
        let setting = Setting.speakerKaraoke(kind)
        if response.notification || (read?.requestID != nil && read?.requestID == settingRequests[setting]) {
            confirmSetting(setting, value: value)
        }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
           response.notification || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if let read, pendingChanges[setting] != nil, settingTimeouts[setting] != nil,
           settingRequests[setting] != read.requestID { send(query, type: type) }
        return true
    }

    private func receiveSpeakerOptimizer(_ payload: [UInt8], type: UInt8) -> Bool {
        guard type == 0x0C else { return false }
        let setting: Setting
        let response: (query: [UInt8], notification: Bool)
        if audioFeatures.soundFieldOptimization != nil, let reply = SonySoundFieldOptimization.response(to: payload) {
            setting = .soundFieldOptimization
            response = reply
        } else if audioFeatures.tvSoundBooster != nil, let reply = SonyTVSoundBooster.response(to: payload) {
            setting = .tvSoundBooster
            response = reply
        } else {
            return false
        }
        let query = response.query
        let read = response.notification ? nil : systemReads[query]
        if !response.notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var features = audioFeatures
        guard features.update(payload) else { return true }
        if response.notification {
            if systemReads[query]?.transmitted == true, receivedAfter(systemReads[query]?.transmissionOrdinal) {
                systemReads[query]?.isObsolete = true
            }
        } else {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query)
                return true
            }
        }
        if audioFeatures != features { audioFeatures = features }
        clearSystemReadError(setting)
        lastSyncDate = Date()
        guard query[0] == 0x86 else { return true }
        if response.notification || (read?.requestID != nil && read?.requestID == settingRequests[setting]) {
            let value = setting == .soundFieldOptimization
                ? features.soundFieldOptimization?.parameterValue : features.tvSoundBooster?.parameterValue
            confirmSetting(setting, value: value)
        }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
           response.notification || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if let read, pendingChanges[setting] != nil, settingTimeouts[setting] != nil,
           settingRequests[setting] != read.requestID { send(query) }
        return true
    }

    private func receiveDJControl(_ payload: [UInt8], type: UInt8) -> Bool {
        guard type == SonyDJControl.frameType, table2CapabilitiesSession == controlSession,
              let response = djControl.readQuery(for: payload) else { return false }
        let query = response.query
        let read = response.notification ? nil : lightingReads[query]
        if !response.notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var control = djControl
        guard control.update(payload, frameType: type) else { return true }
        if response.notification {
            if lightingReads[query]?.transmitted == true, receivedAfter(lightingReads[query]?.transmissionOrdinal) {
                lightingReads[query]?.isObsolete = true
            }
        } else {
            lightingReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query, type: type)
                return true
            }
        }
        if control != djControl { djControl = control }
        if case .dj(let effect) = partyLightingDrag?.target, control.available == false || control.effect != effect {
            finishDJControlDrag()
        }
        lastSyncDate = Date()
        guard query == control.parameterQuery else { return true }
        if response.notification || (read?.requestID != nil && read?.requestID == settingRequests[.speakerDJ]) {
            confirmSetting(.speakerDJ, value: control.parameterValue)
        }
        if receivedAfter(settingTransmissionOrdinals[.speakerDJ]), unconfirmedChanges[.speakerDJ] != nil,
           response.notification || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[.speakerDJ] = nil
            settingErrors[.speakerDJ] = nil
        }
        if let read, pendingChanges[.speakerDJ] != nil, settingTimeouts[.speakerDJ] != nil,
           settingRequests[.speakerDJ] != read.requestID { send(query, type: type) }
        return true
    }

    private func receivePowerSettings(_ payload: [UInt8], type: UInt8) -> Bool {
        guard payload.count >= 2, [0x21, 0x23, 0x25, 0x27, 0x29].contains(payload[0]) else { return false }
        let isNotification = payload[0] == 0x25 || payload[0] == 0x29
        let query: [UInt8] = [payload[0] - (isNotification ? 3 : 1), payload[1]]
        guard let feature = powerQuerySetting(query, type: type) else { return false }
        let key = [type] + query
        let read = isNotification ? nil : powerReads[key]
        if !isNotification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        if let read, read.isRetired || read.timedOut {
            var previous = read.features
            guard previous.update(payload, frameType: type), powerReplyIsKnown(payload, type: type, features: previous) else { return true }
            powerReads.removeValue(forKey: key)?.timeout?.cancel()
            if powerFeatures.queryPayloads(frameType: type).contains(query) { send(query, type: type) }
            return true
        }
        var features = powerFeatures
        guard features.update(payload, frameType: type) else { return true }
        let known = powerReplyIsKnown(payload, type: type, features: features)
        let isParameter = query[0] == 0x26
        let settings: [Setting] = feature == .autoPowerSave ? [.autoPowerSave, .powerSaveEffect] : [feature]
        if isNotification {
            if powerReads[key]?.transmitted == true, receivedAfter(powerReads[key]?.transmissionOrdinal) { powerReads[key]?.isObsolete = true }
        } else if known {
            powerReads.removeValue(forKey: key)?.timeout?.cancel()
        }
        if let read, read.isObsolete || (isParameter && settings.contains(where: { unconfirmedChanges[$0] != nil })
            && read.requestID == nil && !read.resolvesUnconfirmed) {
            if known, isParameter, settings.contains(where: { pendingChanges[$0] != nil || unconfirmedChanges[$0] != nil }) {
                send(query, type: type)
            }
            return true
        }
        powerFeatures = features
        lastSyncDate = Date()
        if feature == .bluetoothStandby, bluetoothStandbyAlert != nil, features.bluetoothStandby?.available != true {
            resetBluetoothStandbyChange()
            unconfirmedChanges[.bluetoothStandby] = pendingChanges[.bluetoothStandby]
            pendingChanges[.bluetoothStandby] = nil
            settingRequests[.bluetoothStandby] = nil
            settingErrors[.bluetoothStandby] = String(localized: "Bluetooth Standby became unavailable before the confirmation could be sent.")
            send([0x26, 0x0D])
        }
        guard known, isParameter else { return true }
        for setting in settings {
            if isNotification || (read?.requestID != nil && read?.setting == setting
                && read?.requestID == powerRequestIDs[setting]) {
                confirmSetting(setting, value: settingValue(payload, setting: setting))
            }
            if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
               isNotification || (read?.setting == setting && (read?.requestID != nil || read?.resolvesUnconfirmed == true)) {
                unconfirmedChanges[setting] = nil
                settingErrors[setting] = nil
                powerRequestIDs[setting] = nil
            }
        }
        if let read, settings.contains(where: { pendingChanges[$0] != nil && settingRequests[$0] != read.requestID }) {
            send(query, type: type)
        }
        return true
    }

    private func receiveBassBoost(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, let inquiry = equalizer.bassBoost.inquiryType, payload[1] == inquiry else { return false }
        let query: [UInt8]
        switch payload[0] {
        case 0x51: query = [0x50, inquiry, 1]
        case 0x53, 0x55: query = [0x52, inquiry]
        case 0x57, 0x59: query = [0x56, inquiry]
        default: return false
        }
        let notification = payload[0] == 0x55 || payload[0] == 0x59
        let read = systemReads[query]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var updated = equalizer.bassBoost
        guard updated.update(payload) else { return true }
        if notification {
            if read?.transmitted == true, receivedAfter(read?.transmissionOrdinal) { systemReads[query]?.isObsolete = true }
        } else {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query)
                return true
            }
        }
        equalizer.bassBoost = updated
        lastSyncDate = Date()
        if updated.range != nil, updated.available != nil, updated.level != nil { clearSystemReadError(.bassBoost) }
        if payload[0] == 0x55, updated.available == true { send([0x56, inquiry]) }
        guard query[0] == 0x56, let level = updated.level else { return true }
        let ownsRead = !notification && read?.requestID != nil && read?.requestID == settingRequests[.bassBoost]
        if notification || ownsRead { confirmSetting(.bassBoost, value: [UInt8(bitPattern: Int8(level))]) }
        if receivedAfter(settingTransmissionOrdinals[.bassBoost]), unconfirmedChanges[.bassBoost] != nil,
           notification || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[.bassBoost] = nil
            settingErrors[.bassBoost] = nil
        }
        if !notification, pendingChanges[.bassBoost] != nil, !ownsRead { send(query) }
        return true
    }

    private func receiveLRBalanceCorrection(_ payload: [UInt8]) -> Bool {
        var updated = equalizer.lrBalanceCorrection
        guard let query = updated.query(for: payload) else { return false }
        let notification = payload[0] == 0x55 || payload[0] == 0x59
        let read = systemReads[query]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        guard updated.update(payload) else { return true }
        if notification {
            if read?.transmitted == true, receivedAfter(read?.transmissionOrdinal) { systemReads[query]?.isObsolete = true }
        } else {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query)
                return true
            }
        }
        equalizer.lrBalanceCorrection = updated
        lastSyncDate = Date()
        let setting = Setting.lrBalanceCorrection
        if updated.adjustmentCapability != nil, updated.available != nil, updated.adjustmentAvailable != nil, updated.mode != nil {
            clearSystemReadError(setting)
        }
        guard query == SonyLRBalanceCorrection.parameterQuery, let mode = updated.mode else { return true }
        let ownsRead = !notification && read?.requestID != nil && read?.requestID == settingRequests[setting]
        if notification || ownsRead { confirmSetting(setting, value: [mode.rawValue]) }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
           notification || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if !notification, pendingChanges[setting] != nil, !ownsRead { send(query) }
        return true
    }

    private func receiveULTSoundEffectAssignment(_ payload: [UInt8]) -> Bool {
        var assignment = equalizer.ultSoundEffectAssignment
        guard let query = assignment.query(for: payload) else { return false }
        let notification = payload[0] == 0x59
        let read = systemReads[query]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        guard assignment.update(payload) else { return true }
        if notification {
            if read?.transmitted == true, receivedAfter(read?.transmissionOrdinal) { systemReads[query]?.isObsolete = true }
        } else {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query)
                return true
            }
        }
        equalizer.ultSoundEffectAssignment = assignment
        lastSyncDate = Date()
        let setting = Setting.ultSoundEffectAssignment
        if assignment.selectionCount != nil, assignment.entries != nil { clearSystemReadError(setting) }
        guard query == SonyULTSoundEffectAssignment.parameterQuery else { return true }
        let ownsRead = !notification && read?.requestID != nil && read?.requestID == settingRequests[setting]
        if notification || ownsRead || read?.resolvesUnconfirmed == true {
            confirmSetting(setting, value: settingValue(payload, setting: setting))
        }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
           notification || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if !notification, pendingChanges[setting] != nil, !ownsRead { send(query) }
        return true
    }

    private func receiveStandaloneSpeakerEQ(_ payload: [UInt8]) -> Bool {
        var soundEffect = equalizer.soundEffect
        var customEQ = equalizer.customEQ
        let setting: Setting
        let query: [UInt8]
        let parameterQuery: [UInt8]
        if let matched = soundEffect.query(for: payload) {
            setting = .soundEffect
            query = matched
            parameterQuery = SonySoundEffect.parameterQuery
        } else if let matched = customEQ.query(for: payload) {
            setting = .customEQ
            query = matched
            parameterQuery = SonyCustomEQ.parameterQuery
        } else {
            return false
        }
        let notification = payload[0] == 0x55 || payload[0] == 0x59
        let read = systemReads[query]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        guard setting == .soundEffect ? soundEffect.update(payload) : customEQ.update(payload) else { return true }
        if notification {
            if read?.transmitted == true, receivedAfter(read?.transmissionOrdinal) { systemReads[query]?.isObsolete = true }
        } else {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query)
                return true
            }
        }
        if setting == .soundEffect {
            equalizer.soundEffect = soundEffect
            if soundEffect.modeCodes != nil, soundEffect.available != nil, soundEffect.selectedCode != nil {
                clearSystemReadError(setting)
            }
        } else {
            equalizer.customEQ = customEQ
            if customEQ.levelSteps != nil, customEQ.available != nil, customEQ.bands != nil, customEQ.values != nil {
                clearSystemReadError(setting)
            }
        }
        lastSyncDate = Date()
        guard query == parameterQuery else { return true }
        let ownsRead = !notification && read?.requestID != nil && read?.requestID == settingRequests[setting]
        if notification || ownsRead || read?.resolvesUnconfirmed == true {
            confirmSetting(setting, value: settingValue(payload, setting: setting))
        }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
           notification || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if !notification, pendingChanges[setting] != nil, !ownsRead { send(query) }
        return true
    }

    private func receiveCustomSoundEffect(_ payload: [UInt8]) -> Bool {
        var effect = equalizer.customSoundEffect
        guard let query = effect.query(for: payload) else { return false }
        let notification = payload[0] == 0x59
        let read = systemReads[query]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        guard effect.update(payload) else { return true }
        if notification {
            if read?.transmitted == true, receivedAfter(read?.transmissionOrdinal) { systemReads[query]?.isObsolete = true }
        } else {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read?.timedOut == true || read?.isObsolete == true {
                send(query)
                return true
            }
        }
        equalizer.customSoundEffect = effect
        lastSyncDate = Date()
        let setting = Setting.customSoundEffect
        if effect.effects != nil, effect.bands != nil, effect.selectedCode != nil { clearSystemReadError(setting) }
        guard query == SonyCustomSoundEffect.parameterQuery else { return true }
        if notification {
            switch payload[1] {
            case 0x33, 0x34:
                confirmSetting(setting, value: Array(payload[1...2]))
            case 0x35:
                confirmSetting(setting, value: [0x35, 0] + payload.dropFirst(2))
            default: break
            }
        } else {
            let ownsRead = read?.requestID != nil && read?.requestID == settingRequests[setting]
            if ownsRead || read?.resolvesUnconfirmed == true, let code = effect.selectedCode {
                if let expected = pendingChanges[setting] ?? unconfirmedChanges[setting] {
                    if expected[0] == 0x33 { confirmSetting(setting, value: [0x33, code]) }
                    if expected[0] == 0x35, let values = effect.values {
                        confirmSetting(setting, value: [0x35, 0, code, UInt8(values.count)] + values)
                    }
                }
                if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil {
                    unconfirmedChanges[setting] = nil
                    settingErrors[setting] = nil
                }
            }
            if pendingChanges[setting] != nil, !ownsRead { send(query) }
        }
        return true
    }

    private func refreshTurnKeyEqualizer() {
        equalizer.invalidatePresetInventory()
        refreshEqualizer()
        for query in equalizer.turnKey.queryPayloads {
            if systemReads[query]?.transmitted == true { systemReads[query]?.isObsolete = true }
            equalizer.turnKey.invalidate(query)
            send(query)
        }
    }

    private func receiveTurnKeyEqualizer(_ payload: [UInt8]) -> Bool {
        var updated = equalizer.turnKey
        let setting = Setting.turnKeyEQ
        if let query = updated.query(for: payload) {
            guard let read = systemReads[query], read.transmitted, receivedAfter(read.transmissionOrdinal),
                  updated.update(payload) else { return true }
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read.timedOut || read.isObsolete { send(query); return true }
            equalizer.turnKey = updated
            if updated.deletablePresets != nil, updated.limit != nil { clearSystemReadError(setting) }
            lastSyncDate = Date()
            return true
        }
        guard let result = updated.result(payload) else { return false }
        let request = pendingChanges[setting] ?? unconfirmedChanges[setting]
        guard let request, request.first == payload[1], receivedAfter(settingTransmissionOrdinals[setting]) else { return true }
        if result == .success {
            if payload[1] == 0x32 {
                guard pendingChanges[setting] != nil else { return true }
                turnKeyImportJudged = true
                if turnKeyImportAlert != nil { settingTimeouts.removeValue(forKey: setting)?.cancel() }
                return true
            }
            confirmSetting(setting, value: request)
            equalizer.turnKey.lastCompletedOperation = payload[1]
            refreshTurnKeyEqualizer()
        } else {
            let requestID = settingRequests.removeValue(forKey: setting)
            pendingChanges[setting] = nil
            unconfirmedChanges[setting] = nil
            settingTransmissionOrdinals[setting] = nil
            settingTimeouts.removeValue(forKey: setting)?.cancel()
            settingRefreshes.removeValue(forKey: setting)?.cancel()
            if payload[1] == 0x32 {
                turnKeyImportJudged = false
                turnKeyImportAlert = nil
                turnKeyImportReply = nil
            }
            let message = result == .notSupported ? String(localized: "The headphones do not support this preset.")
                : String(localized: "The headphones rejected the preset change.")
            settingErrors[setting] = message
            finishSettingIntent(setting, requestID: requestID, error: HeadphoneControlError(message: message))
        }
        return true
    }

    private func receiveNoiseTest(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[1] == 0x40, [0x63, 0x65].contains(payload[0]), var updated = noiseTest else { return false }
        let notification = payload[0] == 0x65
        let query: [UInt8] = [0x62, 0x40]
        let read = notification ? nil : systemReads[query]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        guard updated.update(payload) else { return true }
        let known = updated.active != nil
        if notification {
            if systemReads[query]?.transmitted == true, receivedAfter(systemReads[query]?.transmissionOrdinal) {
                systemReads[query]?.isObsolete = true
            }
        } else if known {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
        }
        if read?.timedOut == true || read?.isObsolete == true
            || (unconfirmedChanges[.noiseTest] != nil && read?.requestID == nil && read?.resolvesUnconfirmed == false) {
            if known { send(query) }
            return true
        }
        noiseTest = updated
        if updated.active == true { noiseTestMayBeActive = true }
        guard known else { return true }
        clearSystemReadError(.noiseTest)
        if !notification { receiveInitialFeatureRead(query) }
        if pendingChanges[.noiseTest] != settingValue(payload, setting: .noiseTest) { noiseSettingConfirmations[.noiseTest] = nil }
        if notification || (read?.requestID != nil && read?.requestID == settingRequests[.noiseTest]) {
            confirmSetting(.noiseTest, value: settingValue(payload, setting: .noiseTest))
        }
        if receivedAfter(settingTransmissionOrdinals[.noiseTest]), unconfirmedChanges[.noiseTest] != nil,
           notification || read?.requestID != nil || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[.noiseTest] = nil
            settingErrors[.noiseTest] = nil
            noiseTestCompletion = nil
        }
        if updated.active == false, pendingChanges[.noiseTest] == nil, unconfirmedChanges[.noiseTest] == nil {
            noiseTestMayBeActive = false
            noiseTestCompletion = nil
        }
        if !notification, pendingChanges[.noiseTest] != nil, read?.requestID != settingRequests[.noiseTest] { send(query) }
        return true
    }

    private func receiveNoiseToggle(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[1] == 0x30,
              [0x61, 0x63, 0x65, 0x67, 0x69].contains(payload[0]), var updated = noiseToggle else { return false }
        let notification = payload[0] == 0x65 || payload[0] == 0x69
        let query: [UInt8] = [payload[0] - (notification ? 3 : 1), 0x30]
        let read = notification ? nil : systemReads[query]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        guard updated.update(payload) else { return true }
        let known: Bool = switch query[0] {
        case 0x60: updated.key != nil
        case 0x62: updated.available != nil
        default: updated.selected != nil
        }
        if notification {
            if systemReads[query]?.transmitted == true, receivedAfter(systemReads[query]?.transmissionOrdinal) {
                systemReads[query]?.isObsolete = true
            }
        } else if known {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
        }
        if read?.timedOut == true || read?.isObsolete == true
            || (query[0] == 0x66 && unconfirmedChanges[.noiseToggle] != nil
                && read?.requestID == nil && read?.resolvesUnconfirmed == false) {
            if known { send(query) }
            return true
        }
        noiseToggle = updated
        if known {
            clearSystemReadError(.noiseToggle)
            if !notification { receiveInitialFeatureRead(query) }
        }
        guard known, query[0] == 0x66 else { return true }
        if pendingChanges[.noiseToggle] != settingValue(payload, setting: .noiseToggle) { noiseSettingConfirmations[.noiseToggle] = nil }
        if receivedAfter(settingTransmissionOrdinals[.noiseToggle]) {
            if notification || (read?.requestID != nil && read?.requestID == settingRequests[.noiseToggle]) {
                confirmSetting(.noiseToggle, value: settingValue(payload, setting: .noiseToggle))
            }
            if unconfirmedChanges[.noiseToggle] != nil,
               notification || read?.requestID != nil || read?.resolvesUnconfirmed == true {
                unconfirmedChanges[.noiseToggle] = nil
                settingErrors[.noiseToggle] = nil
            }
        }
        if !notification, pendingChanges[.noiseToggle] != nil, read?.requestID != settingRequests[.noiseToggle] { send(query) }
        return true
    }

    private func receiveStandaloneNoiseControl(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, [0x61, 0x63, 0x65, 0x67, 0x69].contains(payload[0]),
              standaloneNoiseControl(payload[1]) != nil, var controls = legacyControls else { return false }
        let notification = payload[0] == 0x65 || payload[0] == 0x69
        let query: [UInt8] = [payload[0] - (notification ? 3 : 1), payload[1]]
        let read = notification ? nil : systemReads[query]
        if !notification, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        guard controls.update(payload) else { return true }
        let state = payload[1] == 1 ? controls.standaloneNoiseCancel! : controls.standaloneAmbient!
        let known: Bool = switch query[0] {
        case 0x60: state.capability != nil
        case 0x62: state.available != nil
        default: state.enabled != nil
        }
        if notification {
            if systemReads[query]?.transmitted == true, receivedAfter(systemReads[query]?.transmissionOrdinal) {
                systemReads[query]?.isObsolete = true
            }
        } else if known {
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
        }
        let ownsChange = (pendingChanges[.noiseControl] ?? unconfirmedChanges[.noiseControl])?.first == payload[1]
        if read?.timedOut == true || read?.isObsolete == true
            || (query[0] == 0x66 && ownsChange && unconfirmedChanges[.noiseControl] != nil
                && read?.requestID == nil && read?.resolvesUnconfirmed == false) {
            if known, read?.timedOut == true || ownsChange { send(query) }
            return true
        }
        legacyControls = controls
        lastSyncDate = Date()
        if known { clearSystemReadError(.noiseControl) }
        guard known, query[0] == 0x66 else { return true }
        if ownsChange, receivedAfter(settingTransmissionOrdinals[.noiseControl]) {
            if notification || (read?.requestID != nil && read?.requestID == settingRequests[.noiseControl]) {
                confirmSetting(.noiseControl, value: settingValue(payload, setting: .noiseControl))
            }
            if unconfirmedChanges[.noiseControl] != nil,
               notification || read?.requestID != nil || read?.resolvesUnconfirmed == true {
                unconfirmedChanges[.noiseControl] = nil
                settingErrors[.noiseControl] = nil
            }
        }
        if !notification, ownsChange, pendingChanges[.noiseControl] != nil, read?.requestID != settingRequests[.noiseControl] { send(query) }
        return true
    }

    private func receivePlayback(_ payload: [UInt8]) -> Bool {
        if playback.isLegacyTrackChange(payload) {
            playback.clearLegacyMetadata()
            for query in playback.legacyMetadataQueryPayloads { playbackReads[query]?.isObsolete = true }
            if isReady { requestPlayback(.legacyMetadata) }
            return true
        }
        var updatedPlayback = playback
        guard updatedPlayback.update(payload) else { return false }
        let isResponse = payload[0] == 0xA1 || payload[0] == 0xA3 || payload[0] == 0xA7
        let query = playback.queryPayload(for: payload)!
        let isLegacyMetadata = playback.legacyMetadataQueryPayloads.contains(query)
        var read: PlaybackRead?
        var isFreshResponse = false
        var needsReplacement = false
        defer {
            if needsReplacement, isReady, !isLegacyMetadata || playback.canReadLegacyMetadata,
               connectionTransition?.isFinished != false,
               multipointTransition?.isFinished != false,
               playbackReadSequence?.queries.contains(query) != true || playbackReadSequence?.currentQuery == query,
               read?.sourceGeneration == playbackSourceGeneration || playbackReadSequence?.currentQuery == query { send(query) }
            if isFreshResponse, playbackReadSequence?.receive(query) == true { advancePlaybackReadSequence() }
        }
        if isResponse {
            if receivedAfter(playbackReads[query]?.transmissionOrdinal) {
                if playback.generation == .v2, query == playback.statusQueryPayload, !updatedPlayback.hasKnownStatus,
                   let current = playbackReads[query] {
                    if current.sourceGeneration == playbackSourceGeneration, !current.isObsolete { playback = updatedPlayback }
                    return true
                }
                read = playbackReads.removeValue(forKey: query)
            }
            if let read {
                playbackReadTimeouts.removeValue(forKey: query)?.cancel()
                if !expiredLegacyCapabilities.contains(playback.capabilityQueryPayload),
                   !playbackReads.contains(where: { !playback.legacyMetadataQueryPayloads.contains($0.key) && $0.value.timedOut }) {
                    playbackReadError = nil
                }
                needsReplacement = read.refreshRequested || read.isObsolete || read.sourceGeneration != playbackSourceGeneration
                guard read.sourceGeneration == playbackSourceGeneration, !read.isObsolete else { return true }
                if read.timedOut, isLegacyMetadata { return true }
                isFreshResponse = !read.timedOut && !read.refreshRequested
                if isFreshResponse { playbackFreshQueries.insert(query) }
                else { playbackFreshQueries.remove(query) }
            } else if playback.generation == .v1 || playbackSourceGeneration > 0 {
                return true
            } else {
                playbackFreshQueries.remove(query)
            }
        } else {
            if playbackSourceGeneration > 0, !playbackFreshQueries.contains(query) { return true }
            if receivedAfter(playbackReads[query]?.transmissionOrdinal) { playbackReads[query]?.isObsolete = true }
        }
        let hadLegacyMetadataAvailability = playback.canReadLegacyMetadata
        playback = updatedPlayback
        if isReady, hadLegacyMetadataAvailability != playback.canReadLegacyMetadata {
            if playback.canReadLegacyMetadata {
                requestPlayback(.legacyMetadata)
            } else {
                for query in playback.legacyMetadataQueryPayloads { playbackReads[query]?.isObsolete = true }
                if let query = playbackReadSequence?.currentQuery, playback.legacyMetadataQueryPayloads.contains(query) {
                    finishPlaybackReadSequence()
                }
            }
        }
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        if payload[0] == 0xA7, query == playback.musicVolumeQueryPayload, isFreshResponse {
            musicVolumeReadbackID = UUID()
        }
        if payload[0] == 0xA3, isFreshResponse { musicStatusReadbackID = UUID() }
        #endif
        lastSyncDate = Date()
        if payload[0] == 0xA7 || payload[0] == 0xA9, let setting = playbackVolumeSetting(payload),
           queuedVolumeSource == multipoint.selectedSource?.address {
            let isCall = setting == .callVolume
            let confirmsRead = isFreshResponse && ((read?.requestID != nil && read?.requestID == settingRequests[setting])
                || (settingRequests[setting] == nil && (read?.requestID != nil || read?.resolvesUnconfirmed == true)))
            if payload[0] == 0xA9 || confirmsRead {
                let value = (isCall ? playback.callVolume : playback.volume).map { [UInt8($0)] }
                confirmSetting(setting, value: value)
                if confirmsRead, value != nil { unconfirmedChanges[setting] = nil }
            }
        }
        return true
    }

    private func dispatch(_ payload: [UInt8], type: UInt8, transmissionOrdinal: UInt64? = nil) {
        let previousOrdinal = receivedTransmissionOrdinal
        receivedTransmissionOrdinal = transmissionOrdinal
        defer { receivedTransmissionOrdinal = previousOrdinal }
        if stage == .unsupported { return }
        if receiveLegacyCapability(payload, type: type) { return }
        if type == 0x0C, SonyConnectionEstablishedTime.acknowledges(payload) {
            if let acknowledgment = connectionTimeAcknowledgment, receivedAfter(acknowledgment.ordinal) {
                connectionTimeAcknowledgment = nil
                if DispatchTime.now() <= acknowledgment.deadline {
                    recordDiagnostic("Headphone connection time synchronized")
                }
            }
            return
        }
        if type == 0x0E, payload.count >= 2, payload[0] == 0x37, payload[1] == multipoint.inventoryInquiryType, let read = inventoryRead,
           read.transmitted, !receivedAfter(read.transmissionOrdinal) { return }
        if type == 0x0C, payload.count >= 2, payload[0] == 0xE7,
           payload[1] == audioFeatures.connectionModeInquiryType, let read = modeReadbacks.first,
           !receivedAfter(read.transmissionOrdinal) { return }
        if type == 0x0C, payload.count >= 2, payload[0] == 0xD7,
           let read = multipointReadbacks.first(where: { $0.slot == payload[1] }),
           !receivedAfter(read.transmissionOrdinal) { return }
        if receiveFirmwareUpdateIdentity(payload, type: type) { return }
        if type == 0x0C, let query = displayFirmwareQuery, let version = SonyDisplayFirmwareVersion(payload: payload) {
            if consumeDiscoveryRead(query, type: type) { displayFirmwareVersion = version.value }
            return
        }
        if type == 0x0C, protocolInformation?.generation == .v2,
           supportedFunctions.contains(SonyVoiceAssistantSetup.capability),
           let options = SonyVoiceAssistantSetup.options(from: payload) {
            if consumeDiscoveryRead(SonyVoiceAssistantSetup.query, type: type) {
                voiceAssistantSetupOptions = options
            }
            return
        }
        if protocolInformation?.generation == .v2,
           let identity = SonyConnectionIdentity(payload: payload, frameType: type, supportedFunctions: supportedFunctions,
                                                 supportedFunctions2: supportedFunctions2) {
            if consumeDiscoveryRead(identity.queryPayload, type: type) { controlAddresses.formUnion(identity.addresses) }
            return
        }
        if type == 0x0C, payload[0] == 0x05, payload.count >= 2, [0x01, 0x03].contains(payload[1]) {
            var information = deviceInformation
            if information.update(payload), consumeDiscoveryRead([0x04, payload[1]], type: type) {
                deviceInformation = information
                rememberDeviceAppearance()
            }
            return
        }
        if type == 0x0C, receivePlayback(payload) || receiveBassBoost(payload) || receiveLRBalanceCorrection(payload)
            || receiveTurnKeyEqualizer(payload) || receiveULTSoundEffectAssignment(payload)
            || receiveCustomSoundEffect(payload) || receiveStandaloneSpeakerEQ(payload) { return }
        if type == 0x0C, receiveNoiseToggle(payload) { return }
        if type == 0x0C, receiveNoiseTest(payload) { return }
        if type == 0x0C, receiveLegacyOptimizer(payload) { return }
        if type == 0x0C, protocolInformation?.generation == .v1, receiveStandaloneNoiseControl(payload) { return }
        if protocolInformation?.generation == .v1 {
            if type == 0x0E {
                if receiveLegacyDeviceList(payload) { return }
                receiveVoiceGuidance(payload)
            }
            else { receiveLegacyControls(payload, type: type) }
            return
        }
        if receivePowerSettings(payload, type: type) { return }
        if receiveSpeakerLighting(payload, type: type) { return }
        if receiveDJControl(payload, type: type) { return }
        if receiveKaraoke(payload, type: type) { return }
        if receiveAuracast(payload, type: type) { return }
        if receiveSpeakerOptimizer(payload, type: type) { return }
        if receiveLEAudioRestriction(payload, type: type) { return }
        if payload[0] == 0x07 {
            parseSupportFunctions(payload, type: type)
            return
        }
        if type == 0x0E {
            if receiveLEAudioCapabilities(payload) { return }
            if receiveLinkAutoSwitch(payload) { return }
            if receiveMicrophoneOperation(payload) { return }
            if receiveAdaptiveVolumeWithLimitation(payload) { return }
            if receiveWearingPosition(payload) { return }
            if receiveMusicHandover(payload) { return }
            let inventoryReport = payload.count >= 2 && [0x37, 0x39].contains(payload[0]) && payload[1] == multipoint.inventoryInquiryType
            let freshInventoryRead = inventoryReport && payload[0] == 0x37 && inventoryRead.map {
                $0.transmitted && !$0.timedOut && !$0.isObsolete && receivedAfter($0.transmissionOrdinal)
            } == true
            let previousSource = multipoint.selectedSource?.address
            let wasVerifyingSource = sourceTransition?.phase == .verifying
            let previousDeviceActionPhase = deviceActionTransition?.phase
            var receivedMultipoint = multipoint
            let updatedMultipoint = receivedMultipoint.update(payload)
            if multipoint != receivedMultipoint { multipoint = receivedMultipoint }
            if updatedMultipoint || (payload.count >= 2 && [0x37, 0x39].contains(payload[0]) && payload[1] == multipoint.inventoryInquiryType) {
                if updatedMultipoint { lastSyncDate = Date() }
                receiveMultipoint(payload)
                if previousSource != multipoint.selectedSource?.address {
                    invalidateSoundPressureReading()
                    playbackSourceGeneration += 1
                    playbackReadSequence = nil
                    pendingPlaybackRefresh = []
                    playbackFreshQueries = []
                    playback = SonyPlayback(supportedFunctions: supportedFunctions)
                }
                if previousSource != multipoint.selectedSource?.address
                    || (wasVerifyingSource && sourceTransition?.phase == .complete)
                    || (previousDeviceActionPhase != .complete && deviceActionTransition?.phase == .complete) {
                    if isReady, connectionTransition?.isFinished != false, multipointTransition?.isFinished != false,
                       sourceTransition?.isFinished != false, deviceActionTransition?.isFinished != false {
                        requestPlayback(.all)
                    }
                }
                if inventoryReport {
                    observeCodecInventory(fresh: updatedMultipoint && (freshInventoryRead || payload[0] == 0x39), readback: freshInventoryRead)
                }
                #if !ACOUPLET_PUBLIC_APIS_ONLY
                if updatedMultipoint, hasCurrentTable2Capabilities, isReady, isDeviceConnected, !multipoint.inventoryIsStale,
                   sourceTransition?.isFinished != false, deviceActionTransition?.isFinished != false,
                   payload[1] == multipoint.inventoryInquiryType,
                   payload[0] == 0x39 || (payload[0] == 0x37 && wasVerifyingSource && sourceTransition?.phase == .complete) {
                    let source = multipoint.selectedSource
                    musicSourceConfirmations.send(source?.isConnected == true ? source : nil)
                }
                #endif
                if updatedMultipoint, isReady, isDeviceConnected, !multipoint.inventoryIsStale,
                   sourceTransition?.isFinished != false, deviceActionTransition?.isFinished != false,
                   ((payload.count >= 2 && payload[0] == 0x39 && payload[1] == multipoint.inventoryInquiryType)
                    || (connectionTransition?.isFinished != false && multipointTransition?.isFinished != false)),
                   let source = multipoint.selectedSource, source.isConnected {
                    let changed = announcedAudioSourceAddress.map { $0 != source.address } ?? false
                    announcedAudioSourceAddress = source.address
                    if changed { audioSourceChanges.send(source) }
                }
                return
            }
            if receiveWearingStatus(payload) || receiveSoundPressure(payload) || receiveExposure(payload) || receiveVolumeProtection(payload) { return }
            var updatedUSBProtection = usbProtection
            if updatedUSBProtection.update(payload, frameType: type) {
                usbProtection = updatedUSBProtection
                return
            }
            receiveVoiceGuidance(payload)
            return
        }
        guard type == 0x0C else { return }
        if handleCommonConnection(payload) { return }
        if receiveLEAudioStandby(payload), payload.first != 0x49 { return }
        if payload.first == 0x99, receiveLEAudioStandbyAlert(payload) { return }
        if receiveEarpieceSelection(payload) || receiveEarTipFit(payload) || receiveHeadGesturePractice(payload) { return }
        var receivedEqualizer = equalizer
        if [0x51, 0x53, 0x55, 0x5B].contains(payload[0]), receivedEqualizer.update(payload) {
            if equalizer != receivedEqualizer { equalizer = receivedEqualizer }
            if equalizer.supportsULT {
                if let curve = equalizer.settings { customEqualizer = curve }
                if payload[0] == 0x55 { refreshEqualizer() }
            }
            lastSyncDate = Date()
            return
        }
        if connectionTransition?.isFinished == false, payload.count >= 2,
           payload[0] == 0x99 || payload[0] == 0x49
            || ((payload[0] == 0xE7 || payload[0] == 0xE9) && payload[1] == audioFeatures.connectionModeInquiryType) {
            let value = payload.prefix(payload[0] == 0x49 ? 3 : payload.count).map { String(format: "%02X", $0) }.joined(separator: " ")
            Self.logger.notice("Connection change RX; session=\(self.controlSession) length=\(payload.count) payload=\(value, privacy: .private) outstandingReadbacks=\(self.modeReadbacks.count)")
        }
        if payload.count >= 2, payload[0] == 0x11, payload[1] == 0x04,
           supportedFunctions.contains(0x14), receivedAfter(bluetoothLEIdentityReadOrdinal),
           let hash = SonyBLEIdentity.capabilityHash(from: payload) {
            bluetoothLEIdentityReadOrdinal = nil
            if (usesBluetoothLE && expectedBLEIdentity?.matches(hash: hash, peripheralIdentifier: controlPeripheralID) != true)
                || (connectionTransition?.isFinished == false && transitionHash != nil && hash != transitionHash)
                || (multipointTransition?.isFinished == false && multipointConnection?.hash != nil && hash != multipointConnection?.hash) {
                let issue = String(localized: "The connected device did not match the selected headphones.")
                bluetoothLEDiagnosticError = nil
                bluetoothLEError = issue
                fail(issue)
                return
            }
            bluetoothLEHash = hash
            #if !ACOUPLET_PUBLIC_APIS_ONLY
            let primaryDevice = [device, transitionDevice].compactMap { $0 }.first {
                Self.normalizedAddress($0.addressString ?? "") == address
            }
            #endif
            let previousIdentity = savedIdentity.flatMap { $0.classicAddress == address ? $0 : nil }
            let pairedPeripheralIdentifier: UUID?
            if usesBluetoothLE, case .paired(let identifier) = expectedBLEIdentity {
                pairedPeripheralIdentifier = identifier
            } else {
                pairedPeripheralIdentifier = nil
            }
            #if ACOUPLET_PUBLIC_APIS_ONLY
            let peripheralIdentifier = pairedPeripheralIdentifier ?? previousIdentity?.peripheralIdentifier
            #else
            let peripheralIdentifier = primaryDevice.flatMap(SonyBLEIdentity.classicPeripheralIdentifier)
                ?? pairedPeripheralIdentifier ?? previousIdentity?.peripheralIdentifier
            #endif
            let blePeripheralIdentifier = usesBluetoothLE ? controlPeripheralID
                : previousIdentity.flatMap { $0.hash == hash && $0.model == deviceModel ? $0.blePeripheralIdentifier : nil }
            if let identityDefaults, let identity = SonyBLEIdentity.VerifiedDevice(
                classicAddress: address, model: deviceModel, hash: hash,
                peripheralIdentifier: peripheralIdentifier, blePeripheralIdentifier: blePeripheralIdentifier
            ) {
                savedIdentity = identity
                SonyBLEIdentity.save(identity, in: identityDefaults)
                #if !ACOUPLET_PUBLIC_APIS_ONLY
                if let primaryDevice, primaryDevice.isPaired(),
                   let identifier = SonyBLEIdentity.classicPeripheralIdentifier(for: primaryDevice) {
                    nativeAppearanceRefresh?.start(identity: identity, canonicalIdentifier: identifier)
                }
                #endif
            }
            if stage == .bleIdentity { beginControlSync() }
            return
        }
        if let alert = SonyVoiceAssistantSideAlert(payload: payload) {
            receiveVoiceAssistantSideAlert(alert)
            return
        }
        if let alert = SonyConnectionAlert(payload: payload) {
            if alert.isAdaptiveVolumeCaution {
                let setting = Setting.adaptiveVolumeWithLimitation
                if adaptiveVolumeWithLimitation.isSupported, hasCurrentTable2Capabilities, !adaptiveVolumeCautionSeen,
                   pendingChanges[setting] == [0], settingTimeouts[setting] != nil,
                   receivedAfter(settingTransmissionOrdinals[setting]),
                   alert.actionType == .confirmationOnly || alert.availableActions.contains(.positive) {
                    adaptiveVolumeCautionSeen = true
                    settingTimeouts.removeValue(forKey: setting)?.cancel()
                    settingRefreshes.removeValue(forKey: setting)?.cancel()
                    let key: [UInt8] = [0x0E] + SonyAdaptiveVolumeWithLimitation.parameterQuery
                    if systemReads[key]?.transmitted == true { systemReads[key]?.isObsolete = true }
                    adaptiveVolumeCaution = alert
                }
                return
            }
            if alert.isTurnKeyEqualizerImport {
                if equalizer.turnKey.supportsImport, pendingChanges[.turnKeyEQ] == [0x32], turnKeyImportReply == nil,
                   receivedAfter(settingTransmissionOrdinals[.turnKeyEQ]), !alert.availableActions.isEmpty {
                    turnKeyImportAlert = alert
                    if turnKeyImportJudged { settingTimeouts.removeValue(forKey: .turnKeyEQ)?.cancel() }
                }
                return
            }
            if equalizer.turnKey.isDeletionAlert(alert) {
                refreshTurnKeyEqualizer()
                return
            }
            var updatedUSBProtection = usbProtection
            if updatedUSBProtection.receiveCaution(alert) {
                usbProtection = updatedUSBProtection
                return
            }
            let lightingSetting = Setting.speakerLighting(.mode)
            if alert.isLightingModeChange, !lightingModeAlertSeen, !alert.availableActions.isEmpty,
               speakerLighting.modeExclusiveFunctions.contains(0), settingTimeouts[lightingSetting] != nil,
               receivedAfter(settingTransmissionOrdinals[lightingSetting]) {
                lightingModeAlertSeen = true
                settingTimeouts.removeValue(forKey: lightingSetting)?.cancel()
                settingRefreshes.removeValue(forKey: lightingSetting)?.cancel()
                let query = SonySpeakerLighting.Parameter.mode.query
                if lightingReads[query]?.transmitted == true { lightingReads[query]?.isObsolete = true }
                lightingModeAlert = alert
                return
            }
            if alert.isBluetoothStandbyChange, let change = bluetoothStandbyChange, !change.receivedAlert,
               change.requestID == settingRequests[.bluetoothStandby], change.session == controlSession,
               pendingChanges[.bluetoothStandby] == [1], settingTimeouts[.bluetoothStandby] != nil,
               receivedAfter(settingTransmissionOrdinals[.bluetoothStandby]),
               alert.actionType == .confirmationOnly || !alert.availableActions.isEmpty {
                bluetoothStandbyChange?.receivedAlert = true
                bluetoothStandbyChange?.confirmationID = nil
                settingTimeouts.removeValue(forKey: .bluetoothStandby)?.cancel()
                settingRefreshes.removeValue(forKey: .bluetoothStandby)?.cancel()
                let key: [UInt8] = [0x0C, 0x26, 0x0D]
                if powerReads[key]?.transmitted == true, receivedAfter(powerReads[key]?.transmissionOrdinal) { powerReads[key]?.isObsolete = true }
                bluetoothStandbyAlert = alert
                return
            }
            if settingTimeouts[.stamina] != nil, receivedAfter(settingTransmissionOrdinals[.stamina]),
               let reply = staminaChange?.receiveAlert(alert, requestID: settingRequests[.stamina], session: controlSession) {
                settingTimeouts.removeValue(forKey: .stamina)?.cancel()
                settingRefreshes.removeValue(forKey: .stamina)?.cancel()
                let key: [UInt8] = [0x0C, 0x26, 0x0E]
                if powerReads[key]?.transmitted == true, receivedAfter(powerReads[key]?.transmissionOrdinal) { powerReads[key]?.isObsolete = true }
                send(reply)
                return
            }
            if alert.isMultipointChange || multipointTransition?.isFinished == false {
                Self.logger.notice("Multipoint alert; session=\(self.controlSession) format=\(alert.format.rawValue) message=\(alert.messageID) action=\(String(describing: alert.actionType), privacy: .public) phase=\(self.multipointTransition?.diagnosticPhase ?? "none", privacy: .public)")
            }
            lastConnectionAlert = alert
            lastSyncDate = Date()
            if multipointTransition?.receiveAlert(alert, session: controlSession) == true {
                multipointReadbacks = multipointReadbacks.map { ($0.slot, nil, $0.transmissionOrdinal) }
                advanceMultipointTransition()
            }
            if connectionTransition?.receiveAlert(alert, session: controlSession) == true {
                Self.logger.notice("Connection change alert accepted; session=\(self.controlSession) message=\(alert.messageID, format: .hex)")
                modeReadbacks = modeReadbacks.map { (nil, $0.transmissionOrdinal) }
                updateConnectionModeTimeout()
            }
            return
        }
        if handleMultipointDirective(payload) || handleConnectionDirective(payload) { return }
        if type == 0x0C, audioFeatures.supportsCodecStatus, payload.count >= 2,
           [0x13, 0x15].contains(payload[0]), payload[1] == 0x02 {
            observeCodecReport(payload)
        }
        var receivedAudioFeatures = audioFeatures
        if receivedAudioFeatures.update(payload) {
            let dseeQuery = audioFeatures.dseeParameterQuery
            let query: [UInt8]? = switch (payload[0], payload[1]) {
            case (0x13, 0x03): SonyAudioFeatures.upscalingQueryPayload
            case (0xE1, _), (0xE3, _), (0xE7, _): [payload[0] - 1, payload[1]]
            default: nil
            }
            let connectionModeRead = payload[0] == 0xE7 && payload[1] == audioFeatures.connectionModeInquiryType
            let audioRead = query.flatMap { systemReads[$0] }
            let dseeRead = query == dseeQuery ? audioRead : nil
            let soundLeakageParameter = payload[1] == SonySoundLeakageReduction.inquiry && (payload[0] == 0xE7 || payload[0] == 0xE9)
            let voiceContentsParameter = payload[1] == SonyVoiceContents.inquiry && (payload[0] == 0xE7 || payload[0] == 0xE9)
            let upmix = SonyUpmix.Variant(rawValue: payload[1]).flatMap { receivedAudioFeatures.upmix[$0] }
            let upmixSetting = upmix.map { Setting.upmix($0.variant) }
            let backgroundMusic = [0xE1, 0xE3, 0xE5, 0xE7, 0xE9].contains(payload[0])
                && payload[1] == receivedAudioFeatures.backgroundMusic?.inquiry ? receivedAudioFeatures.backgroundMusic : nil
            let listeningModeAssignments = payload[1] == SonyListeningModeAssignments.inquiry ? receivedAudioFeatures.listeningModeAssignments : nil
            let listeningParameter = payload[0] == 0xE7 || payload[0] == 0xE9
            let known: Bool = switch (payload[0], payload[1]) {
            case (_, _) where upmix != nil || backgroundMusic != nil || listeningModeAssignments != nil: true
            case (_, SonyVoiceContents.inquiry): true
            case (0xE1, let inquiry) where inquiry == audioFeatures.dseeInquiry: receivedAudioFeatures.dseeType != nil
            case (0xE1, SonySoundLeakageReduction.inquiry): receivedAudioFeatures.soundLeakageReduction?.exclusions != nil
            case (0xE1, _): receivedAudioFeatures.supportedConnectionModes != nil
            case (0xE3, let inquiry) where inquiry == audioFeatures.dseeInquiry: receivedAudioFeatures.dseeAvailable != nil
            case (0xE3, SonySoundLeakageReduction.inquiry): receivedAudioFeatures.soundLeakageReduction?.available != nil
            case (0xE3, _): receivedAudioFeatures.connectionModeAvailable != nil
                && (payload[1] == 0 || receivedAudioFeatures.connectionModeLDACAvailable != nil)
            case (0xE7, let inquiry) where inquiry == audioFeatures.dseeInquiry: receivedAudioFeatures.dseeMode?.sonyValue != nil
            case (0xE7, SonySoundLeakageReduction.inquiry): receivedAudioFeatures.soundLeakageReduction?.enabled != nil
            case (0xE7, _): receivedAudioFeatures.connectionMode?.sonyValue != nil
            default: true
            }
            if let query, !connectionModeRead {
                guard let audioRead, audioRead.transmitted, receivedAfter(audioRead.transmissionOrdinal) else { return }
                if known { systemReads.removeValue(forKey: query)?.timeout?.cancel() }
                if audioRead.timedOut || audioRead.isObsolete
                    || ((query == dseeQuery && unconfirmedChanges[.dsee] != nil
                        || soundLeakageParameter && unconfirmedChanges[.soundLeakageReduction] != nil
                        || voiceContentsParameter && unconfirmedChanges[.voiceContents] != nil
                        || listeningParameter && (upmixSetting.map { unconfirmedChanges[$0] != nil } == true
                            || backgroundMusic != nil && unconfirmedChanges[.backgroundMusic] != nil
                            || listeningModeAssignments != nil && unconfirmedChanges[.listeningModeAssignments] != nil))
                        && audioRead.requestID == nil && !audioRead.resolvesUnconfirmed) {
                    if known { send(query) }
                    return
                }
            } else if [0xE5, 0xE9].contains(payload[0]) || payload.starts(with: [0x15, 0x03]) {
                let previousQuery: [UInt8] = [payload[0] - 3, payload[1]]
                if systemReads[previousQuery]?.transmitted == true, receivedAfter(systemReads[previousQuery]?.transmissionOrdinal) {
                    systemReads[previousQuery]?.isObsolete = true
                }
            }
            let previousConnection = (leftConnected, rightConnected)
            if audioFeatures != receivedAudioFeatures { audioFeatures = receivedAudioFeatures }
            lastSyncDate = Date()
            if (payload[0] == 0x13 || payload[0] == 0x15), payload[1] == 0x01 {
                updateConnectionStatus(previousLeft: previousConnection.0, previousRight: previousConnection.1)
            }
            if let dseeQuery, (payload[0] == 0xE7 || payload[0] == 0xE9), payload[1] == audioFeatures.dseeInquiry {
                let confirmsRead = (dseeRead?.requestID != nil && dseeRead?.requestID == settingRequests[.dsee])
                    || (settingRequests[.dsee] == nil && (dseeRead?.requestID != nil || dseeRead?.resolvesUnconfirmed == true))
                if let value = audioFeatures.dseeMode?.sonyValue, receivedAfter(settingTransmissionOrdinals[.dsee]),
                   payload[0] == 0xE9 || confirmsRead {
                    confirmSetting(.dsee, value: [value])
                    unconfirmedChanges[.dsee] = nil
                }
                if payload[0] == 0xE7, pendingChanges[.dsee] != nil, dseeRead?.requestID != settingRequests[.dsee] {
                    send(dseeQuery)
                }
            }
            if soundLeakageParameter, let enabled = audioFeatures.soundLeakageReduction?.enabled {
                let setting = Setting.soundLeakageReduction
                let confirmsRead = audioRead?.requestID != nil && audioRead?.requestID == settingRequests[setting]
                    || settingRequests[setting] == nil && (audioRead?.requestID != nil || audioRead?.resolvesUnconfirmed == true)
                if receivedAfter(settingTransmissionOrdinals[setting]), payload[0] == 0xE9 || confirmsRead {
                    confirmSetting(setting, value: [enabled ? 0 : 1])
                    unconfirmedChanges[setting] = nil
                }
                if payload[0] == 0xE7, pendingChanges[setting] != nil, audioRead?.requestID != settingRequests[setting] {
                    send(SonySoundLeakageReduction.parameterQuery)
                }
            }
            if payload[1] == SonyVoiceContents.inquiry {
                let setting = Setting.voiceContents
                clearSystemReadError(setting)
                if voiceContentsParameter, let enabled = audioFeatures.voiceContents?.enabled {
                    let confirmsRead = audioRead?.requestID != nil && audioRead?.requestID == settingRequests[setting]
                        || settingRequests[setting] == nil && audioRead?.resolvesUnconfirmed == true
                    if receivedAfter(settingTransmissionOrdinals[setting]), payload[0] == 0xE9 || confirmsRead {
                        confirmSetting(setting, value: [enabled ? 0 : 1])
                        unconfirmedChanges[setting] = nil
                    }
                    if payload[0] == 0xE7, pendingChanges[setting] != nil, audioRead?.requestID != settingRequests[setting] {
                        send(SonyVoiceContents.parameterQuery)
                    }
                }
            }
            if let upmix, let setting = upmixSetting {
                clearSystemReadError(setting)
                if listeningParameter {
                    let confirmsRead = audioRead?.requestID != nil && audioRead?.requestID == settingRequests[setting]
                        || settingRequests[setting] == nil && audioRead?.resolvesUnconfirmed == true
                    if receivedAfter(settingTransmissionOrdinals[setting]), payload[0] == 0xE9 || confirmsRead {
                        confirmSetting(setting, value: upmix.parameterValue)
                        unconfirmedChanges[setting] = nil
                    }
                    if payload[0] == 0xE7, pendingChanges[setting] != nil, audioRead?.requestID != settingRequests[setting] {
                        send(upmix.variant.parameterQuery)
                    }
                }
            }
            if let backgroundMusic {
                let setting = Setting.backgroundMusic
                clearSystemReadError(setting)
                if listeningParameter {
                    let confirmsRead = audioRead?.requestID != nil && audioRead?.requestID == settingRequests[setting]
                        || settingRequests[setting] == nil && audioRead?.resolvesUnconfirmed == true
                    if receivedAfter(settingTransmissionOrdinals[setting]), payload[0] == 0xE9 || confirmsRead {
                        confirmSetting(setting, value: backgroundMusic.parameterValue)
                        unconfirmedChanges[setting] = nil
                    }
                    if payload[0] == 0xE7, pendingChanges[setting] != nil, audioRead?.requestID != settingRequests[setting] {
                        send(backgroundMusic.parameterQuery)
                    }
                }
            }
            if let listeningModeAssignments {
                let setting = Setting.listeningModeAssignments
                clearSystemReadError(setting)
                if listeningParameter {
                    let confirmsRead = audioRead?.requestID != nil && audioRead?.requestID == settingRequests[setting]
                        || settingRequests[setting] == nil && audioRead?.resolvesUnconfirmed == true
                    if receivedAfter(settingTransmissionOrdinals[setting]), payload[0] == 0xE9 || confirmsRead {
                        confirmSetting(setting, value: listeningModeAssignments.parameterValue)
                        unconfirmedChanges[setting] = nil
                    }
                    if payload[0] == 0xE7, pendingChanges[setting] != nil, audioRead?.requestID != settingRequests[setting] {
                        send(SonyListeningModeAssignments.parameterQuery)
                    }
                }
            }
            if connectionModeRead,
               let read = modeReadbacks.first, receivedAfter(read.transmissionOrdinal) {
                let request = modeReadbacks.removeFirst().request
                if request != nil, request == connectionRequestID, let mode = audioFeatures.connectionMode {
                    connectionTransition?.receiveReadback(mode, session: controlSession)
                    updateConnectionModeTimeout()
                }
                if let query, known, initialFeatureReads?.transmissionOrdinal == read.transmissionOrdinal {
                    receiveInitialFeatureRead(query)
                }
            } else if payload[0] == 0xE9, payload[1] == audioFeatures.connectionModeInquiryType,
                      receivedAfter(connectionTransmissionOrdinal),
                      let mode = audioFeatures.connectionMode, let stream = audioFeatures.lastConnectionModeSwitchingStream {
                if connectionTransition?.receiveNotification(mode, stream: stream, session: controlSession) == true {
                    updateConnectionModeTimeout()
                }
            }
            if let query, known, !connectionModeRead { receiveInitialFeatureRead(query) }
            return
        }
        if receiveTouchAssignments(payload) { return }
        if receiveSystemFeatures(payload) { return }
        if receiveGeneralSetting(payload) { return }
        var receivedSystemFeatures = systemFeatures
        let updatedSystemFeatures = receivedSystemFeatures.update(payload)
        if systemFeatures != receivedSystemFeatures { systemFeatures = receivedSystemFeatures }
        if updatedSystemFeatures || (payload.count >= 2 && payload[0] == 0xD7 && payload[1] == multipointTransition?.slot) {
            if updatedSystemFeatures { lastSyncDate = Date() }
            receiveMultipointSetting(payload)
            return
        }
        switch (payload[0], stage) {
        case (0x01, .protocolInfo):
            let reply = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
            guard let info = SonyProtocolInfo(payload: payload) else {
                Self.logger.error("Unrecognized protocol info reply=\(reply, privacy: .public)")
                return
            }
            Self.logger.info("Protocol info; generation=\(info.generation.rawValue, privacy: .public) version=\(String(format: "0x%X", info.version), privacy: .public) reply=\(reply, privacy: .public)")
            protocolInformation = info
            protocolVersion = info.version
            recordDiagnostic("protocol=\(controlProtocol); version=\(String(format: "%08X", info.version))")
            guard info.supportsTable1, info.generation != .v1 || !usesBluetoothLE else {
                rejectUnsupportedProtocol(info.generation == .v1
                    ? String(localized: "These headphones need a Bluetooth Classic connection for their controls.")
                    : String(localized: "Acouplet does not support this device’s control protocol."))
                return
            }
            if info.generation == .v1 {
                supportedFunctions = []
                supportedFunctions2 = []
                availableNoiseModes = []
                equalizer = SonyEqualizer()
                audioFeatures = SonyAudioFeatures()
                systemFeatures = SonySystemFeatures()
                powerFeatures = SonyPowerFeatures()
                playback = SonyPlayback(generation: .v1)
                touchAssignments = SonyTouchAssignments()
                voiceGuidance = SonyVoiceGuidance()
                soundPressure = SonySoundPressure()
                volumeProtection = SonyVolumeProtection()
                usbProtection = SonyUSBProtection()
                earTipFit = SonyEarTipFit()
                headGesturePractice = SonyHeadGesturePractice()
                multipoint = SonyMultipoint()
                linkAutoSwitch = SonyLinkAutoSwitch()
                microphoneOperation = SonyMicrophoneOperation()
                adaptiveVolumeWithLimitation = SonyAdaptiveVolumeWithLimitation()
                resetWearingPosition()
                leAudioRestrictions = SonyLEAudioRestrictions()
            }
            supportsTable2 = info.supportsTable2
            stage = .supportFunctions
            send([0x04, 0x01])
            send([0x04, 0x03])
            send([0x06, 0x00])
        case (0x61, _), (0x63, _), (0x65, _):
            guard let inquiry = noiseControl?.inquiryType, payload.count >= 2, payload[1] == inquiry else { return }
            var receivedNoiseControl = noiseControl
            receivedNoiseControl?.update(payload)
            if payload[0] != 0x65 {
                let query: [UInt8] = [payload[0] - 1, payload[1]]
                if let timeout = noiseReadTimeouts[query], timeout.work == nil { return }
                guard let ordinal = noiseMetadataReads[query], ordinal > 0, receivedAfter(ordinal) else { return }
                let known = payload[0] == 0x61 ? receivedNoiseControl?.capabilities != nil : receivedNoiseControl?.available != nil
                guard known else {
                    if payload[0] != 0x63 || !noiseAvailabilityReadObsolete { noiseControl = receivedNoiseControl }
                    return
                }
                noiseMetadataReads[query] = nil
                noiseReadTimeouts.removeValue(forKey: query)?.work?.cancel()
                if payload[0] == 0x63, noiseAvailabilityReadObsolete {
                    noiseAvailabilityReadObsolete = false
                    send(query)
                    return
                }
            } else if let ordinal = noiseMetadataReads[[0x62, inquiry]], ordinal > 0, receivedAfter(ordinal) {
                noiseAvailabilityReadObsolete = true
            }
            noiseControl = receivedNoiseControl
            availableNoiseModes = noiseControl?.supportedModes ?? []
            if payload[0] != 0x65 { receiveNoiseControlRead([payload[0] - 1, inquiry]) }
            if noiseControlReadSequence == nil, noiseControl?.capabilities != nil, noiseControl?.available != nil,
               stage == .noiseControl || (noiseControl?.available == true && noiseControl?.state == nil) {
                send([0x66, inquiry])
            }
        case (0x67, _), (0x69, _):
            parseNoiseControl(payload)
        case (0x23, _), (0x25, _):
            parseBattery(payload)
        case (0x57, _), (0x59, _):
            parseEqualizer(payload)
        case (0x05, _):
            parseFirmware(payload)
        default:
            break
        }
    }

    private func receiveGeneralSetting(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, [0xD1, 0xD3, 0xD5, 0xD7, 0xD9].contains(payload[0]) else { return false }
        if payload[0] == 0xD1 {
            let query: [UInt8] = [0xD0, payload[1], 1]
            guard let read = systemReads[query], read.transmitted, receivedAfter(read.transmissionOrdinal) else { return true }
            var features = systemFeatures
            guard features.update(payload) else { return true }
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if read.timedOut {
                if systemFeatures.queryPayloads.contains(query) { send(query) }
                return true
            }
            let previousSlot = systemFeatures.sidetoneSlot
            if previousSlot != features.sidetoneSlot {
                if pendingChanges[.sidetone] != nil || unconfirmedChanges[.sidetone] != nil {
                    fail(String(localized: "Sidetone controls changed before the change was confirmed."))
                    return true
                }
                if let previousSlot {
                    for oldQuery: [UInt8] in [[0xD2, previousSlot], [0xD6, previousSlot]] where systemReads[oldQuery] != nil {
                        systemReads[oldQuery]?.isObsolete = true
                        systemReads[oldQuery]?.isRetiredSidetoneRead = true
                    }
                }
            }
            systemFeatures = features
            lastSyncDate = Date()
            receiveMultipointSetting(payload)
            if isReady {
                if let slot = systemFeatures.sidetoneSlot, slot == payload[1] || slot != previousSlot {
                    send([0xD2, slot])
                    send([0xD6, slot])
                }
                if payload[1] == systemFeatures.multipointSlot {
                    send([0xD2, payload[1]])
                    send([0xD6, payload[1]])
                }
            }
            return true
        }
        let query: [UInt8]? = [0xD3, 0xD7].contains(payload[0]) ? [payload[0] - 1, payload[1]] : nil
        let read = query.flatMap { systemReads[$0] }
        if payload[1] == systemFeatures.multipointSlot, query == nil || read == nil { return false }
        if query != nil, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        if let query, read?.isRetiredSidetoneRead == true {
            let known = payload[0] == 0xD3 ? payload.count == 3 && payload[2] <= 1
                : payload.count == 4 && payload[2] == 0 && payload[3] <= 1
            guard known else { return true }
            systemReads.removeValue(forKey: query)?.timeout?.cancel()
            if systemFeatures.queryPayloads.contains(query) { send(query) }
            return true
        }
        var features = systemFeatures
        guard features.update(payload) else { return true }
        let isParameter = payload[0] == 0xD7 || payload[0] == 0xD9
        let known = isParameter ? features.sidetone?.enabled != nil : features.sidetone?.available != nil
        if let query {
            if known { systemReads.removeValue(forKey: query)?.timeout?.cancel() }
        } else {
            let oldQuery: [UInt8] = [payload[0] - 3, payload[1]]
            if systemReads[oldQuery]?.transmitted == true, receivedAfter(systemReads[oldQuery]?.transmissionOrdinal) { systemReads[oldQuery]?.isObsolete = true }
        }
        if read?.timedOut == true {
            if known, let query { send(query) }
            return true
        }
        if let read, read.isObsolete || (isParameter && unconfirmedChanges[.sidetone] != nil
            && read.requestID == nil && !read.resolvesUnconfirmed) {
            if known, isParameter, let query, pendingChanges[.sidetone] != nil || unconfirmedChanges[.sidetone] != nil { send(query) }
            return true
        }
        systemFeatures = features
        lastSyncDate = Date()
        if known { clearSystemReadError(read?.errorSetting ?? .sidetone) }
        guard known, isParameter, payload[1] == systemFeatures.sidetoneSlot else { return true }
        if query == nil || (read?.requestID != nil && read?.requestID == settingRequests[.sidetone]) {
            confirmSetting(.sidetone, value: settingValue(payload, setting: .sidetone))
        }
        if receivedAfter(settingTransmissionOrdinals[.sidetone]), unconfirmedChanges[.sidetone] != nil, query == nil || read?.requestID != nil || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[.sidetone] = nil
            settingErrors[.sidetone] = nil
        }
        if let query, pendingChanges[.sidetone] != nil, read?.requestID != settingRequests[.sidetone] { send(query) }
        return true
    }

    private func receiveSystemFeatures(_ payload: [UInt8]) -> Bool {
        let isLegacy = protocolInformation?.generation == .v1
        guard payload.count >= 2 else { return false }
        let feature = systemFeature(inquiry: payload[1])
        let isVoiceAssistant = !isLegacy && systemFeatures.voiceAssistant != nil && payload[1] == 0x04
            && [0xF1, 0xF3, 0xF5, 0xF7, 0xF9].contains(payload[0])
        let isCallSettings = systemFeatures.callSettings != nil && payload[1] == SonyCallSettings.inquiry
            && [0xF1, 0xF3, 0xF5, 0xF7, 0xF9].contains(payload[0])
        let isAutomaticPowerOff = payload[1] == automaticPowerOff?.inquiryType
            && (isLegacy ? [0xF1, 0xF3, 0xF5, 0xF7, 0xF9] : [0x21, 0x23, 0x25, 0x27, 0x29]).contains(payload[0])
        guard isVoiceAssistant || isAutomaticPowerOff || isCallSettings || (feature != nil && ((isLegacy && payload[0] == 0xF1)
            || [0xF3, 0xF5, 0xF7, 0xF9].contains(payload[0])
            || (feature == .speakToChat && [0xF1, 0xFB, 0xFD].contains(payload[0])))) else { return false }
        let query: [UInt8]? = [0x21, 0x23, 0x27, 0xF1, 0xF3, 0xF7, 0xFB].contains(payload[0]) ? [payload[0] - 1, payload[1]] : nil
        let read = query.flatMap { systemReads[$0] }
        if query != nil, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var features = systemFeatures
        var controls = legacyControls
        let legacyOnOff = systemFeatures.legacyOnOffFeature(inquiry: payload[1])
        let updatesLegacyControls = isLegacy && feature != .speakToChat && legacyOnOff == nil
        if updatesLegacyControls {
            guard controls?.update(payload) == true else { return true }
        } else {
            guard features.update(payload) else { return true }
        }
        let powerOff = isLegacy ? controls?.automaticPowerOff : features.automaticPowerOff
        let state = updatesLegacyControls ? controls?.wearingControl.state : feature.flatMap { features[$0] }
        let setting = systemReadSetting([payload[0] - (query == nil ? 3 : 1), payload[1]])
        let known: Bool
        if isCallSettings {
            known = true
        } else if isVoiceAssistant {
            switch payload[0] {
            case 0xF1: known = features.voiceAssistant?.hasKnownCapability == true
            case 0xF3, 0xF5: known = features.voiceAssistant?.available != nil
            default: known = features.voiceAssistant?.hasKnownParameter == true
            }
        } else if isAutomaticPowerOff {
            switch payload[0] {
            case 0x21, 0xF1: known = true
            case 0x23, 0x25, 0xF3, 0xF5: known = powerOff?.available != nil
            default: known = powerOff?.hasKnownParameter == true
            }
        } else {
            switch payload[0] {
            case 0xF1:
                if let legacyOnOff { known = features.hasLegacyOnOffCapability(legacyOnOff) }
                else if feature == .speakToChat { known = features.speakToChatOptions?.hasKnownCapability == true }
                else { known = controls?.wearingControl.settingType == 0 }
            case 0xF3, 0xF5:
                known = state?.available != nil && state?.isVisible != nil
            case 0xF7, 0xF9:
                known = state?.enabled != nil
            default:
                known = features.speakToChatOptions?.hasKnownParameters == true
            }
        }
        if let query {
            if known { systemReads.removeValue(forKey: query)?.timeout?.cancel() }
        } else {
            let previousQuery: [UInt8] = [payload[0] - 3, payload[1]]
            if systemReads[previousQuery]?.transmitted == true, receivedAfter(systemReads[previousQuery]?.transmissionOrdinal) { systemReads[previousQuery]?.isObsolete = true }
        }
        if isVoiceAssistant, [0xF7, 0xF9].contains(payload[0]), voiceAssistantSideAlert != nil || voiceAssistantSideReply != nil {
            return true
        }
        if read?.timedOut == true {
            if known, let query { send(query) }
            return true
        }
        if let read, read.isObsolete || (setting.map { unconfirmedChanges[$0] != nil } == true
            && read.requestID == nil && !read.resolvesUnconfirmed) {
            if known, let query, initialFeatureReads?.currentQuery == query
                || (isVoiceAssistant && voiceAssistantSideAlertSeen)
                || setting.map({ pendingChanges[$0] != nil || unconfirmedChanges[$0] != nil }) == true { send(query) }
            return true
        }
        if updatesLegacyControls { legacyControls = controls }
        else { systemFeatures = features }
        lastSyncDate = Date()
        if known { clearSystemReadError(read?.errorSetting ?? setting) }
        if isPracticingHeadGestures, systemFeatures[.headGestures]?.available == false {
            headGesturePracticeTransition?.unavailable()
            advanceHeadGesturePractice()
        }
        if let query, known { receiveInitialFeatureRead(query) }
        guard known, let setting else { return true }
        let value = settingValue(payload, setting: setting)
        if query == nil || (read?.requestID != nil && read?.requestID == settingRequests[setting]) {
            confirmSetting(setting, value: value)
        }
        if receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil, query == nil || read?.requestID != nil || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if let query, pendingChanges[setting] != nil, read?.requestID != settingRequests[setting] { send(query) }
        return true
    }

    private func receiveTouchAssignments(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[1] == touchAssignments.inquiryType,
              [0xF1, 0xF3, 0xF5, 0xF7, 0xF9, 0xFB, 0xFD].contains(payload[0]) else { return false }
        let query: [UInt8]? = [0xF1, 0xF3, 0xF7, 0xFB].contains(payload[0]) ? [payload[0] - 1, payload[1]] : nil
        let read = query.flatMap { systemReads[$0] }
        if query != nil, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        var assignments = touchAssignments
        guard assignments.update(payload) else { return true }
        let known: Bool
        if assignments.generation == .v1 {
            known = switch payload[0] {
            case 0xF1: assignments.hasKnownCapability
            case 0xF3, 0xF5: assignments.hasKnownStatus
            case 0xF7, 0xF9: assignments.hasKnownSelection
            default: true
            }
        } else {
            known = true
        }
        if let query {
            if known { systemReads.removeValue(forKey: query)?.timeout?.cancel() }
        } else {
            let previousQuery: [UInt8] = [payload[0] - 3, payload[1]]
            if systemReads[previousQuery]?.transmitted == true, receivedAfter(systemReads[previousQuery]?.transmissionOrdinal) { systemReads[previousQuery]?.isObsolete = true }
        }
        let setting: Setting? = [0xF7, 0xF9].contains(payload[0]) ? .touchAssignments
            : [0xFB, 0xFD].contains(payload[0]) ? .touchCustomActions : nil
        if read?.timedOut == true {
            if known, let query { send(query) }
            return true
        }
        if let read, read.isObsolete || (setting.map { unconfirmedChanges[$0] != nil } == true
            && read.requestID == nil && !read.resolvesUnconfirmed) {
            if known, let query, initialFeatureReads?.currentQuery == query
                || setting.map({ pendingChanges[$0] != nil || unconfirmedChanges[$0] != nil }) == true { send(query) }
            return true
        }
        touchAssignments = assignments
        lastSyncDate = Date()
        if known { clearSystemReadError(read?.errorSetting ?? setting) }
        if payload[0] == 0xF1, assignments.queryPayloads.contains([0xFA, payload[1]]) {
            if initialFeatureReads?.contains([0xF0, payload[1]]) == true { initialFeatureReads?.append([0xFA, payload[1]]) }
            else { send([0xFA, payload[1]]) }
        }
        if let query, known { receiveInitialFeatureRead(query) }
        guard known, let setting else { return true }
        let value: [UInt8]?
        if setting == .touchAssignments {
            if let keys = assignments.keys, let selected = assignments.selectedPresets, keys.count == selected.count,
               zip(keys, selected).allSatisfy({ key, preset in key.presets.filter { $0.preset == preset }.count == 1 }) {
                value = Array(payload.dropFirst())
            } else {
                value = nil
            }
        } else if let expected = pendingChanges[setting] ?? unconfirmedChanges[setting], expected.count == 3,
                  let function = assignments.reportedFunction(preset: expected[0], action: expected[1]),
                  assignments.keys?.contains(where: { key in
                      key.presets.contains { preset in
                          preset.preset == expected[0] && preset.customizableActions.contains {
                              $0.action == expected[1] && $0.functions.contains(function)
                          }
                      }
                  }) == true {
            value = [expected[0], expected[1], function]
        } else {
            value = nil
        }
        if query == nil || (read?.requestID != nil && read?.requestID == settingRequests[setting]) {
            confirmSetting(setting, value: value)
        }
        if value != nil, receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil,
           query == nil || read?.requestID != nil || read?.resolvesUnconfirmed == true {
            unconfirmedChanges[setting] = nil
            settingErrors[setting] = nil
        }
        if let query, pendingChanges[setting] != nil, read?.requestID != settingRequests[setting] { send(query) }
        return true
    }

    private func rejectUnsupportedProtocol(_ message: String) {
        let info = protocolInformation
        let identity = deviceInformation
        closeSonyLink()
        protocolInformation = info
        protocolVersion = info?.version
        deviceInformation = identity
        stage = .unsupported
        linkState = .failed(message)
        lastErrorMessage = message
    }

    private func receiveLegacySoundEffect(_ payload: [UInt8]) -> Bool {
        guard [0x41, 0x43, 0x45, 0x47, 0x49].contains(payload[0]),
              let kind = SonyLegacySoundEffect.Kind(rawValue: payload[1]) else { return false }
        var effect = legacySoundEffect(kind)
        let query: [UInt8]? = switch payload[0] {
        case 0x41: effect.capabilityQuery
        case 0x43: effect.statusQuery
        case 0x47: effect.parameterQuery
        default: nil
        }
        if let query, !receivedAfter(legacyReads[query]) { return true }
        guard effect.update(payload) else { return true }
        let read = query.flatMap { legacySoundEffectReads[$0] }
        if let query {
            legacyReads.removeValue(forKey: query)
            legacySoundEffectReads[query] = nil
            if let timeout = legacySoundEffectReadTimeouts.removeValue(forKey: query) {
                timeout.work?.cancel()
                if timeout.work == nil {
                    if legacySoundEffect(kind).queryPayloads.contains(query) { send(query) }
                    return true
                }
            }
        }
        if payload[0] == 0x45, receivedAfter(legacySoundEffectReads[effect.statusQuery]?.transmissionOrdinal) {
            legacySoundEffectReads[effect.statusQuery]?.isObsolete = true
        }
        if payload[0] == 0x49, receivedAfter(legacySoundEffectReads[effect.parameterQuery]?.transmissionOrdinal) {
            legacySoundEffectReads[effect.parameterQuery]?.isObsolete = true
        }
        let setting = Setting.legacySoundEffect(kind)
        let predatesUnconfirmedChange = payload[0] == 0x47 && unconfirmedChanges[setting] != nil
            && read?.requestID == nil && read?.resolvesUnconfirmed != true
        if read?.isObsolete != true, !predatesUnconfirmedChange {
            if kind == .surround { legacySurround = effect }
            else { legacySoundPosition = effect }
            lastSyncDate = Date()
            if effect.presets != nil, effect.available != nil, effect.presetID != nil,
               pendingChanges[setting] == nil, unconfirmedChanges[setting] == nil {
                settingErrors[setting] = nil
            }
            if (payload[0] == 0x47 || payload[0] == 0x49), receivedAfter(settingTransmissionOrdinals[setting]), unconfirmedChanges[setting] != nil {
                unconfirmedChanges[setting] = nil
                settingErrors[setting] = nil
            }
            if payload[0] == 0x49 || (payload[0] == 0x47 && read?.requestID != nil && read?.requestID == settingRequests[setting]) {
                confirmSetting(setting, value: settingValue(payload, setting: setting))
            }
        }
        if payload[0] == 0x47,
           (unconfirmedChanges[setting] != nil && (read?.isObsolete == true || predatesUnconfirmedChange))
            || (pendingChanges[setting] != nil && settingTimeouts[setting] != nil
                && (read?.isObsolete == true || read?.requestID != settingRequests[setting])) {
            send(effect.parameterQuery)
        }
        return true
    }

    private func receiveLegacyConnectionQuality(_ payload: [UInt8]) -> Bool {
        guard payload[1] == 1, [0xE1, 0xE3, 0xE5, 0xE7, 0xE9].contains(payload[0]) else { return false }
        let query: [UInt8]? = [0xE1, 0xE3, 0xE7].contains(payload[0]) ? [payload[0] - 1, 1] : nil
        let read = query.flatMap { systemReads[$0] }
        if query != nil, read?.transmitted != true || !receivedAfter(read?.transmissionOrdinal) { return true }
        guard var controls = legacyControls, controls.update(payload) else { return true }
        let quality = controls.connectionQuality
        let known: Bool = switch payload[0] {
        case 0xE1: quality.settingType == 0
        case 0xE3, 0xE5: quality.available != nil
        default: quality.hasKnownParameter
        }
        if let query, known { systemReads.removeValue(forKey: query)?.timeout?.cancel() }
        if read?.timedOut == true {
            if let query, known { send(query) }
            return true
        }
        if payload[0] == 0xE5, systemReads[[0xE2, 1]]?.transmitted == true { systemReads[[0xE2, 1]]?.isObsolete = true }
        if payload[0] == 0xE9, systemReads[[0xE6, 1]]?.transmitted == true { systemReads[[0xE6, 1]]?.isObsolete = true }
        if read?.isObsolete == true, known, payload[0] == 0xE7,
           read?.requestID != nil, read?.requestID == connectionRequestID {
            connectionTransition?.discardReadback(session: controlSession)
        }
        if read?.isObsolete != true {
            legacyControls = controls
            lastSyncDate = Date()
            if known, let mode = quality.mode {
                if payload[0] == 0xE9, receivedAfter(connectionTransmissionOrdinal) {
                    connectionTransition?.receiveNotification(mode, stream: .none, session: controlSession)
                } else if payload[0] == 0xE7, read?.requestID != nil, read?.requestID == connectionRequestID {
                    if let transition = connectionTransition, transition.phase == .verifying, mode != transition.targetMode {
                        clearFinishedConnectionChange()
                        connectionModeError = String(localized: "Headphones reported \(mode.title); the requested \(transition.targetMode.title) change was not confirmed.")
                    } else {
                        connectionTransition?.receiveReadback(mode, session: controlSession)
                    }
                }
                updateConnectionModeTimeout()
            }
        }
        if known, payload[0] == 0xE7, let transition = connectionTransition,
           transition.phase == .awaitingResponse || transition.phase == .verifying,
           read?.isObsolete == true || read?.requestID != connectionRequestID {
            send([0xE6, 1])
        }
        if let query, known {
            if read?.isObsolete != true { receiveInitialFeatureRead(query) }
            else if initialFeatureReads?.currentQuery == query { send(query) }
        }
        return true
    }

    private func receiveLegacyIndicators(_ payload: [UInt8]) -> Bool {
        let query: [UInt8]
        switch payload[0] {
        case 0x19, 0x1B: query = [0x18, 0]
        case 0x15, 0x17: query = [0x14, 0]
        case 0x25, 0x27: query = [0x24, 1]
        default: return false
        }
        var indicators = legacyIndicators
        guard indicators.update(payload) else { return true }
        if [0x19, 0x15, 0x25].contains(payload[0]) {
            guard receivedAfter(legacyReads[query]), consumeLegacyOptionalRead(query) else { return true }
            if obsoleteLegacyIndicatorReads.remove(query) != nil { return true }
        } else if receivedAfter(legacyReads[query]) {
            obsoleteLegacyIndicatorReads.insert(query)
        }
        let previous = (leftConnected, rightConnected)
        legacyIndicators = indicators
        lastSyncDate = Date()
        if query == [0x24, 1] { updateConnectionStatus(previousLeft: previous.0, previousRight: previous.1) }
        return true
    }

    private func updateConnectionStatus(previousLeft: Bool?, previousRight: Bool?) {
        if previousLeft != leftConnected || previousRight != rightConnected { invalidateWearingStatus() }
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        nativeBatterySnapshot?.invalidateUnavailableBuds(leftConnected: leftConnected, rightConnected: rightConnected)
        #endif
        lowBatteryReadings.removeAll {
            ($0.part == .left && leftConnected != true) || ($0.part == .right && rightConnected != true)
        }
        if leftConnected != true || rightConnected != true {
            if protocolInformation?.generation == .v1 {
                if legacyReads[[0x10, 1]] != nil { obsoleteLegacyBatteryReads.insert([0x10, 1]) }
            } else {
                for query: [UInt8] in [[0x22, 0x01], [0x22, 0x09]] where batteryReads[query]?.transmitted == true {
                    batteryReads[query]?.isObsolete = true
                }
            }
        }
    }

    private func receiveLegacyControls(_ payload: [UInt8], type: UInt8) {
        guard type == 0x0C, payload.count >= 2 else { return }
        if payload[0] == 0x07 {
            guard stage == .supportFunctions, receivedAfter(legacyReads[[0x06, 0]]),
                  let controls = SonyLegacyControls(supportPayload: payload, model: deviceModel) else { return }
            legacyReads.removeValue(forKey: [0x06, 0])
            legacyControls = controls
            multipoint = SonyMultipoint(legacySupportedFunctions: controls.supportedFunctions)
            systemFeatures = SonySystemFeatures(legacyGeneralSettings: controls.supportedFunctions)
            legacyOptimizer = SonyLegacyOptimizer(supportedFunctions: controls.supportedFunctions)
            legacyIndicators = SonyLegacyIndicators(supportedFunctions: controls.supportedFunctions)
            legacySurround = SonyLegacySoundEffect(kind: .surround, supportedFunctions: controls.supportedFunctions)
            legacySoundPosition = SonyLegacySoundEffect(kind: .soundPosition, supportedFunctions: controls.supportedFunctions)
            equalizer = SonyEqualizer(supportedFunctions: controls.supportedFunctions, generation: .v1)
            // The WH-1000XM3 advertises track details but never answers their queries, and each unanswered
            // query holds the playback reads, the music volume included, for eight seconds.
            playback = SonyPlayback(supportedFunctions: controls.supportedFunctions, generation: .v1,
                                    answersTrackDetails: deviceModel != .whXM3)
            touchAssignments = SonyTouchAssignments(supportedFunctions: controls.supportedFunctions, generation: .v1)
            voiceGuidance = SonyVoiceGuidance(supportedFunctions: controls.supportedFunctions, generation: .v1)
            asmType = controls.supportedFunctions.contains(0x62) ? 0x02 : nil
            availableNoiseModes = []
            beginLegacyCapabilities()
            return
        }
        if payload.prefix(2) == [0x05, 0x02] {
            guard receivedAfter(legacyReads[[0x04, 0x02]]), Self.decodedFirmware(payload) != nil,
                  consumeLegacyOptionalRead([0x04, 0x02]) else { return }
            parseFirmware(payload)
            return
        }
        guard stage == .noiseControl || stage == .ready, var controls = legacyControls else { return }
        if let alert = SonyConnectionAlert(payload: payload, generation: .v1) {
            lastConnectionAlert = alert
            lastSyncDate = Date()
            if alert.isMultipointChange || multipointTransition?.isFinished == false {
                Self.logger.notice("Multipoint alert; session=\(self.controlSession) format=\(alert.format.rawValue) message=\(alert.messageID) action=\(String(describing: alert.actionType), privacy: .public) phase=\(self.multipointTransition?.diagnosticPhase ?? "none", privacy: .public)")
            }
            if multipointTransition?.receiveAlert(alert, session: controlSession) == true {
                multipointReadbacks = multipointReadbacks.map { ($0.slot, nil, $0.transmissionOrdinal) }
                advanceMultipointTransition()
                return
            }
            if connectionTransition?.receiveAlert(alert, session: controlSession) == true {
                if systemReads[[0xE6, 1]]?.transmitted == true {
                    systemReads[[0xE6, 1]]?.isObsolete = true
                    systemReads[[0xE6, 1]]?.timeout?.cancel()
                    systemReads[[0xE6, 1]]?.timeout = nil
                }
                updateConnectionModeTimeout()
            }
            return
        }
        if receiveLegacyIndicators(payload) { return }
        if receiveLegacyConnectionQuality(payload) { return }
        if receiveTouchAssignments(payload) { return }
        if receiveSystemFeatures(payload) { return }
        if [0xD1, 0xD3, 0xD5, 0xD7, 0xD9].contains(payload[0]) {
            let previous = (systemFeatures.multipointSlot, systemFeatures.multipoint)
            defer {
                if previous.0 != systemFeatures.multipointSlot || previous.1 != systemFeatures.multipoint {
                    let available = systemFeatures.multipoint?.available.map { $0 ? "yes" : "no" } ?? "unknown"
                    let enabled = systemFeatures.multipoint?.enabled.map { $0 ? "on" : "off" } ?? "unknown"
                    Self.logger.info("MDR v1 multipoint; slot=\(self.systemFeatures.multipointSlot.map { String(format: "%02X", $0) } ?? "none", privacy: .public) available=\(available, privacy: .public) enabled=\(enabled, privacy: .public)")
                }
            }
            if receiveGeneralSetting(payload) { return }
            var receivedSystemFeatures = systemFeatures
            let updatedSystemFeatures = receivedSystemFeatures.update(payload)
            if systemFeatures != receivedSystemFeatures { systemFeatures = receivedSystemFeatures }
            if updatedSystemFeatures || (payload[0] == 0xD7 && payload[1] == multipointTransition?.slot) {
                if updatedSystemFeatures { lastSyncDate = Date() }
                receiveMultipointSetting(payload)
            }
            return
        }
        if receiveLegacySoundEffect(payload) { return }
        if [0x51, 0x53, 0x55, 0x5B, 0x57, 0x59].contains(payload[0]), payload[1] == equalizer.inquiryType {
            if payload[0] == 0x57 || payload[0] == 0x59 {
                guard payload[0] == 0x59 || equalizerRead?.transmitted == true else { return }
                parseEqualizer(payload)
                return
            }
            let query: [UInt8]? = switch payload[0] {
            case 0x51: [0x50, payload[1], 1]
            case 0x53: [0x52, payload[1]]
            case 0x5B: [0x5A, payload[1]]
            default: nil
            }
            if let query, !receivedAfter(legacyReads[query]) { return }
            var updated = equalizer
            guard updated.update(payload) else { return }
            if let query, !consumeLegacyOptionalRead(query) { return }
            equalizer = updated
            lastSyncDate = Date()
            return
        }
        let query: [UInt8]? = switch payload[0] {
        case 0x11, 0x61, 0x63, 0xE1, 0xE3, 0xE7: [payload[0] - 1, payload[1]]
        default: nil
        }
        if let query, !receivedAfter(legacyReads[query]) { return }
        if let query, let timeout = noiseReadTimeouts[query], timeout.work == nil { return }
        if payload[0] == 0x67, noiseControlRead?.asmType != payload[1] || noiseControlRead?.timedOut == true
            || !receivedAfter(noiseControlRead?.transmissionOrdinal) { return }
        guard controls.update(payload) else { return }
        let knownDSEERead: Bool = switch (payload[0], payload[1]) {
        case (0xE1, 2): controls.dsee.type != nil && controls.dsee.settingType == 0
        case (0xE3, 2): controls.dsee.available != nil
        case (0xE7, 2): controls.dsee.parameterSettingType == 0 && controls.dsee.mode?.sonyValue != nil
        default: false
        }
        if let query, initialFeatureReads?.currentQuery == query, payload[1] == 2,
           [0xE1, 0xE3, 0xE7].contains(payload[0]), !knownDSEERead { return }
        if let query {
            if payload[0] == 0x11, !consumeLegacyOptionalRead(query) { return }
            legacyReads.removeValue(forKey: query)
            noiseReadTimeouts.removeValue(forKey: query)?.work?.cancel()
            if let timeout = legacyDSEEReadTimeouts.removeValue(forKey: query) {
                timeout.work?.cancel()
                if timeout.work == nil {
                    if query == [0xE6, 0x02] { legacyDSEERead = nil }
                    if query == [0xE2, 0x02] { legacyDSEEAvailabilityReadObsolete = false }
                    if legacyControls?.dsee.queryPayloads.contains(query) == true { send(query) }
                    return
                }
            }
            if payload[0] == 0x11, obsoleteLegacyBatteryReads.remove(query) != nil { return }
        }
        if payload[0] == 0x13, receivedAfter(legacyReads[[0x10, payload[1]]]) {
            obsoleteLegacyBatteryReads.insert([0x10, payload[1]])
        }
        if payload[0] == 0x65, receivedAfter(legacyReads[[0x62, 0x02]]) { noiseAvailabilityReadObsolete = true }
        if payload[0] == 0x63, noiseAvailabilityReadObsolete {
            noiseAvailabilityReadObsolete = false
            return
        }
        if payload[0] == 0x69, receivedAfter(noiseControlRead?.transmissionOrdinal) { noiseControlRead?.isObsolete = true }
        if payload[0] == 0x67 {
            noiseReadTimeouts.removeValue(forKey: [0x66, 0x02])?.work?.cancel()
            if let read = noiseControlRead,
               read.isObsolete || (unconfirmedChanges[.noiseControl] != nil && read.requestID == nil && !read.resolvesUnconfirmed) {
                noiseControlRead = nil
                if pendingChanges[.noiseControl] != nil || unconfirmedChanges[.noiseControl] != nil { send([0x66, 0x02]) }
                return
            }
        }
        let dseeRead = payload[0] == 0xE7 ? legacyDSEERead : nil
        if payload[0] == 0xE7 { legacyDSEERead = nil }
        if payload[0] == 0xE5, receivedAfter(legacyReads[[0xE2, 0x02]]) { legacyDSEEAvailabilityReadObsolete = true }
        if payload[0] == 0xE3, legacyDSEEAvailabilityReadObsolete {
            legacyDSEEAvailabilityReadObsolete = false
            if initialFeatureReads?.currentQuery == [0xE2, 0x02] { send([0xE2, 0x02]) }
            return
        }
        if payload[0] == 0xE9, receivedAfter(legacyDSEERead?.transmissionOrdinal) { legacyDSEERead?.isObsolete = true }
        if let read = dseeRead,
           read.isObsolete || (unconfirmedChanges[.dsee] != nil && read.requestID == nil && !read.resolvesUnconfirmed) {
            if pendingChanges[.dsee] != nil || unconfirmedChanges[.dsee] != nil
                || initialFeatureReads?.currentQuery == [0xE6, 0x02] { send([0xE6, 0x02]) }
            return
        }
        legacyControls = controls
        if [0xE1, 0xE3, 0xE5, 0xE7, 0xE9].contains(payload[0]) {
            lastSyncDate = Date()
            if controls.dsee.type != nil, controls.dsee.settingType == 0, controls.dsee.available != nil,
               controls.dsee.parameterSettingType == 0, controls.dsee.mode?.sonyValue != nil,
               pendingChanges[.dsee] == nil, unconfirmedChanges[.dsee] == nil {
                settingErrors[.dsee] = nil
            }
            if (payload[0] == 0xE7 || payload[0] == 0xE9),
               controls.dsee.parameterSettingType == 0, controls.dsee.mode?.sonyValue != nil {
                if unconfirmedChanges[.dsee] != nil, receivedAfter(settingTransmissionOrdinals[.dsee]) {
                    unconfirmedChanges[.dsee] = nil
                    settingErrors[.dsee] = nil
                }
                if payload[0] == 0xE9 || (dseeRead?.requestID != nil && dseeRead?.requestID == settingRequests[.dsee]) {
                    confirmSetting(.dsee, value: settingValue(payload, setting: .dsee))
                }
            }
            if payload[0] == 0xE7, pendingChanges[.dsee] != nil, dseeRead?.requestID != settingRequests[.dsee] {
                send([0xE6, 0x02])
            }
            if let query, knownDSEERead { receiveInitialFeatureRead(query) }
            return
        }
        if payload[0] == 0x11 || payload[0] == 0x13 {
            var updated = controls.batteries
            if payload[1] != 0x02 { updated.caseBattery = batteries.caseBattery }
            batteries = updated
            batteryReports[payload[1]] = payload
            let observedAt = Date()
            lastSyncDate = observedAt
            recordLowBatteryReadings(type: payload[1], observedAt: observedAt)
            updateNativeBatterySnapshot(type: payload[1], observedAt: observedAt)
            return
        }
        if let capability = controls.noiseCapability {
            guard capability.supportsModes else {
                if capability.noiseType == 1, capability.ambientType <= 1,
                   capability.ambientSteps[0].map({ capability.ambientType == 0 || $0 > 0 }) == true {
                    asmType = nil
                    availableNoiseModes = []
                    noiseControlRead = nil
                    for query in controls.noiseQueries {
                        legacyReads.removeValue(forKey: query)
                        queuedLegacyReads.remove(query)
                        noiseReadTimeouts.removeValue(forKey: query)?.work?.cancel()
                    }
                    if stage == .noiseControl { finishControlSync(initial: true) }
                    return
                }
                rejectUnsupportedProtocol(String(localized: "These headphones reported an older noise-control type that is not supported yet."))
                return
            }
            availableNoiseModes = capability.modes
        }
        if payload[0] == 0x67 || payload[0] == 0x69 {
            if payload[0] == 0x67, decodedNoiseControlMode(payload) == nil { noiseControlRead = nil }
            parseNoiseControl(payload)
        }
        if stage == .noiseControl, controls.noiseCapability != nil, controls.noiseAvailable != nil {
            send([0x66, 0x02])
        }
    }

    private func parseSupportFunctions(_ payload: [UInt8], type: UInt8) {
        guard protocolInformation?.generation == .v2,
              payload.count >= 3, payload[1] == 0x00,
              payload.count == 3 + Int(payload[2]) * 2 else { return }
        let functions = Set(stride(from: 3, to: payload.count, by: 2).map { payload[$0] })
        if type == 0x0E {
            guard supportsTable2, consumeDiscoveryRead([0x06, 0x00], type: type) else { return }
            table2CapabilitiesSession = controlSession
            guard functions != supportedFunctions2 else { return }
            if deviceActionTransition?.isFinished == false {
                deviceActionTransition?.capabilitiesChanged(session: controlSession)
                fail(String(localized: "The headphone settings changed before the device connection change was confirmed."))
                return
            }
            if sourceTransition?.isFinished == false {
                sourceTransition?.capabilitiesChanged(session: controlSession)
                fail(String(localized: "The headphone settings changed before the audio source change was confirmed."))
                return
            }
            invalidateSoundPressureReading()
            if functions.intersection(0x50...0x53) != supportedFunctions2.intersection(0x50...0x53) {
                resetExposureRead()
            }
            soundPressure = SonySoundPressure(supportedFunctions: functions)
            if functions.intersection([0x54, 0x55]) != supportedFunctions2.intersection([0x54, 0x55]) {
                volumeProtection = SonyVolumeProtection(supportedFunctions: functions)
            }
            if functions.intersection([0x23, 0x24]) != supportedFunctions2.intersection([0x23, 0x24]) {
                usbProtection = SonyUSBProtection(supportedFunctions: functions)
            }
            invalidateWearingStatus()
            wearingStatus = SonyWearingStatus(supportedFunctions: functions)
            if functions.intersection(SonyWearingPosition.capabilities) != supportedFunctions2.intersection(SonyWearingPosition.capabilities) {
                resetWearingPosition(supportedFunctions: functions)
                for query in wearingPosition.queryPayloads { send(query, type: SonyWearingPosition.frameType) }
            }
            let supportedFunctions2BeforeUpdate = supportedFunctions2
            supportedFunctions2 = functions
            linkAutoSwitch = SonyLinkAutoSwitch(supportedFunctions2: functions)
            if microphoneOperation.isSupported != functions.contains(SonyMicrophoneOperation.capability) {
                if pendingChanges[.microphoneOperation] != nil || unconfirmedChanges[.microphoneOperation] != nil {
                    fail(String(localized: "Microphone settings changed before the command could be sent."))
                    return
                }
                for query in microphoneOperation.queryPayloads {
                    systemReads[[0x0E] + query]?.isObsolete = true
                }
                microphoneOperation = SonyMicrophoneOperation(supportedFunctions2: functions)
            }
            if adaptiveVolumeWithLimitation.isSupported != functions.contains(SonyAdaptiveVolumeWithLimitation.function) {
                if pendingChanges[.adaptiveVolumeWithLimitation] != nil || unconfirmedChanges[.adaptiveVolumeWithLimitation] != nil {
                    fail(String(localized: "Headphones did not confirm the change."))
                    return
                }
                for query in adaptiveVolumeWithLimitation.queryPayloads {
                    systemReads[[0x0E] + query]?.isObsolete = true
                }
                adaptiveVolumeWithLimitation = SonyAdaptiveVolumeWithLimitation(supportedFunctions2: functions)
            }
            leAudioRestrictions.updateTable2(functions)
            if (supportedFunctions2BeforeUpdate.intersection([0x60, 0x61, 0x62])) != functions.intersection([0x60, 0x61, 0x62]) {
                for query in leAudioCapabilities.queryPayloads {
                    systemReads[[SonyLEAudioCapabilities.frameType] + query]?.isObsolete = true
                }
                leAudioCapabilities = SonyLEAudioCapabilities(supportedFunctions2: functions)
            }
            speakerLighting = SonySpeakerLighting(supportedFunctions2: functions)
            djControl = SonyDJControl(supportedFunctions2: functions)
            karaoke = SonyKaraoke(supportedFunctions2: functions)
            let nextAuracast = SonyAuracast(supportedFunctions2: functions)
            if auracast.variant != nextAuracast.variant {
                for query in auracast.queryPayloads {
                    systemReads[[SonyAuracast.frameType] + query]?.isObsolete = true
                }
                auracast = nextAuracast
            }
            for query in SonyConnectionIdentity.queryPayloads(frameType: type, supportedFunctions: supportedFunctions,
                                                             supportedFunctions2: functions) { send(query, type: type) }
            let previousCare = powerFeatures.batteryCare?.includesThreshold
            powerFeatures.updateSupportedFunctions(supportedFunctions, supportedFunctions2: functions)
            if previousCare != powerFeatures.batteryCare?.includesThreshold {
                if pendingChanges[.batteryCare] != nil || unconfirmedChanges[.batteryCare] != nil {
                    fail(String(localized: "Battery Care changed before the change was confirmed."))
                    return
                }
                for key in powerReads.keys where powerReads[key]?.setting == .batteryCare {
                    powerReads[key]?.isRetired = true
                }
            }
            let guidanceSettings = [.voiceGuidance, .voiceGuidanceVolume, .voiceGuidanceLanguage] + SonyVoiceGuidance.Tone.allCases.map(Setting.voiceGuidanceTone)
            if guidanceSettings.contains(where: { pendingChanges[$0] != nil || unconfirmedChanges[$0] != nil }) {
                fail(String(localized: "The voice guidance settings changed before the change was confirmed."))
                return
            }
            for query in voiceGuidanceReads.keys where voiceGuidanceReads[query]?.transmitted == true {
                voiceGuidanceReads[query]?.isObsolete = true
            }
            voiceGuidance = SonyVoiceGuidance(supportedFunctions: functions)
            if pendingChanges[.musicHandover] != nil || unconfirmedChanges[.musicHandover] != nil {
                fail(String(localized: "Playback switching became unavailable before the change was confirmed."))
                return
            }
            musicHandoverReadOrdinal = nil
            multipoint = SonyMultipoint(supportedFunctions: functions)
            if isReady {
                if let inquiry = multipoint.inventoryInquiryType {
                    send([0x36, inquiry], type: type, prioritizing: true)
                }
                requestLEAudioRestrictions(frameType: type)
                requestLEAudioCapabilities()
                requestSpeakerLighting()
                requestDJControl()
                requestKaraoke()
                requestAuracast()
                for payload in voiceGuidance.queryPayloads + multipoint.queryPayloads + soundPressure.queryPayloads
                    + volumeProtection.queryPayloads + powerFeatures.queryPayloads(frameType: 0x0E) { send(payload, type: 0x0E) }
                for payload in usbProtection.queryPayloads { send(payload, type: 0x0E) }
                for payload in linkAutoSwitch.queryPayloads { send(payload, type: 0x0E) }
                for payload in microphoneOperation.queryPayloads + adaptiveVolumeWithLimitation.queryPayloads { send(payload, type: 0x0E) }
            }
            return
        }
        guard stage == .supportFunctions, receivedAfter(supportFunctionsReadOrdinal) else { return }
        supportFunctionsReadOrdinal = nil
        let supported = Self.asmByFunction.first(where: { functions.contains($0.function) })
        supportedFunctions = functions
        equalizer = SonyEqualizer(supportedFunctions: functions)
        legacyOptimizer = SonyLegacyOptimizer(supportedFunctions: functions, generation: .v2)
        earTipFit = SonyEarTipFit(supportedFunctions: functions)
        headGesturePractice = SonyHeadGesturePractice(supportedFunctions: functions)
        audioFeatures = SonyAudioFeatures(supportedFunctions: functions)
        leAudioRestrictions = SonyLEAudioRestrictions(supportedFunctions: functions, supportedFunctions2: supportedFunctions2)
        systemFeatures = SonySystemFeatures(supportedFunctions: functions)
        powerFeatures = SonyPowerFeatures(supportedFunctions: functions, supportedFunctions2: supportedFunctions2)
        playback = SonyPlayback(supportedFunctions: functions)
        touchAssignments = SonyTouchAssignments(supportedFunctions: functions)
        asmType = supported?.type
        noiseControl = supported.map { SonyNoiseControl(inquiryType: $0.type) }
        noiseToggle = functions.contains(0x69) ? SonyNoiseToggle() : nil
        noiseTest = supported?.type == 0x18 ? SonyNoiseTest() : nil
        for query in SonyConnectionIdentity.queryPayloads(frameType: type, supportedFunctions: functions,
                                                         supportedFunctions2: supportedFunctions2) { send(query, type: type) }
        availableNoiseModes = noiseControl?.supportedModes ?? []
        if usesBluetoothLE || (connectionTransition?.isFinished == false && transitionHash != nil)
            || (multipointTransition?.isFinished == false && multipointConnection?.hash != nil) {
            guard functions.contains(0x14) else {
                fail(String(localized: "This connection could not verify the selected headphones."))
                return
            }
            stage = .bleIdentity
            send([0x10, 0x04])
        } else {
            if functions.contains(0x14) { send([0x10, 0x04]) }
            beginControlSync()
        }
    }

    private func beginControlSync() {
        enableConnectionAlerts()
        if let asmType {
            stage = .noiseControl
            requestNoiseControl(asmType)
        } else {
            finishControlSync(initial: true)
        }
    }

    private func enableConnectionAlerts() {
        guard let protocolVersion, protocolVersion >= 0x4000 else { return }
        if protocolInformation?.generation == .v1 {
            send([0x94, 0x01, 0x00])
        } else if supportedFunctions.contains(0x90) {
            send([0x94, 0x00, 0x00])
        }
    }

    private func decodedNoiseControlMode(_ payload: [UInt8]) -> NoiseControlMode? {
        if let legacyControls {
            guard let state = SonyLegacyNoiseState(payload: payload) else { return nil }
            if let standalone = standaloneNoiseControl(state.inquiryType) { return standalone.validatedMode(state) }
            return legacyControls.validatedMode(state)
        }
        if let noiseControl { return noiseControl.validatedMode(payload) }
        guard let asmType, payload.count == [0x17: 7, 0x15: 8, 0x22: 6, 0x21: 6][Int(asmType)],
              payload[1] == asmType else { return nil }
        if payload[3] == 0x00 { return .off }
        if asmType == 0x15, payload[5] == 0x03 || payload[5] == 0x05 { return .wind }
        if asmType == 0x21 || asmType == 0x22 { return .ambient }
        return payload[4] == 0x00 ? .anc : .ambient
    }

    private func parseNoiseControl(_ payload: [UInt8]) {
        guard stage == .noiseControl || stage == .ready, payload.count >= 2 else { return }
        let read = payload[0] == 0x67 && noiseControlRead?.asmType == payload[1] ? noiseControlRead : nil
        if let read, !receivedAfter(read.transmissionOrdinal) { return }
        if let inquiry = noiseControl?.inquiryType {
            guard payload[1] == inquiry, payload[0] == 0x69 || read != nil, read?.timedOut != true else { return }
            var updated = noiseControl
            updated?.update(payload)
            let state = updated?.validatedState(payload)
            var isValidChanging = false
            if state == nil, payload.count > 2, payload[2] == 0 {
                var terminal = payload
                terminal[2] = 1
                isValidChanging = updated?.validatedState(terminal) != nil && updated?.available != nil
            }
            if read?.isObsolete == true {
                guard state != nil || isValidChanging else { return }
                if noiseControlSawValidChanging {
                    noiseControlRead?.hasReceivedResponse = true
                    scheduleNoiseControlRefresh(inquiry)
                    return
                }
                noiseControlRead = nil
                noiseReadTimeouts.removeValue(forKey: [0x66, inquiry])?.work?.cancel()
                send([0x66, inquiry])
                return
            }
            guard let state else {
                noiseControl = updated
                if payload[0] == 0x69, receivedAfter(settingTransmissionOrdinals[.noiseControl]) {
                    noiseSettingConfirmations[.noiseControl] = nil
                }
                if isValidChanging {
                    if payload[0] == 0x69, receivedAfter(noiseControlRead?.transmissionOrdinal) { noiseControlRead?.isObsolete = true }
                    if read != nil { noiseControlRead?.hasReceivedResponse = true }
                    noiseControlSawValidChanging = true
                    if stage == .noiseControl { finishControlSync(initial: true) }
                }
                scheduleNoiseControlRefresh(inquiry)
                return
            }
            if payload[0] == 0x69, receivedAfter(noiseControlRead?.transmissionOrdinal) { noiseControlRead?.isObsolete = true }
            if let read, unconfirmedChanges[.noiseControl] != nil,
               read.requestID == nil, !read.resolvesUnconfirmed {
                noiseControlRead = nil
                noiseReadTimeouts.removeValue(forKey: [0x66, inquiry])?.work?.cancel()
                send([0x66, inquiry])
                return
            }
            noiseControl = updated
            let consumedChangingRead = noiseControlSawValidChanging && noiseControlRead?.hasReceivedResponse == true
            if consumedChangingRead, payload[0] == 0x69 { receiveNoiseControlRead([0x66, inquiry]) }
            noiseControlRefresh?.work.cancel()
            noiseControlRefresh = nil
            noiseControlRefreshAttempted = false
            if read != nil || noiseControlRead == nil || consumedChangingRead {
                noiseControlRead = nil
                noiseReadTimeouts.removeValue(forKey: [0x66, inquiry])?.work?.cancel()
            }
            noiseControlSawValidChanging = false
            noiseControlDisplayState = state
            if read != nil { receiveNoiseControlRead([0x66, inquiry]) }
        }
        let mode = decodedNoiseControlMode(payload)
        guard mode != nil || noiseControlDisplayState?.isNoiseCancellingSS == true else { return }
        if payload[0] == 0x69, receivedAfter(noiseControlRead?.transmissionOrdinal) { noiseControlRead?.hasNewerNotification = true }
        if let transition = connectionTransition, !transition.isFinished,
           protocolInformation?.generation != transition.generation {
            fail(String(localized: "The headphone protocol changed during the connection change."))
            return
        }
        let modeChange = mode.flatMap {
            SonyNoiseModeChange(deviceID: lowBatteryNotificationDeviceID, session: controlSession,
                deviceName: deviceName, previousMode: noiseControlMode, mode: $0, isUnsolicited: payload[0] == 0x69,
                hasLocalCommand: pendingChanges[.noiseControl] != nil || unconfirmedChanges[.noiseControl] != nil
                    || requestedNoiseControlPayload != nil || ambientWorkItem != nil || settingIntent?.setting == .noiseControl)
        }
        if noiseControl != nil || legacyControls != nil, receivedAfter(settingTransmissionOrdinals[.noiseControl]),
           unconfirmedChanges[.noiseControl]?.first == payload[1] {
            unconfirmedChanges[.noiseControl] = nil
            settingErrors[.noiseControl] = nil
        }
        if read != nil { noiseControlRead = nil }
        let hasExtraAmbientFields = payload[1] == 0x19
        let index = payload.count - (hasExtraAmbientFields ? 4 : 2)
        if ambientWorkItem == nil, requestedNoiseControlPayload == nil,
           pendingChanges[.noiseControl] == nil || pendingChanges[.noiseControl] == settingValue(payload, setting: .noiseControl) {
            focusOnVoice = noiseControl != nil ? noiseControl?.state?.focusOnVoice ?? false : payload[index] == 0x01
            let level = noiseControl?.state?.ambientLevel ?? Int(payload[index + 1])
            if let legacyControls, let range = legacyControls.noiseCapability?.ambientRange(focusOnVoice: focusOnVoice) {
                ambientLevel = range.contains(level) ? level : max(range.lowerBound, min(range.upperBound, ambientLevel))
            } else if noiseControl != nil {
                ambientLevel = level
            } else {
                ambientLevel = (0...20).contains(level) ? level : 10
            }
        }
        let isInitialSync = stage == .noiseControl
        noiseControlMode = mode
        if pendingChanges[.noiseControl] != settingValue(payload, setting: .noiseControl) { noiseSettingConfirmations[.noiseControl] = nil }
        if payload[0] == 0x69 || (read?.requestID != nil && read?.requestID == settingRequests[.noiseControl]) {
            confirmSetting(.noiseControl, value: settingValue(payload, setting: .noiseControl))
        }
        if let modeChange { noiseModeChanges.send(modeChange) }
        if let read, pendingChanges[.noiseControl] != nil, read.requestID != settingRequests[.noiseControl] {
            send([0x66, payload[1]])
        }
        if protocolInformation?.generation == .v1, legacyControls?.noiseAvailable == nil { return }
        Self.logger.info("Noise control synced; mode=\(mode?.rawValue ?? "NCSS", privacy: .public)")
        finishControlSync(initial: isInitialSync)
    }

    private func finishControlSync(initial isInitialSync: Bool) {
        stage = .ready
        retryDiscoveryReads()
        handshakeTimeoutWorkItem?.cancel()
        handshakeTimeoutWorkItem = nil
        linkState = .ready
        if deviceActionTransition?.phase == .failed, deviceActionRecoveryAttempts > 0 {
            deviceActionTransition = nil
            deviceActionRecoveryAttempts = 0
        }
        handshakeID = nil
        if isInitialSync {
            lastReadyTransportWasBluetoothLE = usesBluetoothLE
            isApplyingChange = false
            commandTimeoutWorkItem?.cancel()
            commandTimeoutWorkItem = nil
        }
        retryWorkItem?.cancel()
        retryWorkItem = nil
        retryAttempt = 0
        nextRetryDate = nil
        retrySecondsRemaining = nil
        lastErrorMessage = nil
        controlLinkLossMessage = nil
        lastSyncDate = Date()
        if isInitialSync, !usesBluetoothLE, protocolInformation?.generation == .v2,
           connectionTimeSyncSession != controlSession,
           let payload = SonyConnectionEstablishedTime.payload(supportedFunctions: supportedFunctions, at: Date(), timeZone: .current) {
            connectionTimeSyncSession = controlSession
            send(payload)
        }
        if isInitialSync, supportsTable2 { send([0x06, 0x00], type: 0x0E) }
        if batteryLevel == nil { requestBattery() }
        if equalizer.presetID == nil || (isInitialSync && equalizer.supportsULT) { refreshEqualizer() }
        if firmwareVersion == nil { send([0x04, 0x02]) }
        if isInitialSync {
            if connectionTransition?.controlReady(session: controlSession) == true {
                connectionModeError = nil
            }
            updateConnectionModeTimeout()
            recoveryUsesBLE = nil
            commonConnectionRecoveryAddress = nil
            commonConnectionBLETarget = nil
            commonConnectionHoldAddress = nil
            commonConnectionFailureWasConnected = nil
            requestAudioFeatures(initial: true)
            if let query = displayFirmwareQuery { send(query) }
        }
    }

    private func parseBattery(_ payload: [UInt8]) {
        var updated = batteries
        guard updated.update(payload), SonyBatteries.queryTypes(supportedFunctions: supportedFunctions).contains(payload[1]) else { return }
        let query: [UInt8] = [0x22, payload[1]]
        if payload[0] == 0x23 {
            guard let read = batteryReads[query], read.transmitted, receivedAfter(read.transmissionOrdinal) else { return }
            batteryReads.removeValue(forKey: query)?.timeout?.cancel()
            guard !read.isObsolete, !read.timedOut else { return }
        } else if batteryReads[query]?.transmitted == true, receivedAfter(batteryReads[query]?.transmissionOrdinal) {
            batteryReads[query]?.isObsolete = true
        }
        batteries = updated
        batteryReports[payload[1]] = payload
        if payload[1] == 0x01 || payload[1] == 0x09 { updateChargingCasePresence() }
        let observedAt = Date()
        lastSyncDate = observedAt
        recordLowBatteryReadings(type: payload[1], observedAt: observedAt)
        updateNativeBatterySnapshot(type: payload[1], observedAt: observedAt)
    }

    private func updateNativeBatterySnapshot(type: UInt8, observedAt: Date) {
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        guard [0x01, 0x02, 0x09, 0x0A].contains(type),
              let identifier = nativeBatteryIdentifier else { return }
        var snapshot = nativeBatterySnapshot.flatMap { $0.identifier == identifier ? $0 : nil }
            ?? SonyNativeBatterySnapshot(identifier: identifier, name: deviceName)
        snapshot.name = deviceName
        snapshot.update(batteries, type: type, observedAt: observedAt)
        if supportsConnectionStatus {
            snapshot.invalidateUnavailableBuds(leftConnected: leftConnected, rightConnected: rightConnected)
        }
        nativeBatterySnapshot = snapshot
        #endif
    }

    private func updateChargingCasePresence() {
        chargingCaseTimeout?.cancel()
        chargingCaseTimeout = nil
        isChargingInCase = isReady && isDeviceConnected
            && (deviceModel == .wfXM5 || deviceModel == .wfXM6)
            && batteries.left?.isCharging == true && batteries.right?.isCharging == true
        guard isChargingInCase else { return }
        let session = controlSession
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.controlSession == session else { return }
            self.isChargingInCase = false
            self.chargingCaseTimeout = nil
        }
        chargingCaseTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: work)
    }

    private func expireCaseBattery(at date: Date) {
        guard let observedAt = caseBatteryObservedAt,
              !(-5...45).contains(date.timeIntervalSince(observedAt)) else { return }
        caseBatteryObservedAt = nil
        lowBatteryReadings.removeAll { $0.part == .caseBattery }
    }

    private func recordLowBatteryReadings(type: UInt8, observedAt: Date) {
        let parts: [(SonyLowBatteryPolicy.Part, BatteryReading?)]
        let group: SonyLowBatteryPolicy.Group
        switch type {
        case 0x00, 0x08:
            group = .headphones
            parts = [(.headphones, batteries.single)]
        case 0x01, 0x09:
            group = .earbuds
            parts = [(.left, batteries.left), (.right, batteries.right)]
        case 0x02, 0x0A:
            group = .caseBattery
            parts = [(.caseBattery, batteries.caseBattery)]
            caseBatteryObservedAt = batteries.caseBattery == nil ? nil : observedAt
        default:
            return
        }
        var readings = lowBatteryReadings.filter {
            $0.part.group != group && (group == .caseBattery || $0.part.group == .caseBattery)
        }
        readings += parts.compactMap { part, value in
            guard let value, value.chargingState != .unknown else { return nil }
            if supportsConnectionStatus {
                if part == .left, leftConnected != true { return nil }
                if part == .right, rightConnected != true { return nil }
            }
            return SonyLowBatteryPolicy.Reading(part: part, level: value.level,
                                               isCharging: value.isCharging, observedAt: observedAt,
                                               reportedCaseThreshold: type == 0x0A ? value.lowBatteryThreshold : nil)
        }
        lowBatteryReadings = readings
    }

    // MARK: Equalizer during LDAC

    /// Whether Acouplet applies the equalizer itself while it streams LDAC: the WH-1000XM3 switches
    /// its own equalizer off for LDAC.
    var appliesEqualizerDuringLDAC: Bool {
        deviceModel == .whXM3 && equalizer.generation == .v1
            && equalizer.flatSettings?.layout == SonyEqualizerBand.legacy
    }

    #if !ACOUPLET_PUBLIC_APIS_ONLY
    /// Whether the graphic equalizer can replace the headphones' own. It doesn't depend on what the
    /// headphones report, so it keeps playing when the control link drops during LDAC.
    var supportsGraphicEqualizer: Bool { deviceModel == .whXM3 }

    var isPlayingGraphicEqualizer: Bool {
        isStreamingLDAC && supportsGraphicEqualizer && graphicEqualizerCommand != nil
    }
    #endif

    /// The curve for the LDAC media helper while Acouplet applies the equalizer, otherwise nil.
    var ldacEqualizerCurve: String? {
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        if isPlayingGraphicEqualizer { return graphicEqualizerCommand }
        #endif
        guard ldacEqualizerReport != nil else { return nil }
        return equalizer.settings?.ldacEqualizerCommand ?? "off"
    }

    /// Whether a preset can be chosen now. During LDAC that needs its curve, which the headphones
    /// don't report then: Acouplet knows the WH-1000XM3's presets, and learns others when the
    /// headphones report them outside LDAC.
    func equalizerPresetIsAvailable(_ preset: UInt8) -> Bool {
        ldacEqualizerReport == nil || equalizerLevels(for: preset) != nil
    }

    /// Called by LDAC when it starts and stops streaming to these headphones.
    func setLDACStreaming(_ streaming: Bool) {
        guard streaming != isStreamingLDAC else { return }
        isStreamingLDAC = streaming
        if streaming {
            equalizerRestoreWork?.cancel()
            equalizerRestoreWork = nil
            engageLDACEqualizer()
            return
        }
        guard let report = ldacEqualizerReport else { return }
        ldacEqualizerReport = nil
        pendingEqualizerRestore = report
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.equalizerRestoreWork = nil
                self.restoreEqualizerAfterLDAC()
            }
        }
        equalizerRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + ldacEqualizerRestoreDelay, execute: work)
    }

    private func headphoneEqualizerChosen() {
        #if !ACOUPLET_PUBLIC_APIS_ONLY
        headphoneEqualizerChoices.send()
        #endif
    }

    private func engageLDACEqualizer() {
        guard isStreamingLDAC, ldacEqualizerReport == nil, appliesEqualizerDuringLDAC,
              let preset = pendingEqualizerRestore?.first ?? equalizer.presetID else { return }
        let levels = pendingEqualizerRestore.map { Array($0.dropFirst(2)) }
            ?? equalizer.rawValues ?? equalizerLevels(for: preset) ?? []
        pendingEqualizerRestore = nil
        pendingManualEqualizerRestore = nil
        applyLDACEqualizer([preset, UInt8(levels.count)] + levels)
        Self.logger.info("Equalizer applied by Acouplet during LDAC; preset=\(String(format: "%02X", preset), privacy: .public)")
    }

    private func equalizerLevels(for preset: UInt8) -> [UInt8]? {
        if let levels = learnedEqualizerLevels[preset] ?? SonyEqualizer.whXM3PresetLevels[preset] { return levels }
        guard preset == EqualizerPreset.manual.rawValue, let flat = equalizer.flatSettings else { return nil }
        let center = UInt8((Int(flat.levelSteps) - 1) / 2)
        return Array(repeating: center, count: flat.layout.count)
    }

    private func applyLDACEqualizer(_ report: [UInt8]) {
        guard let inquiryType = equalizer.inquiryType else { return }
        ldacEqualizerReport = report
        parseEqualizer([0x59, inquiryType] + report)
    }

    private func equalizerReportParsed(_ payload: [UInt8]) {
        guard payload[0] == 0x57 || payload[0] == 0x59, ldacEqualizerReport == nil else { return }
        if let preset = equalizer.presetID, let levels = equalizer.rawValues, learnedEqualizerLevels[preset] != levels,
           !isStreamingLDAC {
            learnedEqualizerLevels[preset] = levels
            Self.logger.info("Equalizer curve learned; preset=\(String(format: "%02X", preset), privacy: .public) levels=\(levels.map(String.init).joined(separator: " "), privacy: .public)")
        }
        if isStreamingLDAC {
            engageLDACEqualizer()
        } else if let levels = pendingManualEqualizerRestore, equalizer.presetID == EqualizerPreset.manual.rawValue {
            pendingManualEqualizerRestore = nil
            if equalizer.rawValues != levels, var settings = equalizer.flatSettings {
                let center = (Int(settings.levelSteps) - 1) / 2
                settings.values = levels.map { Int($0) - center }
                setCustomEqualizer(settings)
            }
        } else if equalizerRestoreWork == nil, pendingEqualizerRestore != nil {
            restoreEqualizerAfterLDAC()
        }
    }

    // Puts the selection Acouplet applied during LDAC back on the headphones, so they keep it outside
    // LDAC. The shown state still holds that selection, not what the headphones have, so the preset is
    // always sent. A manual curve needs Manual selected first, then the curve once Manual is reported.
    private func restoreEqualizerAfterLDAC() {
        guard !isStreamingLDAC, let report = pendingEqualizerRestore, isReady, equalizer.canSelectPreset else { return }
        let preset = report[0], levels = Array(report.dropFirst(2))
        pendingEqualizerRestore = nil
        setEqualizerPreset(preset)
        if preset == EqualizerPreset.manual.rawValue, !levels.isEmpty { pendingManualEqualizerRestore = levels }
    }

    private func parseEqualizer(_ payload: [UInt8]) {
        guard payload.count >= 2, payload[1] == equalizer.inquiryType else { return }
        var payload = payload
        if let ldacEqualizerReport, payload[0] == 0x57 || payload[0] == 0x59 {
            // The headphones report their equalizer as off during LDAC; show what Acouplet applies instead.
            payload = Array(payload.prefix(2)) + ldacEqualizerReport
        }
        defer { equalizerReportParsed(payload) }
        var updated = equalizer
        guard updated.update(payload) else { return }
        let read = payload[0] == 0x57 && equalizerRead?.transmitted == true ? equalizerRead : nil
        if let read, !receivedAfter(read.transmissionOrdinal) { return }
        let waitingSync = settingRequests[.equalizerReadback]
        let waitingChange = settingRequests[.equalizer]
        if read != nil {
            equalizerRead = nil
            equalizerReadTimeout?.cancel()
            equalizerReadTimeout = nil
        }
        defer {
            if let read {
                if let waitingSync, read.requestID != waitingSync, settingRequests[.equalizerReadback] == waitingSync {
                    if let query = equalizer.parameterQueryPayload { send(query) }
                } else if let waitingChange, read.requestID != waitingChange,
                          settingRequests[.equalizer] == waitingChange, settingTimeouts[.equalizer] != nil {
                    if let query = equalizer.parameterQueryPayload { send(query) }
                } else if let unconfirmedEqualizerRequestID,
                          read.timedOut || read.unconfirmedRequestID != unconfirmedEqualizerRequestID {
                    if let query = equalizer.parameterQueryPayload { send(query) }
                }
            }
        }
        equalizer = updated
        if let settings = equalizer.settings {
            customEqualizer = settings
        }
        lastSyncDate = Date()
        if payload[0] == 0x59 || (read?.setting == .equalizer && read?.requestID == (settingRequests[.equalizer] ?? unconfirmedEqualizerRequestID)) {
            confirmSetting(.equalizer, value: settingValue(payload, setting: .equalizer))
        }
        if let read, !read.timedOut, let unconfirmedEqualizerRequestID,
           read.unconfirmedRequestID == unconfirmedEqualizerRequestID {
            confirmSetting(.equalizer, value: settingValue(payload, setting: .equalizer))
            unconfirmedChanges[.equalizer] = nil
            self.unconfirmedEqualizerRequestID = nil
        }
        if let read, read.setting == .equalizerReadback, let requestID = read.requestID,
           settingRequests[.equalizerReadback] == requestID {
            if (equalizer.generation == .v1 || equalizer.supportsULT), equalizer.settings == nil {
                failEqualizerReadback(message: String(localized: "The headphones did not report an equalizer curve."))
            } else {
                confirmSetting(.equalizerReadback, value: [])
                equalizerReadbackID = requestID
            }
        }
        if let equalizerPreset {
            Self.logger.info("Equalizer ready; preset=\(equalizerPreset.title, privacy: .public)")
        }
        if equalizer.supportsULT, payload[0] == 0x59 {
            send([0x5A, payload[1]])
            if equalizer.rawValues == nil, let query = equalizer.parameterQueryPayload { send(query) }
        }
    }

    private static func normalizedAddress(_ address: String) -> String {
        address.replacingOccurrences(of: "-", with: ":").uppercased()
    }

    private static func bluetoothAddress(_ bytes: [UInt8]) -> String? {
        guard bytes.count == 17, bytes.enumerated().allSatisfy({ index, byte in
            index % 3 == 2 ? byte == 0x3A
                : (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
        }) else { return nil }
        return String(decoding: bytes, as: UTF8.self).uppercased()
    }

    private func clearCommonConnectionRecovery() {
        if commonConnectionRecoveryAddress != nil {
            cancelScheduledRetry(resetAttempts: true)
            recoveryUsesBLE = nil
        }
        commonConnectionRecoveryAddress = nil
        commonConnectionBLETarget = nil
        commonConnectionHoldAddress = nil
        commonConnectionFailureWasConnected = nil
    }

    private func handleCommonConnection(_ payload: [UInt8]) -> Bool {
        guard protocolInformation?.generation == .v2,
              let event = SonyCommonConnection.parse(payload, supportedFunctions: supportedFunctions) else { return false }
        guard !isSystemSleeping, !isTerminating, powerOffState == nil, !isRunningHeadphoneTest else { return true }
        switch event {
        case .reconnectionRequest(.underConfirmation, _):
            recordDiagnostic("common connection reconnection under confirmation")
        case .reconnectionRequest(.execute, _):
            guard commonConnectionRecoveryAddress == nil, commonConnectionHoldAddress != address else { return true }
            transitionDevice = device
            transitionAddress = address
            transitionHash = bluetoothLEHash
            transitionPeripheralID = controlPeripheralID
            transitionModel = deviceModel
            transitionControlAddresses = controlAddresses
            recoveryClassicAddress = address
            commonConnectionRecoveryAddress = address
            commonConnectionBLETarget = expectedBLEIdentity
            recoveryUsesBLE = usesBluetoothLE
            retryAttempt = 0
            recordDiagnostic("common connection reconnection execute; transport=\(usesBluetoothLE ? "Bluetooth LE" : "RFCOMM")")
            closeSonyLink()
            linkState = .disconnected
            scheduleRetry()
        case .releaseGATT:
            #if DEBUG
            guard usesBluetoothLE else { return true }
            clearCommonConnectionRecovery()
            commonConnectionHoldAddress = address
            closeSonyLink()
            recoveryUsesBLE = nil
            connectionTransition?.recoveryFailed()
            multipointTransition?.recoveryFailed()
            updateConnectionModeTimeout()
            updateMultipointTimeout()
            linkState = .disconnected
            recordDiagnostic("common connection GATT released")
            #endif
        }
        return true
    }

    private func handleConnectionDirective(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[0] == 0x49 else { return false }
        guard powerOffState == nil, !isRunningHeadphoneTest else { return true }
        let useBLE: Bool
        switch payload[1] {
        case 0x0C:
            guard payload.count == 3, supportedFunctions.contains(0x40), payload[2] <= 1 else { return false }
            if connectionTransition?.receiveLEStandby(payload[2] == 0, session: controlSession) == true {
                cancelScheduledRetry(resetAttempts: true)
                recoveryUsesBLE = nil
                connectionModeError = nil
                updateConnectionModeTimeout()
            }
            return true
        case 0x0D:
            guard payload.count == 2, supportedFunctions.contains(0x40) else { return false }
            useBLE = usesBluetoothLE
        case 0x0F:
            guard payload.count == 2,
                  supportedFunctions.contains(0x40) || supportedFunctions.contains(0x41) || supportedFunctions2.contains(0x64) else { return false }
            useBLE = connectionTransition.map { $0.targetMode == .lowLatency } ?? usesBluetoothLE
        case 0x0E:
            guard payload.count == 20, supportedFunctions.contains(0x44), payload[2] <= 1,
                  let targetAddress = Self.bluetoothAddress(Array(payload[3..<20])) else { return false }
            useBLE = payload[2] == 1
            let knownAddresses = controlAddresses.union(transitionControlAddresses).union([Self.normalizedAddress(address)])
            guard knownAddresses.contains(targetAddress) else {
                connectionModeError = String(localized: "The requested control device could not be verified.")
                return true
            }
            if !useBLE { recoveryClassicAddress = targetAddress }
        default:
            return false
        }
        #if !DEBUG
        guard !useBLE else {
            connectionModeError = String(localized: "Bluetooth LE controls are unavailable in this version.")
            return true
        }
        #endif
        if transitionAddress == nil {
            transitionDevice = device
            transitionAddress = address
            transitionHash = bluetoothLEHash
            transitionPeripheralID = controlPeripheralID
            transitionModel = deviceModel
            transitionControlAddresses = controlAddresses
        }
        #if DEBUG
        guard !useBLE || transitionHash != nil else {
            connectionModeError = String(localized: "The headphones could not be identified. Reconnect them and try again.")
            return true
        }
        recoveryUsesBLE = useBLE
        #else
        recoveryUsesBLE = false
        #endif
        retryAttempt = 0
        closeSonyLink()
        linkState = .disconnected
        scheduleRetry()
        return true
    }

    private func handleMultipointDirective(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 2, payload[0] == 0x49,
              let connection = multipointConnection else { return false }
        guard powerOffState == nil, !isRunningHeadphoneTest else { return true }
        switch payload[1] {
        case 0x0C:
            return true
        case 0x0D:
            guard payload.count == 2, supportedFunctions.contains(0x40) else { return true }
        case 0x0F:
            guard payload.count == 2,
                  supportedFunctions.contains(0x40) || supportedFunctions.contains(0x41) || supportedFunctions2.contains(0x64) else { return true }
        case 0x0E:
            guard payload.count == 20, supportedFunctions.contains(0x44), payload[2] <= 1,
                  let target = Self.bluetoothAddress(Array(payload[3..<20])) else { return true }
            guard (payload[2] == 1) == connection.usesBLE, connection.controlAddresses.contains(target) else {
                finishMultipointRecovery(String(localized: "The requested control connection does not match the pending multipoint change."))
                return true
            }
        default:
            return false
        }
        Self.logger.notice("Multipoint control directive; session=\(self.controlSession) code=\(payload[1]) phase=\(self.multipointTransition?.diagnosticPhase ?? "none", privacy: .public)")
        guard multipointTransition?.phase != .queued else { return true }
        if multipointTransition?.isFinished == true,
           multipointTransition?.recheckAfterDirective(session: controlSession) != true { return true }
        closeSonyLink()
        linkState = .disconnected
        scheduleMultipointRecovery()
        return true
    }

    private func recoverClassicConnection() {
        guard !isSystemSleeping, powerOffState == nil, !isRunningHeadphoneTest, classicConnectionID == nil else { return }
        guard let targetAddress = recoveryClassicAddress ?? transitionAddress else {
            connectionModeError = String(localized: "The original Bluetooth connection is unavailable.")
            return
        }
        let logicalAddress = pinnedAddress ?? Self.normalizedAddress(targetAddress)
        #if DEBUG
        if isSimulated {
            address = logicalAddress
            isDeviceConnected = true
            beginHandshake()
            return
        }
        #endif
        let target: (any SonyBluetoothDevice)?
        if let transitionDevice, Self.normalizedAddress(transitionDevice.addressString ?? "") == Self.normalizedAddress(targetAddress) {
            target = transitionDevice
        } else {
            target = IOBluetoothDevice(addressString: targetAddress)
        }
        guard let target else {
            fail(String(localized: "The selected headphone connection is unavailable."))
            return
        }
        device = target
        address = logicalAddress
        deviceName = target.name ?? deviceName
        openClassicConnection(target, recovering: true)
    }

    private func openClassicConnection(_ target: any SonyBluetoothDevice, recovering: Bool) {
        guard let connection = beginClassicConnection(recovering: recovering) else { return }
        if target.isClassicConnected() {
            connection.complete(kIOReturnSuccess, true)
            return
        }
        let result = target.openConnection(connection)
        if result != kIOReturnSuccess { connection.complete(result, target.isClassicConnected()) }
    }

    private func beginClassicConnection(recovering: Bool) -> ClassicConnection? {
        guard !isSystemSleeping, classicConnectionID == nil else { return nil }
        let identifier = UUID()
        let session = controlSession
        linkState = .opening
        classicConnectionID = identifier
        let connection = ClassicConnection { [weak self] status, connected in
            guard let self else { return }
            self.classicConnections[identifier] = nil
            guard self.classicConnectionID == identifier, self.controlSession == session, !self.isSystemSleeping else { return }
            self.classicConnectionID = nil
            self.isDeviceConnected = connected
            guard status == kIOReturnSuccess || connected else {
                self.fail(recovering ? String(localized: "Could not reconnect the selected headphones.")
                    : String(localized: "No response. Check that the headphones are on."))
                return
            }
            if recovering { self.openSonyLink() }
            else {
                self.stage = .idle
                self.refresh()
            }
        }
        classicConnections[identifier] = connection
        return connection
    }

    @MainActor
    private final class ClassicConnection: NSObject {
        let complete: (IOReturn, Bool) -> Void

        init(complete: @escaping (IOReturn, Bool) -> Void) {
            self.complete = complete
        }

        @objc nonisolated
        func connectionComplete(_ device: IOBluetoothDevice, status: IOReturn) {
            Task { @MainActor in complete(status, device.isClassicConnected()) }
        }
    }

    private func finishConnectionRecoveryFailure() {
        cancelScheduledRetry(resetAttempts: false)
        recoveryUsesBLE = nil
        connectionTransition?.recoveryFailed()
        updateConnectionModeTimeout()
        if let commonConnectionRecoveryAddress {
            commonConnectionHoldAddress = commonConnectionRecoveryAddress
            commonConnectionFailureWasConnected = device?.isClassicConnected() ?? isDeviceConnected
            self.commonConnectionRecoveryAddress = nil
            commonConnectionBLETarget = nil
            multipointTransition?.recoveryFailed()
            updateMultipointTimeout()
            let message = String(localized: "Could not reconnect the selected headphones.")
            lastErrorMessage = message
            if !isReady { linkState = .failed(message) }
            return
        }
        connectionModeError = String(localized: "Controls could not reconnect. Reconnect the selected headphones to check the mode.")
    }

    private func fail(_ message: String) {
        Self.logger.error("\(message, privacy: .private)")
        closeSonyLink()
        linkState = .failed(message)
        lastErrorMessage = message
        isApplyingChange = false
        scheduleRetry()
    }

    private func handleOpenFailure(_ error: IOReturn) {
        let message = String(localized: "Could not open the headphone connection. Try again.")
        recordDiagnostic("RFCOMM open failed; status=\(error)", failure: true)
        Self.logger.error("Could not open headphone connection; status=\(error)")
        let automatically = cachedServiceOpenIsAutomatic
        closeSonyLink()
        if let automatically, let device {
            stage = .protocolInfo
            linkState = .opening
            scheduleHandshakeTimeout()
            discoverSonyService(on: device, automatically: automatically)
            return
        }
        linkState = .controlBusy
        lastErrorMessage = message
        scheduleRetry()
    }

    private func scheduleRetry() {
        guard commonConnectionHoldAddress != address else {
            cancelScheduledRetry(resetAttempts: false)
            return
        }
        guard !isSystemSleeping, powerOffState == nil, !isRunningHeadphoneTest else {
            cancelScheduledRetry(resetAttempts: false)
            return
        }
        guard canRecoverDeviceAction else {
            if commonConnectionRecoveryAddress != nil { finishConnectionRecoveryFailure() }
            else { cancelScheduledRetry(resetAttempts: false) }
            return
        }
        if multipointTransition?.phase == .recovering, commonConnectionRecoveryAddress == nil {
            scheduleMultipointRecovery()
            return
        }
        if multipointTransition?.phase == .failed, multipointConnection != nil, commonConnectionRecoveryAddress == nil {
            cancelScheduledRetry(resetAttempts: false)
            return
        }
        guard commonConnectionRecoveryAddress != nil || (connectionTransition?.phase != .failed && connectionTransition?.phase != .pairingRequired) else {
            cancelScheduledRetry(resetAttempts: false)
            return
        }
        retryWorkItem?.cancel()
        if connectionTransition?.phase == .recovering || recoveryUsesBLE != nil {
            let commonAddress = commonConnectionRecoveryAddress
            guard retryAttempt < (commonAddress == nil ? 2 : 1), let transitionAddress, !transitionAddress.isEmpty else {
                finishConnectionRecoveryFailure()
                return
            }
            #if DEBUG
            let preferred = recoveryUsesBLE ?? (connectionTransition?.targetMode == .lowLatency)
            let useBLE = commonAddress != nil ? preferred
                : connectionTransition?.generation == .v1 ? false : retryAttempt == 0 ? preferred : !preferred
            recoveryUsesBLE = preferred
            #else
            let useBLE = false
            recoveryUsesBLE = false
            #endif
            let delay = ReconnectBackoff.delay(forAttempt: retryAttempt)
            retryAttempt += 1
            nextRetryDate = Date().addingTimeInterval(delay)
            retrySecondsRemaining = Int(delay.rounded(.up))
            recordDiagnostic("retry scheduled; attempt=\(retryAttempt); delay=\(delay)s; transport=\(useBLE ? "Bluetooth LE" : "RFCOMM")")
            guard !isSimulated || commonAddress != nil else { return }
            let request = connectionRequestID
            let session = controlSession
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, !self.isSystemSleeping, self.controlSession == session,
                          self.connectionRequestID == request,
                          self.commonConnectionRecoveryAddress == commonAddress else { return }
                    if let commonAddress, self.address != commonAddress {
                        self.clearCommonConnectionRecovery()
                        return
                    }
                    self.retryWorkItem = nil
                    self.nextRetryDate = nil
                    self.retrySecondsRemaining = nil
                    #if DEBUG
                    if useBLE, commonAddress != nil {
                        guard let target = self.commonConnectionBLETarget,
                              self.openBluetoothLE(target: target, model: self.transitionModel) else {
                            self.finishConnectionRecoveryFailure()
                            return
                        }
                        return
                    }
                    if useBLE, let hash = self.transitionHash {
                        self.openBluetoothLE(target: .verified(hash: hash, peripheralIdentifier: self.transitionPeripheralID), model: self.transitionModel)
                        return
                    }
                    #endif
                    self.recoverClassicConnection()
                }
            }
            retryWorkItem = item
            if !isSimulated { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item) }
            return
        }
        guard reconnectAutomatically, isDeviceConnected || lastReadyTransportWasBluetoothLE else {
            nextRetryDate = nil
            retrySecondsRemaining = nil
            return
        }
        let delay = ReconnectBackoff.delay(forAttempt: retryAttempt)
        retryAttempt += 1
        nextRetryDate = Date().addingTimeInterval(delay)
        retrySecondsRemaining = Int(delay.rounded(.up))
        recordDiagnostic("retry scheduled; attempt=\(retryAttempt); delay=\(delay)s")
        guard !isSimulated else { return }
        let session = controlSession
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, !self.isSystemSleeping, self.controlSession == session,
                      self.reconnectAutomatically else { return }
                self.retryWorkItem = nil
                self.nextRetryDate = nil
                self.retrySecondsRemaining = nil
                self.refresh(shouldOpenLink: true)
            }
        }
        retryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelScheduledRetry(resetAttempts: Bool) {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        nextRetryDate = nil
        retrySecondsRemaining = nil
        if resetAttempts { retryAttempt = 0 }
    }

    private func updateRetryCountdown() {
        let remaining = nextRetryDate.map { max(0, Int($0.timeIntervalSinceNow.rounded(.up))) }
        if retrySecondsRemaining != remaining { retrySecondsRemaining = remaining }
    }

    var firmwareUpdateSession: UInt64? {
        guard !isSimulated, stage == .ready, isDeviceConnected, powerOffState == nil, !isRunningHeadphoneTest,
              let model = deviceInformation.model, model != .unknown else { return nil }
        return controlSession
    }

    func requestFirmwareUpdateIdentity() {
        guard stage == .ready, isReady, isDeviceConnected, powerOffState == nil, !isRunningHeadphoneTest,
              firmwareUpdateIdentity == nil, firmwareUpdateQueries.isEmpty,
              let model = deviceInformation.model, model != .unknown else { return }
        let queries: [[UInt8]]
        switch protocolInformation?.generation {
        case .v1:
            guard legacyControls?.supportedFunctions.contains(0x30) == true else { return }
            queries = [[0x36, 0x02], [0x36, 0x03]]
        case .v2:
            guard let query = SonyFirmwareUpdateIdentity.request(supportedFunctions: supportedFunctions) else { return }
            queries = [query]
        case nil:
            return
        }
        for query in queries {
            firmwareUpdateQueries[query] = 0
            send(query)
        }
    }

    private func receiveFirmwareUpdateIdentity(_ payload: [UInt8], type: UInt8) -> Bool {
        guard type == 0x0C, payload.count >= 2, payload[0] == 0x37,
              let ordinal = firmwareUpdateQueries[[0x36, payload[1]]], ordinal > 0, receivedAfter(ordinal) else { return false }
        if protocolInformation?.generation == .v1 {
            guard let value = SonyFirmwareUpdateIdentity.legacyValue(payload: payload, selector: payload[1]) else { return true }
            firmwareUpdateQueries[[0x36, payload[1]]] = 0
            legacyFirmwareUpdateValues[payload[1]] = value
            if let category = legacyFirmwareUpdateValues[0x02], let service = legacyFirmwareUpdateValues[0x03] {
                firmwareUpdateIdentity = SonyFirmwareUpdateIdentity(categoryID: category, serviceID: service)
            }
        } else {
            guard let identity = SonyFirmwareUpdateIdentity(payload: payload, selector: payload[1]) else { return true }
            firmwareUpdateQueries[[0x36, payload[1]]] = 0
            firmwareUpdateIdentity = identity
        }
        return true
    }

    private var displayFirmwareQuery: [UInt8]? {
        guard protocolInformation?.generation == .v2 else { return nil }
        return SonyDisplayFirmwareVersion.query(supportedFunctions: supportedFunctions)
    }

    private func resetFirmwareUpdateReads() {
        firmwareUpdateQueries = [:]
        legacyFirmwareUpdateValues = [:]
        firmwareUpdateIdentity = nil
    }

    private static func decodedFirmware(_ payload: [UInt8]) -> String? {
        guard payload.count > 3, payload[1] == 0x02, Int(payload[2]) == payload.count - 3 else { return nil }
        let value = String(bytes: payload.dropFirst(3), encoding: .utf8)?
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private func parseFirmware(_ payload: [UInt8]) {
        guard let value = Self.decodedFirmware(payload) else { return }
        firmwareVersion = value
        lastSyncDate = Date()
        Self.logger.info("Firmware ready; version=\(value, privacy: .public)")
    }

    @objc nonisolated
    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel, status error: IOReturn) {
        DispatchQueue.main.async { self.classicChannelOpenComplete(rfcommChannel, status: error) }
    }

    func classicChannelOpenComplete(_ rfcommChannel: any RFCOMMChannel, status error: IOReturn) {
        recordDiagnostic("RFCOMM open callback; status=\(error); current=\(channel === rfcommChannel)")
        if let retiringIO = retiringChannelIO[ObjectIdentifier(rfcommChannel)] {
            retiringIO.didOpen(status: error)
            return
        }
        guard channel === rfcommChannel else { return }
        channelIO?.didOpen(status: error)
        guard error == kIOReturnSuccess else {
            handleOpenFailure(error)
            return
        }
        cachedServiceOpenIsAutomatic = nil
        channel = rfcommChannel
        beginHandshake()
    }

    @objc nonisolated
    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel, data dataPointer: UnsafeMutableRawPointer, length dataLength: Int) {
        let copied = Data(bytes: dataPointer, count: dataLength)
        DispatchQueue.main.async { self.classicChannelData(rfcommChannel, data: copied) }
    }

    func classicChannelData(_ rfcommChannel: any RFCOMMChannel, data: Data) {
        guard channel === rfcommChannel else { return }
        receiveClassic(data)
    }

    @objc nonisolated
    func rfcommChannelWriteComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel,
                                    refcon: UnsafeMutableRawPointer?, status: IOReturn) {
        guard let refcon else { return }
        let identifier = UInt(bitPattern: refcon)
        DispatchQueue.main.async { self.classicChannelWriteComplete(rfcommChannel, identifier: identifier, status: status) }
    }

    func classicChannelWriteComplete(_ rfcommChannel: any RFCOMMChannel, identifier: UInt?, status: IOReturn) {
        guard let identifier, let write = classicWrites.removeValue(forKey: identifier) else { return }
        write.timeout.cancel()
        guard channel === rfcommChannel, controlSession == write.session else { return }
        guard status == kIOReturnSuccess else {
            fail(String(localized: "Could not send to headphones (\(status))"))
            return
        }
        write.completion()
        drainClassicIncomingData(rfcommChannel, session: write.session)
    }

    private func drainClassicIncomingData(_ rfcommChannel: any RFCOMMChannel, session: UInt64) {
        guard channel === rfcommChannel, controlSession == session,
              !classicIncomingData.isEmpty,
              !classicWrites.values.contains(where: { $0.session == controlSession && $0.waitsForResponse && $0.hasStarted }) else { return }
        let pending = classicIncomingData
        classicIncomingData.removeAll(keepingCapacity: false)
        classicIncomingDataLength = 0
        for received in pending {
            guard controlSession == session else { return }
            receive(received.data, transmissionID: received.transmissionID, transmissionOrdinal: received.transmissionOrdinal)
        }
    }

    @objc nonisolated
    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel) {
        DispatchQueue.main.async { self.classicChannelClosed(rfcommChannel) }
    }

    func classicChannelClosed(_ rfcommChannel: any RFCOMMChannel) {
        recordDiagnostic("RFCOMM close callback; current=\(channel === rfcommChannel)")
        for (identifier, write) in classicWrites where write.channel === rfcommChannel {
            write.timeout.cancel()
            classicWrites[identifier] = nil
        }
        if let retiringIO = retiringChannelIO[ObjectIdentifier(rfcommChannel)] {
            retiringIO.didClose()
            return
        }
        guard channel === rfcommChannel else { return }
        channelIO?.didClose()
        closeSonyLink()
        isDeviceConnected = device?.isClassicConnected() ?? false
        Self.logger.info("Sony control link closed; Classic connected at callback=\(self.isDeviceConnected)")
        if isDeviceConnected {
            controlLinkClosedByHeadphonesAt = Date()
            linkState = .controlBusy
            let message = String(localized: "The headphone controls disconnected.")
            lastErrorMessage = message
            controlLinkLossMessage = message
            scheduleRetry()
        } else {
            linkState = .disconnected
            if multipointTransition?.phase == .recovering || connectionTransition?.phase == .recovering || recoveryUsesBLE != nil {
                scheduleRetry()
            }
        }
    }
}
