import XCTest
import GalleryCore

final class DeletionEligibilityTests: XCTestCase {
    private let verifiedAt = Fixtures.captureDate.addingTimeInterval(3_600)

    private func rendition(
        _ role: RenditionRole = .original,
        level: CompressionLevel = .looksIdentical,
        verified: Bool? = true,
        verifiedAt: Date? = nil,
        deletedAt: Date? = nil,
        masterSHA256: String? = nil
    ) -> Rendition {
        var record: VerificationRecord?
        if let verified {
            var made = Fixtures.verification(passed: verified)
            made.verifiedAt = verifiedAt ?? self.verifiedAt
            record = made
        }
        var made = Fixtures.rendition(role: role, verification: record)
        made.level = level
        made.originalDeletedAt = deletedAt
        if level == .untouched {
            made.masterSHA256 = made.originalSHA256
        }
        if let masterSHA256 {
            made.masterSHA256 = masterSHA256
        }
        return made
    }

    private func sidecar(_ renditions: [Rendition]) -> Sidecar {
        Fixtures.sidecar(renditions: renditions)
    }

    private func facts(
        assetExists: Bool = true,
        hasEdit: Bool = false,
        roles: [RenditionRole] = [.original],
        resource: PhotosResourceMatch = .same,
        stage: DeletionStage = .beforeDelete,
        masterExists: Bool = true,
        hashMatches: Bool = true
    ) -> DeletionFacts {
        DeletionFacts(
            stage: stage,
            assetExists: assetExists,
            assetHasEdit: hasEdit,
            photosResources: Dictionary(uniqueKeysWithValues: roles.map { ($0, resource) }),
            masterExists: Dictionary(uniqueKeysWithValues: roles.map { ($0, masterExists) }),
            masterHashMatches: Dictionary(uniqueKeysWithValues: roles.map { ($0, hashMatches) })
        )
    }

    private let changed = "changed in Photos since it was converted — convert it again"
    private let unread = "its original could not be read from Photos"
    private let inICloud = "its original is only in iCloud: open it in Photos to download it, then try again"

