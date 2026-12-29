import AppKit
import CoreFoundation
import Foundation
import Testing
@testable import ProcKeepCore

@Suite("UserDefaultsZeroCallAuditTests", .serialized)
struct UserDefaultsZeroCallAuditTests {
    private static let auditedSourceDirectories = [
        "Sources/ProcKeepCore",
        "Sources/ProcKeepUI",
        "Sources/ProcKeepCLI",
        "Sources/ProcKeepApp"
    ]

    @Test func sourcesHaveZeroUserDefaultsReferences() throws {
        let currentFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = currentFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        var filesCheckedByDirectory: [String: Int] = [:]
        for relativeDirectory in Self.auditedSourceDirectories {
            let directory = repoRoot.appendingPathComponent(relativeDirectory, isDirectory: true)
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
            #expect(exists && isDirectory.boolValue, "\(relativeDirectory) must exist as a directory")
            guard exists, isDirectory.boolValue,
                  let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
                continue
            }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                filesCheckedByDirectory[relativeDirectory, default: 0] += 1
                let content = try String(contentsOf: fileURL, encoding: .utf8)
                #expect(!content.contains("UserDefaults"), "\(fileURL.path) must not touch UserDefaults")
                #expect(!content.contains("@AppStorage"), "\(fileURL.path) must not use @AppStorage")
            }
        }
        for relativeDirectory in Self.auditedSourceDirectories {
            #expect(filesCheckedByDirectory[relativeDirectory, default: 0] > 0, "\(relativeDirectory) must contain Swift sources to scan")
        }
    }

    @Test func coreOperationsDoNotTouchThePersistentUserDefaultsDomain() throws {
        let domainName = Self.auditDomainName()
        let plistURL = Self.persistentDomainPlistURL(domainName: domainName)
        let cleanupAuditDomain = Self.shouldCleanupAuditDomain(at: plistURL)
        defer {
            Self.cleanupAuditDomainIfOwned(
                cleanupAuditDomain: cleanupAuditDomain,
                domainName: domainName,
                plistURL: plistURL
            )
        }

        let beforeKeys = Self.persistentDomainKeys()
        try Self.performAuditedCoreOperations()
        let afterKeys = Self.persistentDomainKeys()
        #expect(
            afterKeys.subtracting(beforeKeys).isEmpty,
            "Core operations must not write UserDefaults persistent keys; new keys: \(afterKeys.subtracting(beforeKeys).sorted())"
        )
    }

    @Test func registrationDomainVolatilityDoesNotProduceFalsePositives() throws {
        let domainName = Self.auditDomainName()
        let plistURL = Self.persistentDomainPlistURL(domainName: domainName)
        let cleanupAuditDomain = Self.shouldCleanupAuditDomain(at: plistURL)
        defer {
            Self.cleanupAuditDomainIfOwned(
                cleanupAuditDomain: cleanupAuditDomain,
                domainName: domainName,
                plistURL: plistURL
            )
        }

        let beforeKeys = Self.persistentDomainKeys()
        let volatileKey = "ProcKeepAuditVolatileProbe-\(UUID().uuidString)"
        UserDefaults.standard.register(defaults: [
            "METAL_DEVICE_WRAPPER_TYPE": "1",
            volatileKey: "registered"
        ])
        // The registration domain is volatile and visible through dictionaryRepresentation(),
        // so a before/after comparison over that snapshot would produce a false positive.
        #expect(UserDefaults.standard.dictionaryRepresentation()[volatileKey] != nil)

        try Self.performAuditedCoreOperations()

        let afterKeys = Self.persistentDomainKeys()
        #expect(
            afterKeys.subtracting(beforeKeys).isEmpty,
            "NSRegistrationDomain keys must not be audited as persistent writes; new keys: \(afterKeys.subtracting(beforeKeys).sorted())"
        )
    }

    @Test func persistentDomainWritesAreDetected() throws {
        let key = "ProcKeepAuditPersistentProbe-\(UUID().uuidString)"
        let defaults = UserDefaults.standard
        let domainName = Self.auditDomainName()
        let plistURL = Self.persistentDomainPlistURL(domainName: domainName)
        let cleanupAuditDomain = Self.shouldCleanupAuditDomain(at: plistURL)
        let previousValue = defaults.persistentDomain(forName: domainName)?[key]
        defer {
            if cleanupAuditDomain {
                // cfprefsd persists asynchronously; wait for the probe write to land so the
                // cleanup below flushes and removes a settled domain instead of racing it.
                Self.waitForPersistedValue(key, at: plistURL)
            }
            // A pre-existing plist with real keys belongs to the user, so only the probe
            // key is removed. An empty plist is a leftover test artifact and is removed.
            if let previousValue {
                defaults.set(previousValue, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            defaults.synchronize()
            Self.cleanupAuditDomainIfOwned(
                cleanupAuditDomain: cleanupAuditDomain,
                domainName: domainName,
                plistURL: plistURL
            )
        }

        let beforeKeys = Self.persistentDomainKeys()
        defaults.set("persisted", forKey: key)
        let afterKeys = Self.persistentDomainKeys()

        #expect(!beforeKeys.contains(key))
        #expect(
            afterKeys.subtracting(beforeKeys).contains(key),
            "The audit must detect a real write to the persistent UserDefaults domain"
        )
    }

    @Test @MainActor func concurrentAppKitInitializationDoesNotPolluteThePersistentDomainAudit() async throws {
        let domainName = Self.auditDomainName()
        let plistURL = Self.persistentDomainPlistURL(domainName: domainName)
        let cleanupAuditDomain = Self.shouldCleanupAuditDomain(at: plistURL)
        defer {
            Self.cleanupAuditDomainIfOwned(
                cleanupAuditDomain: cleanupAuditDomain,
                domainName: domainName,
                plistURL: plistURL
            )
        }

        let beforeKeys = Self.persistentDomainKeys()
        let dictionaryBefore = Set(UserDefaults.standard.dictionaryRepresentation().keys)
        let volatileKeys = (0..<8).map { index in
            "ProcKeepAuditAppKitProbe-\(index)-\(UUID().uuidString)"
        }

        let appKitWork = Task { @MainActor in
            for (index, key) in volatileKeys.enumerated() {
                // AppKit registers these lazily in NSRegistrationDomain. They are visible in
                // dictionaryRepresentation() but must never be mistaken for persistent writes.
                UserDefaults.standard.register(defaults: [key: "\(index)"])
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 160, height: 100),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                window.contentView = NSTextField(labelWithString: "audit-\(index)")
                // Programmatic windows release themselves on close by default; that over-releases
                // under ARC and crashes at the next autorelease pool drain.
                window.isReleasedWhenClosed = false
                window.close()
            }
        }

        for _ in 0..<40 {
            try Self.performAuditedCoreOperations()
            await Task.yield()
        }
        await appKitWork.value

        let dictionaryAfter = Set(UserDefaults.standard.dictionaryRepresentation().keys)
        let newlyVisibleKeys = dictionaryAfter.subtracting(dictionaryBefore)
        #expect(
            newlyVisibleKeys.isSuperset(of: volatileKeys),
            "Test setup must prove AppKit/registration-domain keys reach dictionaryRepresentation()"
        )
        let afterKeys = Self.persistentDomainKeys()
        #expect(
            afterKeys.subtracting(beforeKeys).isEmpty,
            "Concurrent AppKit initialization must not create persistent-domain false positives; new keys: \(afterKeys.subtracting(beforeKeys).sorted())"
        )
    }

    // MARK: - Helpers

    private static func performAuditedCoreOperations() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-userdefaults-audit-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var config = AppConfig()
        config.general.hideDockIconWhenClosed = false
        try config.save(to: tempURL)
        _ = AppConfig.load(from: tempURL)

        var ledger = StateLedger()
        ledger.ui.selectedSidebar = "services"
        try ledger.save(to: tempURL)
        _ = StateLedger.load(from: tempURL)
    }

    /// Snapshot of the persistent (on-disk) domain only. `dictionaryRepresentation()`
    /// also merges volatile domains such as NSRegistrationDomain, where AppKit lazily
    /// registers keys like METAL_DEVICE_WRAPPER_TYPE from parallel test suites.
    private static func persistentDomainKeys() -> Set<String> {
        guard let domain = UserDefaults.standard.persistentDomain(forName: auditDomainName()) else {
            return []
        }
        return Set(domain.keys)
    }

    private static func auditDomainName() -> String {
        Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
    }

    private static func persistentDomainPlistURL(domainName: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(domainName).plist", isDirectory: false)
    }

    /// Waits until cfprefsd persisted the probe value to the domain plist.
    private static func waitForPersistedValue(
        _ key: String,
        at url: URL,
        timeout: TimeInterval = 0.5
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: url),
               let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
               let dictionary = plist as? [String: Any],
               dictionary[key] != nil {
                return
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    /// True when the audit plist is absent or is an empty dictionary left by an
    /// earlier test run. A plist with real keys belongs to the user.
    private static func shouldCleanupAuditDomain(at url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any] else {
            return false
        }
        return dictionary.isEmpty
    }

    /// Removes the audit domain and its plist when this test run owns them.
    ///
    /// cfprefsd flushes dirty domains on a timer, so force the flush before deleting;
    /// otherwise the daemon can recreate an empty plist after the test exits. The
    /// caller waits for the probe write before reaching here. A post-exit flush of
    /// macOS's preferences daemon can still recreate the empty plist after this
    /// process exits, so Makefile's test target also removes an empty ProcKeepTestRunner
    /// plist after the runner finishes.
    private static func cleanupAuditDomainIfOwned(
        cleanupAuditDomain: Bool,
        domainName: String,
        plistURL: URL
    ) {
        guard cleanupAuditDomain else { return }
        let defaults = UserDefaults.standard
        defaults.removePersistentDomain(forName: domainName)
        defaults.synchronize()
        _ = CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        try? FileManager.default.removeItem(at: plistURL)
    }
}
