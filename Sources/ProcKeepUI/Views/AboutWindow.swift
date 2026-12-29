import AppKit
import Combine
import Foundation
import ProcKeepCore
import SwiftUI

public enum UpdateCheckStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case updateAvailable(version: String, url: URL)
    case noRelease
    case failed
}

public enum GitHubReleaseChecker {
    public static let repoSlug = "iuhgnauh/prockeep"
    public static let repoURL = URL(string: "https://github.com/\(repoSlug)")!
    public static let issuesURL = URL(string: "https://github.com/\(repoSlug)/issues")!
    public static let releasesURL = URL(string: "https://github.com/\(repoSlug)/releases")!
    private static let latestAPIURL = URL(string: "https://api.github.com/repos/\(repoSlug)/releases/latest")!

    private struct ReleasePayload: Decodable {
        let tagName: String
        let htmlURL: String

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
        }
    }

    public static func isNewerVersion(_ remoteRaw: String, than currentRaw: String) -> Bool {
        let remote = parseVersionComponents(remoteRaw)
        let current = parseVersionComponents(currentRaw)
        guard !remote.isEmpty, !current.isEmpty else { return false }
        let count = max(remote.count, current.count)
        for index in 0..<count {
            let r = index < remote.count ? remote[index] : 0
            let c = index < current.count ? current[index] : 0
            if r != c { return r > c }
        }
        return false
    }

    private static func parseVersionComponents(_ raw: String) -> [Int] {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        let core = cleaned.split(separator: "-", maxSplits: 1).first.map(String.init) ?? cleaned
        let parts = core.split(separator: ".")
        guard !parts.isEmpty else { return [] }
        var nums: [Int] = []
        for part in parts {
            guard let val = Int(part) else { return [] }
            nums.append(val)
        }
        return nums
    }

    public static func checkLatest(currentVersion: String = AppIdentity.version) async -> UpdateCheckStatus {
        var request = URLRequest(url: latestAPIURL)
        request.timeoutInterval = 10
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("\(AppIdentity.appName)/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed }
            if http.statusCode == 404 {
                return .noRelease
            }
            guard (200..<300).contains(http.statusCode) else {
                return .failed
            }
            let payload = try JSONDecoder().decode(ReleasePayload.self, from: data)
            let remoteVersion = payload.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = remoteVersion.hasPrefix("v") || remoteVersion.hasPrefix("V")
                ? String(remoteVersion.dropFirst())
                : remoteVersion
            if isNewerVersion(remoteVersion, than: currentVersion) {
                let targetURL: URL
                if let candidate = URL(string: payload.htmlURL),
                   candidate.absoluteString.hasPrefix("https://github.com/\(repoSlug)/") {
                    targetURL = candidate
                } else {
                    targetURL = releasesURL
                }
                return .updateAvailable(version: normalized, url: targetURL)
            }
            return .upToDate
        } catch {
            return .failed
        }
    }
}

@MainActor
private final class AboutWindowModel: ObservableObject {
    @Published var copied = false
    @Published var updateStatus: UpdateCheckStatus = .idle
    private var copiedGeneration = 0

    func copyDiagnostics() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(AppDelegate.aboutDiagnosticsSummary(), forType: .string)
        copied = true
        copiedGeneration &+= 1
        let gen = copiedGeneration
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard let self, self.copiedGeneration == gen else { return }
            self.copied = false
        }
    }

    func checkForUpdates() {
        guard updateStatus != .checking else { return }
        updateStatus = .checking
        Task { [weak self] in
            let result = await GitHubReleaseChecker.checkLatest()
            guard let self else { return }
            self.updateStatus = result
        }
    }
}

struct AboutWindowView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var model = AboutWindowModel()

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 64, height: 64)

                Text(L("app.name"))
                    .font(.system(size: 19, weight: .bold))
                    .textSelection(.enabled)
                    .padding(.top, 2)

                HStack(spacing: 6) {
                    Text(String(format: L("about.version"), AppDelegate.aboutVersionString()))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(SurgeTheme.pillTrack, in: Capsule())
                        .textSelection(.enabled)

                    Button {
                        model.copyDiagnostics()
                    } label: {
                        Image(systemName: model.copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(model.copied ? SurgeTheme.green : .secondary)
                            .frame(width: 24, height: 22)
                            .background(SurgeTheme.softButtonFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(SurgeTheme.softButtonBorder, lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(model.copied ? L("about.copied") : L("about.copyVersionHelp"))
                }
                .padding(.top, 2)
            }

            SurgeCard(spacing: 0, padding: 12) {
                HStack(spacing: 10) {
                    updateStatusView
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    updateActionButton
                }
            }

            SurgeCard(spacing: 0, padding: 6) {
                aboutLinkRow(title: L("about.link.repo"), url: GitHubReleaseChecker.repoURL)
                SurgeDivider()
                aboutLinkRow(title: L("about.link.issues"), url: GitHubReleaseChecker.issuesURL)
                SurgeDivider()
                aboutLinkRow(title: L("about.link.releases"), url: GitHubReleaseChecker.releasesURL)
            }

            Spacer(minLength: 0)

            Text("MITNC-1.0 · © 2026 ProcKeep Contributors")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 20)
        .padding(.top, 30)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(SurgeTheme.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .id(appState.config.general.language)
    }

    @ViewBuilder
    private var updateStatusView: some View {
        switch model.updateStatus {
        case .idle:
            HStack(spacing: 7) {
                Circle().fill(SurgeTheme.mutedDot).frame(width: 6.5, height: 6.5)
                Text(L("about.updateIdle"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        case .checking:
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text(L("about.checking"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        case .upToDate:
            HStack(spacing: 7) {
                Circle().fill(SurgeTheme.green).frame(width: 6.5, height: 6.5)
                Text(L("about.upToDate"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SurgeTheme.green)
                    .lineLimit(1)
            }
        case .updateAvailable(let version, _):
            HStack(spacing: 7) {
                Circle().fill(SurgeTheme.cyan).frame(width: 6.5, height: 6.5)
                Text(String(format: L("about.updateAvailable"), version))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SurgeTheme.cyan)
                    .lineLimit(1)
            }
        case .noRelease:
            HStack(spacing: 7) {
                Circle().fill(SurgeTheme.mutedDot).frame(width: 6.5, height: 6.5)
                Text(L("about.noRelease"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        case .failed:
            HStack(spacing: 7) {
                Circle().fill(SurgeTheme.amber).frame(width: 6.5, height: 6.5)
                Text(L("about.checkFailed"))
                    .font(.system(size: 12))
                    .foregroundStyle(SurgeTheme.amber)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var updateActionButton: some View {
        switch model.updateStatus {
        case .updateAvailable(_, let url):
            SurgeButton(L("about.downloadUpdate"), tint: SurgeTheme.cyan) {
                NSWorkspace.shared.open(url)
            }
        default:
            SurgeButton(L("about.checkUpdate"), disabled: model.updateStatus == .checking) {
                model.checkForUpdates()
            }
        }
    }

    private func aboutLinkRow(title: String, url: URL) -> some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            SurgeRow(horizontalPadding: 10, verticalPadding: 7) {
                HStack {
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
    }
}
