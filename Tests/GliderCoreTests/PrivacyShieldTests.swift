import CoreGraphics
import Foundation
import XCTest
@testable import GliderCore

final class PrivacyShieldTests: XCTestCase {
    func testDetectsCommonSecretPatterns() {
        let awsKey = "AKIA" + "IOSFODNN7EXAMPLE"
        let ghToken = "ghp_" + String(repeating: "a", count: 36)
        let anthropicKey = "sk-ant-" + String(repeating: "x", count: 24)
        let slackToken = "xoxb-" + "1234567890-1234567890-abcdef123456"
        let pem = "-----BEGIN PRIVATE " + "KEY-----\nMIIEowIBAAKCAQEA\n-----END PRIVATE KEY-----"

        XCTAssertTrue(PrivacyShield.containsSecret("key=\(awsKey)"))
        XCTAssertTrue(PrivacyShield.containsSecret(ghToken))
        XCTAssertTrue(PrivacyShield.containsSecret(anthropicKey))
        XCTAssertTrue(PrivacyShield.containsSecret(slackToken))
        XCTAssertTrue(PrivacyShield.containsSecret(pem))
    }

    func testDoesNotFlagCleanText() {
        XCTAssertFalse(PrivacyShield.containsSecret("Open Settings and click Save"))
        XCTAssertFalse(PrivacyShield.containsSecret("Order #123456789 confirmed"))
        XCTAssertFalse(PrivacyShield.containsSecret("https://github.com/RO-29/glider"))
    }

    func testLuhnCardValidationAndFalsePositiveGuard() {
        let validVisa = "4532" + " 0151 " + "1283 0366"
        let invalidDigits = "4532" + " 0151 " + "1283 0367"
        XCTAssertTrue(PrivacyShield.passesLuhn(validVisa))
        XCTAssertFalse(PrivacyShield.passesLuhn(invalidDigits))
        XCTAssertTrue(PrivacyShield.containsSecret("Card: \(validVisa)"))
        XCTAssertFalse(PrivacyShield.containsSecret("Tracking: \(invalidDigits)"))
    }

    func testRedactTextMasksSecretsAndKeepsSafeProse() {
        let ghToken = "ghp_" + String(repeating: "b", count: 36)
        let input = "Push with token \(ghToken) done"
        let redacted = PrivacyShield.redactText(input)
        XCTAssertFalse(redacted.contains(ghToken))
        XCTAssertTrue(redacted.contains("[REDACTED]"))
        XCTAssertTrue(redacted.contains("Push with token"))
    }

    func testAppExclusionRules() {
        XCTAssertTrue(PrivacyShield.isProtectedSystemOrSelf(bundleID: "dev.rohit.Glider"))
        XCTAssertTrue(PrivacyShield.isProtectedSystemOrSelf(bundleID: "com.apple.SecurityAgent"))
        XCTAssertTrue(PrivacyShield.isDefaultVaultApp(appName: "1Password", bundleID: "com.1password.1password"))
        XCTAssertTrue(PrivacyShield.isAppExcluded(appName: "Keychain Access", bundleID: "com.apple.keychainaccess", userExcluded: []))
        XCTAssertTrue(PrivacyShield.isAppExcluded(appName: "CustomVault", bundleID: "com.example.vault", userExcluded: ["CustomVault"]))
        XCTAssertFalse(PrivacyShield.isAppExcluded(appName: "Finder", bundleID: "com.apple.finder", userExcluded: ["CustomVault"]))
    }

    func testMaskRectsPaintsOpaqueDarkPixelsOverTargetRegion() throws {
        let w = 100, h = 100
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return XCTFail("Failed to allocate test CGContext")
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let src = try XCTUnwrap(ctx.makeImage())

        let masked = try XCTUnwrap(PrivacyShield.maskRects([CGRect(x: 20, y: 20, width: 30, height: 30)], on: src))
        guard let provider = masked.dataProvider, let bytes = provider.data else {
            return XCTFail("Missing pixel buffer")
        }
        let ptr = CFDataGetBytePtr(bytes)!
        let unmaskedOffset = (5 * w + 5) * 4
        let maskedOffset = (35 * w + 35) * 4
        XCTAssertGreaterThan(ptr[unmaskedOffset], 240)
        XCTAssertLessThan(ptr[maskedOffset], 60)
    }

    func testOCRContentDigestDistinguishesSinglePixelEditsWithIdenticalDHash() throws {
        func makeFrame(dotRed: CGFloat) throws -> CGImage {
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 120 * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
            ctx.setFillColor(CGColor(red: dotRed, green: 0.2, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(x: 60, y: 40, width: 1, height: 1))
            return try XCTUnwrap(ctx.makeImage())
        }

        let imgA = try makeFrame(dotRed: 0.1)
        let imgB = try makeFrame(dotRed: 0.8)
        XCTAssertEqual(FrameDiff.dHash(imgA), FrameDiff.dHash(imgB))
        XCTAssertNotEqual(OCREngine.imageContentDigest(imgA), OCREngine.imageContentDigest(imgB))
    }

    @MainActor
    func testRuntimeStateLogRedactsSecrets() {
        let ghToken = "ghp_" + String(repeating: "z", count: 36)
        RuntimeState.shared.activityLogs.removeAll()
        RuntimeState.shared.log("Prompt included \(ghToken)")
        let last = RuntimeState.shared.activityLogs.last ?? ""
        XCTAssertFalse(last.contains(ghToken))
        XCTAssertTrue(last.contains("[REDACTED]"))
    }

    func testRetiredScreenStreamCallbackNeverInheritsNewExclusionPolicy() throws {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let img = try XCTUnwrap(ctx.makeImage())
        let streamA = UUID()
        let oldExcl: Set<String> = []
        let oldVer = ScreenStream.shared.registerActiveStreamForTesting(streamID: streamA, excludedApps: oldExcl)

        // Transition exclusion policy (e.g., user excludes 1Password).
        ScreenStream.shared.invalidateCacheForPolicyChange(excludedApps: ["1Password"])

        // A delayed callback from retired Stream A must be rejected and never cached under the new policy.
        let accepted = ScreenStream.shared.ingestImageForTesting(
            img,
            streamID: streamA,
            displayID: CGMainDisplayID(),
            logicalBounds: CGRect(x: 0, y: 0, width: 100, height: 100),
            excludedApps: oldExcl,
            policyVersion: oldVer
        )
        XCTAssertFalse(accepted)
        XCTAssertNil(ScreenStream.shared.cachedFrameForTesting())
    }

    func testThreeLineWrappedSecretMasksAllThreeLines() {
        let lines: [(idx: Int, text: String, box: CGRect)] = [
            (0, "Header text", CGRect(x: 0.1, y: 0.90, width: 0.3, height: 0.02)),
            (1, "ghp_123456", CGRect(x: 0.1, y: 0.80, width: 0.2, height: 0.02)),
            (2, "7890abcdef", CGRect(x: 0.1, y: 0.77, width: 0.2, height: 0.02)),
            (3, "ghijklmnop", CGRect(x: 0.1, y: 0.74, width: 0.2, height: 0.02)),
            (4, "Footer text", CGRect(x: 0.1, y: 0.50, width: 0.3, height: 0.02))
        ]
        let masked = PrivacyShield.secretLineIndices(in: lines)
        XCTAssertEqual(masked, Set([1, 2, 3]))
    }
}
