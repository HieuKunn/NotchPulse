import Foundation
import Observation

struct FaceSample: Codable, Equatable, Sendable {
    let embedding: [Float]
    /// Which guided-enrollment pose this came from, or nil for untagged captures (e.g. Face Lab's manual capture).
    let pose: String?
    let capturedAt: Date
    /// Vision's capture-quality score (0...1), or nil if unavailable.
    let quality: Float?
}

extension FaceSample {
    /// Lives here rather than in a view so Face Lab's debug list and the settings tick strip can't drift apart.
    enum QualityTier {
        /// No score recorded. Never counted as poor.
        case unrated
        case poor
        case fair
        case good
    }

    var qualityTier: QualityTier {
        guard let quality else { return .unrated }
        if quality < 0.4 { return .poor }
        if quality < 0.5 { return .fair }
        return .good
    }
}

enum FaceEnrollmentActionAvailability: Equatable, Sendable {
    case unreadable(reason: String)
    case readyToSetup
    case readyWithIdentities(count: Int)
    case flowInProgress

    var canSetup: Bool {
        self == .readyToSetup
    }

    var canAddFace: Bool {
        if case .readyWithIdentities = self { return true }
        return false
    }

    var canRecapture: Bool {
        if case .readyWithIdentities = self { return true }
        return false
    }

    var canDelete: Bool {
        if case .readyWithIdentities = self { return true }
        return false
    }

    var canToggleIdentity: Bool {
        if case .readyWithIdentities = self { return true }
        return false
    }
}

struct FaceIdentity: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var samples: [FaceSample]
    /// Which `FaceEmbedder.modelIdentifier` produced these samples — different models' embeddings live in unrelated
    /// vector spaces. See `isStale(comparedTo:)`.
    var modelIdentifier: String
    var embeddingDimension: Int
    var createdAt: Date
    /// Turning off keeps the enrollment intact but excludes it from `activeIdentities`, which unlock scores against.
    var isEnabled: Bool

    init(
        id: UUID,
        name: String,
        samples: [FaceSample],
        modelIdentifier: String,
        embeddingDimension: Int,
        createdAt: Date,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.samples = samples
        self.modelIdentifier = modelIdentifier
        self.embeddingDimension = embeddingDimension
        self.createdAt = createdAt
        self.isEnabled = isEnabled
    }

    /// Hand-written so `isEnabled` defaults to `true` when absent — a synthesized decoder would throw on a missing
    /// key and, since the whole store decodes as one array, lose every identity in it.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        samples = try container.decode([FaceSample].self, forKey: .samples)
        modelIdentifier = try container.decode(String.self, forKey: .modelIdentifier)
        embeddingDimension = try container.decode(Int.self, forKey: .embeddingDimension)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    }

    /// Pure frontal template averaged exclusively from `.center` samples, free of
    /// drift from the 16 angled enrollment poses.
    nonisolated var frontalTemplate: [Float]? {
        let centerSamples = samples.filter { $0.pose == "center" }
        guard !centerSamples.isEmpty else { return nil }
        return FaceEmbedding.average(centerSamples.map(\.embedding))
    }

    /// The single vector actually compared against at recognition time.
    nonisolated var template: [Float]? {
        let centerSamples = samples.filter { $0.pose == "center" }
        if !centerSamples.isEmpty && samples.count > centerSamples.count {
            guard let centerVec = FaceEmbedding.average(centerSamples.map(\.embedding)),
                  let allVec = FaceEmbedding.average(samples.map(\.embedding)) else {
                return FaceEmbedding.average(samples.map(\.embedding))
            }
            // Anchor template firmly on frontal center gaze (55%) while incorporating multi-angle poses (45%)
            var weighted = [Float](repeating: 0, count: centerVec.count)
            for i in 0..<centerVec.count {
                weighted[i] = centerVec[i] * 0.55 + allVec[i] * 0.45
            }
            return FaceEmbedding.l2Normalized(weighted)
        }
        return FaceEmbedding.average(samples.map(\.embedding))
    }

    /// True if samples came from a different embedder than the one currently active — should prompt re-enrollment.
    nonisolated func isStale(comparedTo embedder: FaceEmbedder) -> Bool {
        if embeddingDimension != embedder.embeddingDimension {
            return true
        }
        if modelIdentifier == embedder.modelIdentifier {
            return false
        }
        let isArcFaceStored = modelIdentifier.hasPrefix("arcface") || modelIdentifier.contains("w600k")
        let isArcFaceActive = embedder.modelIdentifier.hasPrefix("arcface") || embedder.modelIdentifier.contains("w600k")
        if isArcFaceStored && isArcFaceActive {
            return false
        }
        return true
    }

    nonisolated func isStale(comparedToModelIdentifier identifier: String) -> Bool {
        if modelIdentifier == identifier {
            return false
        }
        let isArcFaceStored = modelIdentifier.hasPrefix("arcface") || modelIdentifier.contains("w600k")
        let isArcFaceActive = identifier.hasPrefix("arcface") || identifier.contains("w600k")
        if isArcFaceStored && isArcFaceActive {
            return false
        }
        return true
    }
}

