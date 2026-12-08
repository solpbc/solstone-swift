// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstonePhotosCore
import XCTest
@testable import solstone_swift

nonisolated final class FolderPhotoViewTests: XCTestCase {

    private func makeStatus(
        folderID: String = "trip-photos",
        deviceCID: String? = "dev-ios-1",
        state: String = "on",
        substate: String? = "steady",
        counts: PhotoCollectionCounts = PhotoCollectionCounts(),
        historyEstimates: [String: PhotoCollectionHistoryEstimate] = [:],
        upgradeState: PhotoCollectionUpgradeState? = .sharedPhotoPathActive,
        recognizedExport: PhotoRecognizedExportHint? = nil
    ) -> FolderPhotoStatusSummary {
        let collection: PhotoCollectionRef = if let deviceCID {
            .folder(deviceCID: deviceCID, folderID: folderID)
        } else {
            .library(collectionID: "photos_library", provider: "apple_photokit")
        }
        return FolderPhotoStatusSummary(
            status: PhotoCollectionStatus(
                collection: collection,
                displayName: folderID,
                state: state,
                substate: substate,
                upgradeState: upgradeState,
                counts: counts,
                historyEstimates: historyEstimates,
                recognizedExport: recognizedExport
            )
        )
    }

    private func makeFolder(
        id: String = "trip-photos",
        mode: FolderMode = .on,
        returning: Bool = false,
        attention: FolderAttention? = nil,
        kinds: FolderKinds = .allOn,
        photoPathOptedIn: Bool = true,
        photoHistoryOptedIn: Bool = false,
        interpretation: FolderPhotoInterpretation = .mixed,
        keepOriginals: Bool = false
    ) -> FolderRecord {
        FolderRecord(
            id: id,
            name: id,
            displayLabel: id,
            bookmarkData: nil,
            canonicalPath: "/tmp/\(id)",
            mode: mode,
            returning: returning,
            kinds: kinds,
            attention: attention,
            photoPathOptedIn: photoPathOptedIn,
            photoHistoryOptedIn: photoHistoryOptedIn,
            keepOriginals: keepOriginals,
            photoInterpretation: interpretation
        )
    }

    func testHiddenWhenCapabilityAbsentOrFalse() {
        let folder = self.makeFolder()
        let nilCap = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: nil,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: nil
        )
        let falseCap = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: false,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: nil
        )
        XCTAssertFalse(nilCap.isVisible)
        XCTAssertFalse(falseCap.isVisible)
        XCTAssertEqual(falseCap.journalAction, .none)
    }

    func testHiddenWhenPhotosKindOffOrFolderOff() {
        var noPhotos = FolderKinds.allOn
        noPhotos.photos = false
        let disabledKind = self.makeFolder(kinds: noPhotos)
        XCTAssertFalse(FolderPhotoDetailPresentation(
            folder: disabledKind,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: nil
        ).isVisible)

        let offFolder = self.makeFolder(mode: .off)
        XCTAssertFalse(FolderPhotoDetailPresentation(
            folder: offFolder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: nil
        ).isVisible)
    }

    func testNewFolderSetupShowsIntroAndControlsWithoutOptInOrHistoryCTA() {
        let folder = self.makeFolder(mode: .settingUp, returning: false, photoPathOptedIn: true)
        let pres = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: nil
        )
        XCTAssertTrue(pres.isVisible)
        XCTAssertFalse(pres.showsOptInSwitch)
        XCTAssertTrue(pres.showsSetupIntro)
        XCTAssertTrue(pres.showsControls)
        XCTAssertFalse(pres.showsScanOlderAction)
        XCTAssertFalse(pres.showsStatus)
        XCTAssertEqual(pres.journalAction, .none)
    }

    func testWideningReturningFolderNeverShowsSetupIntro() {
        let unopted = self.makeFolder(mode: .settingUp, returning: true, photoPathOptedIn: false)
        XCTAssertFalse(FolderPhotoDetailPresentation(
            folder: unopted,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: nil
        ).isVisible)

        let opted = self.makeFolder(mode: .settingUp, returning: true, photoPathOptedIn: true)
        let pres = FolderPhotoDetailPresentation(
            folder: opted,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: nil
        )
        XCTAssertTrue(pres.isVisible)
        XCTAssertFalse(pres.showsSetupIntro)
        XCTAssertTrue(pres.showsControls)
    }

    func testExistingFolderOptInOffShowsSwitchOnly() {
        let folder = self.makeFolder(mode: .on, photoPathOptedIn: false)
        let pres = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: nil
        )
        XCTAssertTrue(pres.isVisible)
        XCTAssertTrue(pres.showsOptInSwitch)
        XCTAssertFalse(pres.showsControls)
        XCTAssertFalse(pres.showsScanOlderAction)
        XCTAssertFalse(pres.showsStatus)
        XCTAssertEqual(pres.journalAction, .none)
    }

    func testExistingFolderFutureOnlyShowsScanOlderAndWaitingNew() {
        let status = self.makeStatus(
            state: "on",
            substate: "steady",
            counts: PhotoCollectionCounts(),
            historyEstimates: ["none": PhotoCollectionHistoryEstimate(covered: true)]
        )
        let folder = self.makeFolder(mode: .on, photoPathOptedIn: true, photoHistoryOptedIn: false)
        let pres = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: true,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: status
        )
        XCTAssertTrue(pres.isVisible)
        XCTAssertTrue(pres.showsScanOlderAction)
        XCTAssertEqual(pres.primaryStatus, .waitingNew)
        XCTAssertEqual(pres.journalAction, .openInJournal(path: "/app/sources/folders/trip-photos?device_cid=dev-ios-1"))
    }

    func testFreshNewPhotosOnlyFolderWithOlderFilesNeverClaimsOlderPhotosScanned() {
        let status = self.makeStatus(
            state: "on",
            substate: "steady",
            counts: PhotoCollectionCounts(selected: 0, inJournal: 0),
            historyEstimates: [
                "none": PhotoCollectionHistoryEstimate(covered: true),
                "1y": PhotoCollectionHistoryEstimate(covered: false, days: 18, deltaDays: 18, deltaPhotos: 42, deltaSegments: 18, deltaThoughts: 42, photos: 42, segments: 18, thoughts: 42),
            ]
        )
        let folder = self.makeFolder(mode: .on, photoPathOptedIn: true, photoHistoryOptedIn: false)
        let pres = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: status
        )
        XCTAssertTrue(pres.isVisible)
        XCTAssertFalse(pres.showsScanOlderAction)
        XCTAssertEqual(pres.primaryStatus, .waitingNew)
        XCTAssertNotEqual(pres.primaryStatus, .olderScanned)
        XCTAssertEqual(pres.journalAction, .openInJournal(path: "/app/sources/folders/trip-photos?device_cid=dev-ios-1"))
    }

    func testOlderPhotoScanFlowAndCancelledJournalRangeChoicePreserveTruth() {
        let folder = self.makeFolder(mode: .on, photoPathOptedIn: true, photoHistoryOptedIn: false)

        let scanningStatus = self.makeStatus(state: "setting_up", substate: "scanning")
        let duringScan = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: true,
            recognizedExport: nil,
            photoStatus: scanningStatus
        )
        XCTAssertEqual(duringScan.primaryStatus, .scanning)
        XCTAssertFalse(duringScan.showsScanOlderAction)
        XCTAssertEqual(duringScan.journalAction, .none)

        let postScanStatus = self.makeStatus(
            state: "on",
            substate: "steady",
            counts: PhotoCollectionCounts(selected: 0, inJournal: 0),
            historyEstimates: [
                "none": PhotoCollectionHistoryEstimate(covered: true),
                "1y": PhotoCollectionHistoryEstimate(covered: false, days: 22, deltaDays: 22, deltaPhotos: 65, deltaSegments: 22, deltaThoughts: 65, photos: 65, segments: 22, thoughts: 65),
            ]
        )
        let postScan = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: true,
            recognizedExport: nil,
            photoStatus: postScanStatus
        )
        XCTAssertEqual(postScan.primaryStatus, .olderScanned)
        XCTAssertEqual(
            postScan.journalAction,
            .chooseOlder(prominent: true, path: "/app/sources/folders/trip-photos?device_cid=dev-ios-1&action=history")
        )

        let arrivalStatus = self.makeStatus(
            state: "on",
            substate: "steady",
            counts: PhotoCollectionCounts(selected: 1, inJournal: 1),
            historyEstimates: [
                "none": PhotoCollectionHistoryEstimate(covered: true),
                "1y": PhotoCollectionHistoryEstimate(covered: false, days: 22, deltaDays: 22, deltaPhotos: 65, deltaSegments: 22, deltaThoughts: 65, photos: 66, segments: 23, thoughts: 66),
            ]
        )
        let withArrival = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: true,
            recognizedExport: nil,
            photoStatus: arrivalStatus
        )
        XCTAssertEqual(withArrival.primaryStatus, .counts(inJournal: 1, selected: 1))
        XCTAssertEqual(
            withArrival.journalAction,
            .chooseOlder(prominent: false, path: "/app/sources/folders/trip-photos?device_cid=dev-ios-1&action=history")
        )
    }

    func testChooseStateRichSteadyStatusFallbackPathAndUnpaired() {
        let chooseStatus = self.makeStatus(state: "setting_up", substate: "choose", upgradeState: .pendingChoice)
        let chooseFolder = self.makeFolder(mode: .on, photoPathOptedIn: true)
        let choosePres = FolderPhotoDetailPresentation(
            folder: chooseFolder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: chooseStatus
        )
        XCTAssertEqual(choosePres.primaryStatus, .choose)
        XCTAssertEqual(
            choosePres.journalAction,
            .chooseInitial(path: "/app/sources/folders/trip-photos?device_cid=dev-ios-1&action=history")
        )

        let richStatus = self.makeStatus(
            deviceCID: nil,
            state: "on",
            substate: "bringing_in",
            counts: PhotoCollectionCounts(
                selected: 48,
                inJournal: 39,
                waitingOnDevice: 7,
                unavailable: 2,
                undated: 5,
                selectedOriginals: 12
            ),
            recognizedExport: PhotoRecognizedExportHint(kind: "google_takeout", marker: "Takeout/Google Photos")
        )
        let richFolder = self.makeFolder(
            mode: .on,
            photoPathOptedIn: true,
            photoHistoryOptedIn: true,
            interpretation: .personalPhotoCollection,
            keepOriginals: true
        )
        let richPres = FolderPhotoDetailPresentation(
            folder: richFolder,
            folderPhotosCapabilityListed: true,
            isPaired: true,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: richStatus
        )
        XCTAssertEqual(richPres.primaryStatus, .counts(inJournal: 39, selected: 48))
        XCTAssertEqual(richPres.waitingOnDevice, 7)
        XCTAssertEqual(richPres.unavailable, 2)
        XCTAssertEqual(richPres.selectedOriginals, 12)
        XCTAssertEqual(richPres.undated, 5)
        XCTAssertEqual(richPres.exportNotice, .googleTakeout)
        XCTAssertEqual(richPres.journalAction, .openInJournal(path: "/app/sources/"))

        let unpaired = FolderPhotoDetailPresentation(
            folder: richFolder,
            folderPhotosCapabilityListed: true,
            isPaired: false,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            recognizedExport: nil,
            photoStatus: richStatus
        )
        XCTAssertEqual(unpaired.journalAction, .none)
    }
}
