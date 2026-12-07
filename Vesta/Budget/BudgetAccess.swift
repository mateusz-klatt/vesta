import Foundation

/// Resolved native budget access from negotiated server features and capabilities.
struct BudgetAccess: Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case owner
        case delegate
    }

    let role: Role
    let canView: Bool
    let canEdit: Bool
    let canUseReceipts: Bool
    let canMatchReceipts: Bool
    let permissions: Set<Permission>

    var isDelegatedReadOnly: Bool { role == .delegate && canView && !canEdit }

    static func resolve(
        enabled: Bool,
        features: ServerFeatures?,
        capabilities: Capabilities?
    ) -> BudgetAccess? {
        guard enabled, features?.supports(.budgetNativeRead) == true, let capabilities else { return nil }
        if let own = capabilities.ownBudget, own.canView, own.permissions.contains(.budgetView) {
            // Dual-ledger targets fail closed (ADR #416 section 2).
            guard capabilities.delegatedBudget?.canView != true else { return nil }
            return BudgetAccess(
                role: .owner,
                canView: true,
                canEdit: own.permissions.contains(.budgetEdit),
                canUseReceipts: own.canUseReceipts && own.permissions.contains(.budgetReceiptsAdd),
                canMatchReceipts: own.canUseReceipts && own.permissions.contains(.budgetReceiptsMatch),
                permissions: own.permissions
            )
        }
        guard features?.supportsDelegatedBudget == true,
              capabilities.ownBudget == nil,
              let delegated = capabilities.delegatedBudget,
              delegated.canView,
              delegated.permissions.contains(.budgetView) else {
            return nil
        }
        return BudgetAccess(
            role: .delegate,
            canView: true,
            canEdit: delegated.permissions.contains(.budgetEdit),
            canUseReceipts: delegated.canUseReceipts && delegated.permissions.contains(.budgetReceiptsAdd),
            canMatchReceipts: delegated.canUseReceipts && delegated.permissions.contains(.budgetReceiptsMatch),
            permissions: delegated.permissions
        )
    }
}
