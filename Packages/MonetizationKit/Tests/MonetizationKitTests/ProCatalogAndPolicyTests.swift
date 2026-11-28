import XCTest
@testable import MonetizationKit

final class ProCatalogTests: XCTestCase {
    func testProductIDsAndKinds() {
        XCTAssertEqual(ProProductID.lifetime.rawValue, "com.local.textview.pro.lifetime")
        XCTAssertEqual(ProProductID.annual.rawValue, "com.local.textview.pro.annual")
        XCTAssertEqual(ProProductID.lifetime.kind, .nonConsumable)
        XCTAssertEqual(ProProductID.annual.kind, .autoRenewable)
        XCTAssertEqual(ProProductID(productID: "com.local.textview.pro.annual"), .annual)
        XCTAssertNil(ProProductID(productID: "com.other.app.pro"))
    }

    func testStandardCatalogMatchesPlanPrices() throws {
        let catalog = ProCatalog.standard
        let lifetime = try XCTUnwrap(catalog.product(.lifetime))
        XCTAssertTrue(lifetime.isRecommended)
        XCTAssertTrue(lifetime.isFamilyShareable)
        XCTAssertEqual(lifetime.regularPrices.price(currencyCode: "KRW")?.amount, 24_900)
        XCTAssertEqual(lifetime.regularPrices.price(currencyCode: "usd")?.amount, Decimal(string: "19.99"))
        XCTAssertEqual(lifetime.earlyBird?.prices.price(currencyCode: "KRW")?.amount, 16_900)
        XCTAssertEqual(lifetime.earlyBird?.prices.price(currencyCode: "USD")?.amount, Decimal(string: "12.99"))
        XCTAssertNil(lifetime.freeTrial)

        let annual = try XCTUnwrap(catalog.product(.annual))
        XCTAssertFalse(annual.isRecommended)
        XCTAssertTrue(annual.isFamilyShareable)
        XCTAssertEqual(annual.regularPrices.price(currencyCode: "KRW")?.amount, 9_900)
        XCTAssertEqual(annual.regularPrices.price(currencyCode: "USD")?.amount, Decimal(string: "6.99"))
        XCTAssertEqual(annual.freeTrial?.days, 14)
        XCTAssertNil(annual.earlyBird)

        XCTAssertEqual(Set(catalog.productIDs), Set(ProProductID.allCases.map(\.rawValue)))
    }

    func testFallbackCurrencyFollowsRegion() {
        let prices = ProCatalog.standard.product(.annual)!.regularPrices
        XCTAssertEqual(prices.fallback(regionCode: "KR")?.currencyCode, "KRW")
        XCTAssertEqual(prices.fallback(regionCode: "kr")?.currencyCode, "KRW")
        XCTAssertEqual(prices.fallback(regionCode: "US")?.currencyCode, "USD")
        XCTAssertEqual(prices.fallback(regionCode: "JP")?.currencyCode, "USD")
        XCTAssertEqual(prices.fallback(regionCode: nil)?.currencyCode, "USD")
    }
}

final class ProPolicyTests: XCTestCase {
    func testFreeFormatsAreFree() {
        for ext in ["txt", "TXT", "text", "smi", "epub", "pdf", "html", "htm", "cbz", "zip", ".epub", "Book.CBZ"] {
            XCTAssertEqual(ProPolicy.tier(forImportExtension: ext), .free, ext)
            XCTAssertEqual(ProPolicy.importDecision(extension: ext, intent: .newBook, isPro: false), .allowed, ext)
        }
    }

    func testProFormatsNeedProForNewBooksOnly() {
        for ext in ["cbr", "rar", "cb7", "7z", "md", "markdown", "mobi", "azw3", "azw", "prc", "pdb", "fb2", "docx"] {
            XCTAssertEqual(ProPolicy.tier(forImportExtension: ext), .pro, ext)
            XCTAssertEqual(ProPolicy.importDecision(extension: ext, intent: .newBook, isPro: false),
                           .requiresPro(.extendedFormats), ext)
            XCTAssertEqual(ProPolicy.importDecision(extension: ext, intent: .newBook, isPro: true), .allowed, ext)
            for intent in [ImportIntent.duplicateOfExistingBook, .replacingExistingBook, .restoringExistingBook] {
                XCTAssertEqual(ProPolicy.importDecision(extension: ext, intent: intent, isPro: false), .allowed, "\(ext) \(intent)")
            }
        }
    }

    func testUnknownExtensionIsNotGated() {
        XCTAssertNil(ProPolicy.tier(forImportExtension: "exe"))
        XCTAssertEqual(ProPolicy.importDecision(extension: "exe", intent: .newBook, isPro: false), .allowed)
        XCTAssertNil(ProPolicy.tier(forImportExtension: ""))
    }

    func testFreeAndProExtensionListsAreDisjoint() {
        XCTAssertTrue(ProPolicy.freeImportExtensions.isDisjoint(with: ProPolicy.proImportExtensions))
    }