enum NotchPulseFaceEnrollmentStoreError: LocalizedError {
    case storeUnreadable

    var errorDescription: String? {
        switch self {
        case .storeUnreadable:
            return "Your enrolled faces couldn't be read, so nothing was saved — writing now would overwrite them."
        }
    }
}

@Observable
@MainActor
final class NotchPulseFaceEnrollmentStore {
    /// Shared so the Face Lab tab and onboarding window observe and persist the same identities, not diverging copies.
    static let shared = NotchPulseFaceEnrollmentStore()

    private(set) var identities: [FaceIdentity] = []
    /// True until a successful load — distinguishes "nothing enrolled yet" from "locked, needs Touch ID."
    private(set) var isLocked = true

    /// Non-nil when unlocked but the encrypted store still couldn't be read (decrypt/decode failure, not a missing key) —
    /// unlike `isLocked`, unlocking again won't fix this.
    private(set) var loadFailure: String?

    /// False until a load succeeds. Guards `persist()` so an unreadable store is never overwritten by an empty array.
    private var hasLoadedSuccessfully = false

    /// Everyone the user hasn't switched off — what unlock actually scores against. `identities` stays the full list.
    var activeIdentities: [FaceIdentity] {
        identities.filter(\.isEnabled)
    }

    /// True if there is at least one active enrolled face identity.
    var hasEnrolledFace: Bool {
        !activeIdentities.isEmpty
    }

    /// Pure helper to determine what enrollment/management actions are permitted given store and flow state.
    nonisolated static func determineActionAvailability(
        loadFailure: String?,
        identitiesCount: Int,
        isFlowRunning: Bool
    ) -> FaceEnrollmentActionAvailability {
        if let loadFailure {
            return .unreadable(reason: loadFailure)
        }
        if isFlowRunning {
            return .flowInProgress
        }
        if identitiesCount == 0 {
            return .readyToSetup
        }
        return .readyWithIdentities(count: identitiesCount)
    }

    private var lastReloadAttempt: Date = .distantPast

