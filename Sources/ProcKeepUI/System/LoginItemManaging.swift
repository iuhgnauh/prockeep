import Foundation
import ServiceManagement

public enum ManagedLoginItemStatus: Sendable, Equatable {
    case disabled
    case requiresApproval
    case enabled

    public var isActive: Bool {
        self == .enabled || self == .requiresApproval
    }
}

@MainActor
public protocol LoginItemManaging {
    var isAvailable: Bool { get }
    var status: ManagedLoginItemStatus { get }
    func register() throws
    func unregister() throws
}

@MainActor
public struct SystemLoginItemManager: LoginItemManaging {
    public init() {}

    public var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    public var status: ManagedLoginItemStatus {
        guard isAvailable else { return .disabled }
        return switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        default: .disabled
        }
    }

    public func register() throws {
        if status != .enabled {
            try SMAppService.mainApp.register()
        }
    }

    public func unregister() throws {
        if status.isActive {
            try SMAppService.mainApp.unregister()
        }
    }
}