    func testOrganizationAllowance() {
        let allowance = FreeAllowance.standard
        XCTAssertEqual(allowance.folders, 3)
        XCTAssertEqual(allowance.collections, 3)
        XCTAssertEqual(allowance.tags, 5)
        XCTAssertEqual(allowance.remoteServers, 1)
        for kind in OrganizationItemKind.allCases {
            let limit = ProPolicy.limit(for: kind)
            XCTAssertEqual(ProPolicy.creationDecision(kind, existingCount: 0, isPro: false), .allowed)
            XCTAssertEqual(ProPolicy.creationDecision(kind, existingCount: limit - 1, isPro: false), .allowed)
            XCTAssertEqual(ProPolicy.creationDecision(kind, existingCount: limit, isPro: false),
                           .requiresPro(.unlimitedOrganization))
            // Items kept from an earlier Pro period exceed the limit but never block anything but creation.
            XCTAssertEqual(ProPolicy.creationDecision(kind, existingCount: limit + 10, isPro: false),
                           .requiresPro(.unlimitedOrganization))
            XCTAssertEqual(ProPolicy.creationDecision(kind, existingCount: 1_000, isPro: true), .allowed)
        }
    }

    func testFreePlanAllowsOneWebDAVOrOPDSServer() {
        XCTAssertEqual(ProPolicy.addServerDecision(.webDAV, existing: [], isPro: false), .allowed)
        XCTAssertEqual(ProPolicy.addServerDecision(.opds, existing: [], isPro: false), .allowed)
        XCTAssertEqual(ProPolicy.addServerDecision(.opds, existing: [.webDAV], isPro: false),
                       .requiresPro(.unlimitedRemoteServers))
        for kind in [RemoteServerCategory.smb, .komga, .kavita, .cloudDrive] {
            XCTAssertEqual(ProPolicy.addServerDecision(kind, existing: [], isPro: false),
                           .requiresPro(.unlimitedRemoteServers), "\(kind)")
            XCTAssertEqual(ProPolicy.addServerDecision(kind, existing: [.smb, .webDAV], isPro: true), .allowed)
        }
        XCTAssertEqual(ProPolicy.canBeginAddingServer(existing: [], isPro: false), .allowed)
        XCTAssertEqual(ProPolicy.canBeginAddingServer(existing: [.opds], isPro: false),
                       .requiresPro(.unlimitedRemoteServers))
        XCTAssertEqual(ProPolicy.canBeginAddingServer(existing: [.opds, .smb], isPro: true), .allowed)
    }

    func testEditingKeepsExistingServersUsable() {
        // An SMB server kept from a Pro period can still be edited without changing its kind.
        XCTAssertEqual(ProPolicy.editServerDecision(from: .smb, to: .smb, isPro: false), .allowed)
        // Switching between free kinds, or away from a Pro kind, never adds anything.
        XCTAssertEqual(ProPolicy.editServerDecision(from: .webDAV, to: .opds, isPro: false), .allowed)
        XCTAssertEqual(ProPolicy.editServerDecision(from: .smb, to: .webDAV, isPro: false), .allowed)
        XCTAssertEqual(ProPolicy.editServerDecision(from: .webDAV, to: .komga, isPro: false),
                       .requiresPro(.unlimitedRemoteServers))
        XCTAssertEqual(ProPolicy.editServerDecision(from: .smb, to: .kavita, isPro: false),
                       .requiresPro(.unlimitedRemoteServers))
        XCTAssertEqual(ProPolicy.editServerDecision(from: .webDAV, to: .kavita, isPro: true), .allowed)
    }

    func testSettingDecisionGatesOnlyEnablingProValues() {
        XCTAssertEqual(ProPolicy.settingDecision(.marginCrop, enablesProValue: true, isPro: false), .requiresPro(.marginCrop))
        XCTAssertEqual(ProPolicy.settingDecision(.marginCrop, enablesProValue: false, isPro: false), .allowed)
        XCTAssertEqual(ProPolicy.settingDecision(.marginCrop, enablesProValue: true, isPro: true), .allowed)
        XCTAssertEqual(GateDecision.requiresPro(.rsvp).requiredFeature, .rsvp)
        XCTAssertNil(GateDecision.allowed.requiredFeature)
        XCTAssertTrue(GateDecision.allowed.isAllowed)
    }

    func testFeatureMatrixMatchesPlan() {
        let pro: Set<ProFeature> = [
            .extendedFormats, .pdfOCRReflow, .encodingConversion, .openInPlace, .customFonts, .customThemes,
            .verticalText, .twoPageSpread, .marginCrop, .comicPanelZoom, .smoothAutoScroll, .rsvp, .annotations,
            .advancedTTS, .unlimitedOrganization, .autoSeries, .secretVault, .iCloudSync, .unlimitedRemoteServers,
            .remoteZipStreaming, .wifiDownload, .hardwareInputs, .bonjourRemote, .ecosystem, .onDeviceAI,
        ]
        XCTAssertEqual(Set(ProFeature.allCases), pro)
        XCTAssertTrue(ProFeature.allCases.allSatisfy { $0.tier == .pro })

        let free: Set<FreeCapability> = [
            .noAds, .coreFormats, .cjkEncodings, .basicThemes, .systemFonts, .tocSearchBookmarks, .basicAutoPageTurn,
            .singlePageAndWebtoon, .basicTTS, .systemDictionary, .basicLibrary, .appLock, .localJSONBackup,
            .wifiUpload, .singleRemoteServer, .accessibility, .keyboardShortcuts,
        ]
        XCTAssertEqual(Set(FreeCapability.allCases), free)
        XCTAssertTrue(FreeCapability.allCases.allSatisfy { $0.tier == .free })
        XCTAssertEqual(FreeCapability.cjkEncodingCount, 11)
        // No free capability shares an identifier with a Pro gate.
        XCTAssertTrue(Set(FreeCapability.allCases.map(\.rawValue)).isDisjoint(with: ProFeature.allCases.map(\.rawValue)))
    }
}