    private init() {
        reloadIfUnlocked()
        // Reload whenever the session key changes, regardless of call site, so this store can't go stale
        // relative to whichever UI changed the session.
        NotificationCenter.default.addObserver(
            forName: .secureCredentialSessionDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadIfUnlocked()
            }
        }
    }

    /// Re-attempts loading from encrypted storage.
    func reloadIfUnlocked() {
        guard NotchPulseVault.isSessionUnlocked else {
            isLocked = true
            hasLoadedSuccessfully = false
            return
        }

        do {
            let loaded = try NotchPulseSecureFaceStore.load()
            identities = loaded
            hasLoadedSuccessfully = true
            loadFailure = nil
            isLocked = false
        } catch {
            hasLoadedSuccessfully = false
            loadFailure = error.localizedDescription
            if case NotchPulseVaultError.sessionLocked = error {
                isLocked = true
            } else {
                // Keep existing in-memory identities intact across transient wake errors rather than wiping to empty array
                if identities.isEmpty {
                    identities = []
                }
                isLocked = false
            }
        }
    }

    /// Adds one captured sample to `name`'s identity (creating it if new). Existing samples from a different embedder
    /// are discarded first, since mixing them would corrupt the template.
    @discardableResult
    func addSample(name: String, embedding: [Float], embedder: FaceEmbedder, pose: String? = nil, quality: Float? = nil) throws -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let sample = FaceSample(embedding: embedding, pose: pose, capturedAt: Date(), quality: quality)

        var updated = identities
        if let index = updated.firstIndex(where: { $0.name == trimmed }) {
            if updated[index].modelIdentifier != embedder.modelIdentifier {
                updated[index].samples = [sample]
            } else {
                updated[index].samples.append(sample)
            }
            updated[index].modelIdentifier = embedder.modelIdentifier
            updated[index].embeddingDimension = embedder.embeddingDimension
        } else {
            updated.append(FaceIdentity(
                id: UUID(),
                name: trimmed,
                samples: [sample],
                modelIdentifier: embedder.modelIdentifier,
                embeddingDimension: embedder.embeddingDimension,
                createdAt: Date()
            ))
        }
        try persist(updated)
        identities = updated
        return true
    }

    /// Commits a whole guided enrollment in a single write. When `existingID` names a known identity, its samples are
    /// replaced wholesale (a recapture is a redo, not an append) and it can be renamed since matching is by id.
    @discardableResult
    func commitEnrollment(
        replacing existingID: UUID?,
        name: String,
        samples: [FaceSample],
        embedder: FaceEmbedder
    ) throws -> FaceIdentity? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !samples.isEmpty else { return nil }

        // Local copy, only assigned once the write succeeds — otherwise a locked session would show an unsaved save.
        var updated = identities
        let committed: FaceIdentity
        if let existingID, let index = updated.firstIndex(where: { $0.id == existingID }) {
            updated[index].name = trimmed
            updated[index].samples = samples
            updated[index].modelIdentifier = embedder.modelIdentifier
            updated[index].embeddingDimension = embedder.embeddingDimension
            committed = updated[index]
        } else {
            // Also the fallback if `existingID` no longer resolves (deleted mid-flow) — saving as new beats discarding.
            committed = FaceIdentity(
                id: UUID(),
                name: trimmed,
                samples: samples,
                modelIdentifier: embedder.modelIdentifier,
                embeddingDimension: embedder.embeddingDimension,
                createdAt: Date()
            )
            updated.append(committed)
        }
        try persist(updated)
        identities = updated
        return committed
    }

    /// Case- and diacritic-insensitive, unlike `addSample`'s exact match: "alex"/"Alex"/"Álex" are one person to the
    /// user even though storage would treat them as separate identities. `excluding` lets a recapture keep its own name.
    func nameIsTaken(_ name: String, excluding id: UUID? = nil) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return identities.contains {
            $0.id != id
                && $0.name.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
    }

    /// Reverts the in-memory flag if the encrypted write fails, rather than showing a toggle state that isn't on disk.
    func setEnabled(_ isEnabled: Bool, for identityID: UUID) throws {
        guard let index = identities.firstIndex(where: { $0.id == identityID }) else { return }
        let previous = identities[index].isEnabled
        guard previous != isEnabled else { return }
        identities[index].isEnabled = isEnabled
        do {
            try persist()
        } catch {
            identities[index].isEnabled = previous
            throw error
        }
    }

    func delete(_ identity: FaceIdentity) throws {
        let updated = identities.filter { $0.id != identity.id }
        try persist(updated)
        identities = updated
    }

    /// Removes the file outright (rather than writing an empty array) — the teardown path when the session key
    /// itself is being removed, so no orphaned encrypted file is left behind for the next setup to trip over.
    func deleteAll() throws {
        try NotchPulseSecureFaceStore.deleteAll()
        identities.removeAll()
        loadFailure = nil
        hasLoadedSuccessfully = true
        isLocked = false
    }

    private func persist() throws {
        try persist(identities)
    }

    private func persist(_ updated: [FaceIdentity]) throws {
        // Refuses to write when the last load failed, so an unreadable store can't be silently replaced by an empty array.
        guard hasLoadedSuccessfully, !isLocked, loadFailure == nil else {
            throw NotchPulseFaceEnrollmentStoreError.storeUnreadable
        }
        try NotchPulseSecureFaceStore.save(updated)
    }
}