    func testAVerifiedIntactItemIsEligible() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts()), .eligible)
    }

    func testATrashedItemIsBlockedBeforeAnythingElse() {
        var trashed = sidecar([rendition()])
        trashed.trashedAt = Fixtures.captureDate
        XCTAssertEqual(DeletionEligibility.evaluate(trashed, facts: facts()), .blocked("in Recently Deleted"))
        XCTAssertEqual(DeletionEligibility.evaluate(trashed, facts: facts(assetExists: false)),
                       .blocked("in Recently Deleted"))
        trashed.renditions = []
        XCTAssertEqual(DeletionEligibility.evaluate(trashed, facts: facts()), .blocked("in Recently Deleted"))
    }

    func testMissingAssetIsBlocked() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts(assetExists: false)),
                       .blocked("original is no longer in Photos"))
    }

    func testEditWithoutAnEditedRenditionIsBlocked() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts(hasEdit: true)),
                       .blocked("edited version has not been converted"))
    }

    func testEditWithBothRenditionsIsEligible() {
        let s = sidecar([rendition(.original), rendition(.edited)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(hasEdit: true, roles: [.original, .edited])), .eligible)
    }

    func testUnverifiedRenditionIsBlocked() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition(verified: nil)]), facts: facts()),
                       .blocked("not verified"))
    }

    func testRenditionWhoseVerificationFailedIsBlocked() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition(verified: false)]), facts: facts()),
                       .blocked("not verified"))
    }

    func testOneUnverifiedRenditionAmongTwoIsBlocked() {
        let s = sidecar([rendition(.original), rendition(.edited, verified: nil)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(hasEdit: true, roles: [.original, .edited])),
                       .blocked("not verified"))
    }

    func testUntouchedRenditionNeedsNoVerification() {
        let s = sidecar([rendition(level: .untouched, verified: nil)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts()), .eligible)
    }

    func testUntouchedRenditionThatIsNotAByteCopyIsNotVerified() {
        let s = sidecar([rendition(level: .untouched, verified: nil, masterSHA256: String(repeating: "ee", count: 32))])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts()), .blocked("not verified"))
    }

    func testUntouchedOriginalWithAConvertedEditIsEligible() {
        let s = sidecar([rendition(.original, level: .untouched, verified: nil), rendition(.edited)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(hasEdit: true, roles: [.original, .edited])), .eligible)
    }

    func testUntouchedOriginalWithAMismatchedCopyBlocksEvenWhenTheEditIsVerified() {
        let bad = rendition(.original, level: .untouched, verified: nil, masterSHA256: String(repeating: "ee", count: 32))
        let s = sidecar([bad, rendition(.edited)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(hasEdit: true, roles: [.original, .edited])),
                       .blocked("not verified"))
    }

    func testAnItemWithNoRenditionsHasNoConvertedOriginal() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([]), facts: facts(roles: [])),
                       .blocked("original has not been converted"))
    }

    func testEditedOnlySidecarIsBlockedWithAnEditInPhotos() {
        let s = sidecar([rendition(.edited)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(hasEdit: true, roles: [.edited])),
                       .blocked("original has not been converted"))
    }

    func testEditedOnlySidecarIsBlockedWithoutAnEditInPhotos() {
        let s = sidecar([rendition(.edited)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(hasEdit: false, roles: [.edited])),
                       .blocked("original has not been converted"))
    }

    func testMissingAssetStillWinsOverAnUnconvertedOriginal() {
        let s = sidecar([rendition(.edited)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(assetExists: false, roles: [.edited])),
                       .blocked("original is no longer in Photos"))
    }

    // The device case: Photos moved the asset's modification date long after the check, with
    // nothing changed. The facts carry no date, only what the resource holds.
    func testAnItemVerifiedLongAgoWithTheSameOriginalIsEligible() {
        let s = sidecar([rendition(verifiedAt: Fixtures.captureDate)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(resource: .same)), .eligible)
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(resource: .same, stage: .listing)), .eligible)
    }

    func testAnOriginalWhoseContentDiffersIsBlocked() {
        let s = sidecar([rendition()])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(resource: .different)), .blocked(changed))
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(resource: .different, stage: .listing)),
                       .blocked(changed))
    }

    func testAnOriginalThatCouldNotBeReadBlocksBeforeDeleting() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts(resource: .unknown)),
                       .blocked(unread))
    }

    func testARoleWithNoResourceFactCountsAsUnread() {
        let s = sidecar([rendition(.original), rendition(.edited)])
        var f = facts(hasEdit: true, roles: [.original, .edited])
        f.photosResources[.edited] = nil
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(unread))
    }

    func testTheListOffersAnItemWhoseOriginalIsNotKnownYet() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]),
                                                    facts: facts(resource: .unknown, stage: .listing)), .eligible)
        var f = facts(stage: .listing)
        f.photosResources = [:]
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: f), .eligible)
    }

    func testOneChangedRoleAmongTwoBlocksAndWinsOverAnUnreadOne() {
        let s = sidecar([rendition(.original), rendition(.edited)])
        var f = facts(hasEdit: true, roles: [.original, .edited])
        f.photosResources[.edited] = .different
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(changed))
        f.photosResources[.original] = .unknown
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(changed))
        f.stage = .listing
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(changed))
    }

    func testAnUntouchedCopyIsJudgedByItsOriginalToo() {
        let s = sidecar([rendition(level: .untouched, verified: nil)])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(resource: .different)), .blocked(changed))
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts(resource: .unknown)), .blocked(unread))
    }

    // Reverted in Photos: the edit the vault holds no longer exists there, so only the original
    // has to be the bytes converted.
    func testARevertedEditDoesNotBlockAVerifiedOriginal() {
        let s = sidecar([rendition(.original), rendition(.edited)])
        for stage in [DeletionStage.listing, .beforeDelete] {
            var f = facts(hasEdit: false, roles: [.original, .edited], stage: stage)
            f.photosResources[.edited] = .different
            XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .eligible)
            f.photosResources[.edited] = nil
            XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .eligible)
            f.photosResources[.original] = .different
            XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(changed))
        }
        var f = facts(hasEdit: false, roles: [.original, .edited])
        f.photosResources[.original] = .unknown
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(unread))
    }

    func testAnEditWhoseVideoCannotBeReadStillBlocks() {
        let s = sidecar([rendition(.original), rendition(.edited)])
        for stage in [DeletionStage.listing, .beforeDelete] {
            var f = facts(hasEdit: true, roles: [.original, .edited], stage: stage)
            f.photosResources[.edited] = .different
            XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(changed))
        }
        var f = facts(hasEdit: true, roles: [.original, .edited])
        f.photosResources[.edited] = .unknown
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(unread))
    }

    func testAnOriginalOnlyInICloudSaysHowToFixIt() {
        let s = sidecar([rendition(.original), rendition(.edited)])
        var f = facts(hasEdit: true, roles: [.original, .edited])
        f.photosResources[.edited] = .onlyInICloud
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(inICloud))
        f.photosResources[.original] = .unknown
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(inICloud))
        f.photosResources[.original] = .different
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked(changed))
        f.photosResources[.original] = .same
        f.stage = .listing
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .eligible)
    }

    func testAnEditWithoutAnEditedRenditionBlocksInTheListToo() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts(hasEdit: true, stage: .listing)),
                       .blocked("edited version has not been converted"))
    }

    func testEveryOtherRuleStillBlocksInTheList() {
        var trashed = sidecar([rendition()])
        trashed.trashedAt = Fixtures.captureDate
        let listing = facts(stage: .listing)
        XCTAssertEqual(DeletionEligibility.evaluate(trashed, facts: listing), .blocked("in Recently Deleted"))
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts(assetExists: false, stage: .listing)),
                       .blocked("original is no longer in Photos"))
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition(.edited)]),
                                                    facts: facts(roles: [.edited], stage: .listing)),
                       .blocked("original has not been converted"))
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition(verified: nil)]), facts: listing),
                       .blocked("not verified"))
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts(stage: .listing, masterExists: false)),
                       .blocked("converted file is missing"))
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts(stage: .listing, hashMatches: false)),
                       .blocked("converted file is damaged"))
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition(deletedAt: verifiedAt)]), facts: listing),
                       .blocked("already deleted"))
    }

    func testContentMatchesOnlyWhenEveryRenditionOfTheRoleWasMadeFromIt() {
        let made = rendition()
        let hash = made.originalSHA256
        XCTAssertEqual(PhotosResourceMatch.content(sha256: hash, renditions: [made]), .same)
        XCTAssertEqual(PhotosResourceMatch.content(sha256: hash.uppercased(), renditions: [made]), .same)
        XCTAssertEqual(PhotosResourceMatch.content(sha256: String(repeating: "00", count: 32), renditions: [made]),
                       .different)
        var other = made
        other.originalSHA256 = String(repeating: "00", count: 32)
        XCTAssertEqual(PhotosResourceMatch.content(sha256: hash, renditions: [made, other]), .different)
        XCTAssertEqual(PhotosResourceMatch.content(sha256: nil, renditions: [made]), .unknown)
        XCTAssertEqual(PhotosResourceMatch.content(sha256: hash, renditions: []), .unknown)
    }

    func testSizeMatchesOnlyWhenEveryRenditionOfTheRoleHasIt() {
        let made = rendition()
        XCTAssertEqual(PhotosResourceMatch.size(made.originalSize, renditions: [made]), .same)
        XCTAssertEqual(PhotosResourceMatch.size(made.originalSize + 1, renditions: [made]), .different)
        var other = made
        other.originalSize += 1
        XCTAssertEqual(PhotosResourceMatch.size(made.originalSize, renditions: [made, other]), .different)
        XCTAssertEqual(PhotosResourceMatch.size(nil, renditions: [made]), .unknown)
        XCTAssertEqual(PhotosResourceMatch.size(made.originalSize, renditions: []), .unknown)
    }

    func testMissingMasterIsBlocked() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts(masterExists: false)),
                       .blocked("converted file is missing"))
    }

    func testMasterWithoutAnyFactIsTreatedAsMissing() {
        var f = facts()
        f.masterExists = [:]
        f.masterHashMatches = [:]
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: f),
                       .blocked("converted file is missing"))
    }

    func testOneMissingMasterAmongTwoIsBlocked() {
        let s = sidecar([rendition(.original), rendition(.edited)])
        var f = facts(hasEdit: true, roles: [.original, .edited])
        f.masterExists[.edited] = false
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked("converted file is missing"))
    }

    func testDamagedMasterIsBlocked() {
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: facts(hashMatches: false)),
                       .blocked("converted file is damaged"))
    }

    func testMasterWhoseHashWasNotCheckedIsTreatedAsDamaged() {
        var f = facts()
        f.masterHashMatches = [:]
        XCTAssertEqual(DeletionEligibility.evaluate(sidecar([rendition()]), facts: f), .blocked("converted file is damaged"))
    }

    func testAlreadyDeletedIsBlocked() {
        let s = sidecar([rendition(deletedAt: verifiedAt.addingTimeInterval(60))])
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: facts()), .blocked("already deleted"))
    }

    func testASidecarFileThatSaysWhatTheRowSaysAgrees() {
        let s = sidecar([rendition()])
        XCTAssertEqual(DeletionEligibility.agreement(indexed: s, file: .found(s)), .eligible)
    }

    func testAMissingOrUnreadableSidecarFileBlocks() {
        let s = sidecar([rendition()])
        XCTAssertEqual(DeletionEligibility.agreement(indexed: s, file: .missing),
                       .blocked("its sidecar file is missing from the vault"))
        XCTAssertEqual(DeletionEligibility.agreement(indexed: s, file: .unreadable),
                       .blocked("its sidecar file cannot be read"))
    }

    func testAFileTrashedBehindTheRowsBackBlocks() {
        let row = sidecar([rendition()])
        var file = row
        file.trashedAt = Fixtures.captureDate
        XCTAssertEqual(DeletionEligibility.agreement(indexed: row, file: .found(file)), .blocked("in Recently Deleted"))
        XCTAssertEqual(DeletionEligibility.agreement(indexed: file, file: .found(row)), .blocked("in Recently Deleted"))
        XCTAssertEqual(DeletionEligibility.agreement(indexed: file, file: .found(file)), .blocked("in Recently Deleted"))
    }

    func testAnyOtherDifferenceBetweenFileAndRowBlocks() {
        let row = sidecar([rendition()])
        var file = row
        file.renditions[0].masterSHA256 = String(repeating: "ee", count: 32)
        guard case .blocked = DeletionEligibility.agreement(indexed: row, file: .found(file)) else {
            return XCTFail("a different master hash in the file must block")
        }
        var other = row
        other.itemID = UUID()
        XCTAssertEqual(DeletionEligibility.agreement(indexed: row, file: .found(other)),
                       .blocked("its sidecar file belongs to another item"))
    }

    func testBackupCoversTheItemOnlyWhenEveryRenditionHasOneOfItsOwnOriginal() {
        let early = Fixtures.captureDate.addingTimeInterval(100)
        let late = Fixtures.captureDate.addingTimeInterval(900)
        var original = rendition(.original)
        var edited = rendition(.edited)
        original.originalBackup = OriginalBackup(pcName: "Desk", sha256: original.originalSHA256.uppercased(),
                                                 backedUpAt: early)
        XCTAssertNil(DeletionEligibility.backup(of: sidecar([original, edited])))
        XCTAssertEqual(DeletionEligibility.backup(of: sidecar([original])),
                       BackupSummary(pcNames: ["Desk"], backedUpAt: early))

        edited.originalBackup = OriginalBackup(pcName: "Attic", sha256: edited.originalSHA256, backedUpAt: late)
        let both = DeletionEligibility.backup(of: sidecar([original, edited]))
        XCTAssertEqual(both, BackupSummary(pcNames: ["Attic", "Desk"], backedUpAt: late))
        XCTAssertEqual(both?.pcText, "Attic and Desk")

        edited.originalBackup?.sha256 = String(repeating: "00", count: 32)
        XCTAssertNil(DeletionEligibility.backup(of: sidecar([original, edited])))
        XCTAssertNil(DeletionEligibility.backup(of: sidecar([])))
    }

    func testFirstMatchWins() {
        let s = sidecar([rendition(verified: nil, deletedAt: verifiedAt)])
        let f = facts(assetExists: false, hasEdit: true, masterExists: false, hashMatches: false)
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: f), .blocked("original is no longer in Photos"))

        var g = f
        g.assetExists = true
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: g), .blocked("edited version has not been converted"))

        g.assetHasEdit = false
        XCTAssertEqual(DeletionEligibility.evaluate(s, facts: g), .blocked("not verified"))

        let verified = sidecar([rendition(deletedAt: verifiedAt)])
        g.photosResources = [.original: .different]
        XCTAssertEqual(DeletionEligibility.evaluate(verified, facts: g), .blocked(changed))

        g.photosResources = [.original: .unknown]
        XCTAssertEqual(DeletionEligibility.evaluate(verified, facts: g), .blocked(unread))

        g.photosResources = [.original: .same]
        XCTAssertEqual(DeletionEligibility.evaluate(verified, facts: g), .blocked("converted file is missing"))

        g.masterExists = [.original: true]
        XCTAssertEqual(DeletionEligibility.evaluate(verified, facts: g), .blocked("converted file is damaged"))

        g.masterHashMatches = [.original: true]
        XCTAssertEqual(DeletionEligibility.evaluate(verified, facts: g), .blocked("already deleted"))
    }
}
