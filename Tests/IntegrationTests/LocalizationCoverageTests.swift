import Foundation
import Testing
@testable import ProcKeepUI

@Suite("LocalizationCoverageTests")
struct LocalizationCoverageTests {
    private enum LocalizationTableError: Error {
        case missingLocalization(String)
        case missingTable(String)
    }

    private func loadStrings(lproj: String) throws -> [String: String] {
        let bundle = Localization.resourceBundle
        guard let localization = bundle.localizations.first(where: {
            $0.caseInsensitiveCompare(lproj) == .orderedSame
        }) else {
            throw LocalizationTableError.missingLocalization(lproj)
        }
        guard let url = bundle.url(
            forResource: "Localizable",
            withExtension: "strings",
            subdirectory: "\(localization).lproj"
        ) else {
            throw LocalizationTableError.missingTable(lproj)
        }
        return (NSDictionary(contentsOf: url) as? [String: String]) ?? [:]
    }

    @Test func resourceBundleExposesBothLocalizations() {
        let names = Set(Localization.resourceBundle.localizations.map { $0.lowercased() })
        #expect(names.contains("en"))
        #expect(names.contains("zh-hans"))
    }

    @Test func englishAndChineseTablesMatchExactly() throws {
        let en = try loadStrings(lproj: "en")
        let zh = try loadStrings(lproj: "zh-Hans")

        #expect(!en.isEmpty)
        #expect(!zh.isEmpty)
        let diff = Set(en.keys).symmetricDifference(Set(zh.keys))
        #expect(diff.isEmpty, "Mismatched localization keys: \(diff)")
    }

    @Test func languageSwitchingResolvesTranslatedStrings() {
        #expect(Localization.localized("sidebar.services", language: .en) == "Background Items")
        #expect(Localization.localized("sidebar.power", language: .en) == "Sleep Control")
        #expect(Localization.localized("sidebar.settings", language: .en) == "Settings")
        #expect(Localization.localized("menu.about", language: .en) == "About ProcKeep")
        #expect(Localization.localized("menu.settings", language: .en) == "Settings…")
        #expect(Localization.localized("settings.cli.missingPill", language: .en) == "Missing")
        #expect(Localization.localized("settings.reset.partialFailure", language: .en) == "Reset incomplete: %@")
        #expect(Localization.localized("settings.reset.unknownFailure", language: .en) == "reason unavailable")
        #expect(Localization.localized("power.awake", language: .en) == "Keep Awake")
        #expect(Localization.localized("power.clamshell", language: .en) == "Clamshell Awake")
        #expect(Localization.localized("power.clamshell.status.activeOnAC", language: .en) == "Active on AC")
        #expect(Localization.localized("power.clamshell.status.activeOnBattery", language: .en) == "Active on Battery")
        #expect(Localization.localized("power.clamshell.status.pausedBattery", language: .en) == "Paused on Battery")
        #expect(Localization.localized("power.clamshell.status.pausedLowBattery", language: .en) == "Paused (Battery ≤20%)")
        #expect(Localization.localized("power.clamshell.status.needsAuth", language: .en) == "Needs One-Time Setup")
        #expect(Localization.localized("power.clamshell.pauseOnBattery", language: .en) == "Pause automatically on battery")
        #expect(Localization.localized("settings.shortcut.clamshell", language: .en) == "Toggle Clamshell Awake")
        #expect(Localization.localized("editor.templates", language: .en) == "Quick Templates")
        #expect(Localization.localized("services.openConfig", language: .en) == "Open Config File")

        #expect(Localization.localized("sidebar.services", language: .zhHans) == "后台项目")
        #expect(Localization.localized("sidebar.power", language: .zhHans) == "防休眠")
        #expect(Localization.localized("sidebar.settings", language: .zhHans) == "设置")
        #expect(Localization.localized("menu.about", language: .zhHans) == "关于 ProcKeep")
        #expect(Localization.localized("menu.settings", language: .zhHans) == "设置…")
        #expect(Localization.localized("settings.cli.missingPill", language: .zhHans) == "未安装")
        #expect(Localization.localized("settings.reset.partialFailure", language: .zhHans) == "部分还原失败：%@")
        #expect(Localization.localized("settings.reset.unknownFailure", language: .zhHans) == "原因未知")
        #expect(Localization.localized("power.awake", language: .zhHans) == "保持唤醒")
        #expect(Localization.localized("settings.shortcut.awake", language: .zhHans) == "切换保持唤醒")
        #expect(Localization.localized("power.clamshell", language: .zhHans) == "合盖保持运行")
        #expect(Localization.localized("power.clamshell.status.activeOnAC", language: .zhHans) == "插电运行中")
        #expect(Localization.localized("power.clamshell.status.activeOnBattery", language: .zhHans) == "电池运行中")
        #expect(Localization.localized("power.clamshell.status.pausedBattery", language: .zhHans) == "用电池已暂停")
        #expect(Localization.localized("power.clamshell.status.pausedLowBattery", language: .zhHans) == "低电量已暂停 (≤20%)")
        #expect(Localization.localized("power.clamshell.status.needsAuth", language: .zhHans) == "需一次性授权")
        #expect(Localization.localized("power.clamshell.pauseOnBattery", language: .zhHans) == "拔电时自动暂停")
        #expect(Localization.localized("settings.shortcut.clamshell", language: .zhHans) == "切换合盖保持运行")
        #expect(Localization.localized("editor.templates", language: .zhHans) == "常用模板")
        #expect(Localization.localized("services.openConfig", language: .zhHans) == "打开配置文件")
    }
}
