import Foundation
import StoreKit

/// Native StoreKit 2 manager for the one-time $7.99 Lifetime Pro Unlock.
/// Free tier: Full BLE scanning, pairing, battery telemetry, media count, BT audio reset, and AI connection test.
/// Lifetime Pro ($7.99 one-time, zero subscriptions): Full-res Wi-Fi media sync + unlimited BYO-AI (Claude/OpenAI/Gemini/OpenRouter/Ollama/Bridge).
@MainActor
final class ProUnlockStore: ObservableObject {
    static let lifetimeProductID = "openglasses.pro.lifetime"

    @Published var isProUnlocked: Bool = false
    @Published var proProduct: Product? = nil
    @Published var isPurchasing: Bool = false
    @Published var statusMessage: String = ""
    @Published var showPaywall: Bool = false

    private var updatesTask: Task<Void, Never>? = nil

    var formattedPrice: String {
        proProduct?.displayPrice ?? "$7.99"
    }

    init() {
        #if DEBUG
        // Keep DEBUG builds easy for open-source self-compilers while Release enforces StoreKit entitlements
        self.isProUnlocked = UserDefaults.standard.bool(forKey: "og.pro.unlocked.cache")
        #else
        self.isProUnlocked = UserDefaults.standard.bool(forKey: "og.pro.unlocked.cache")
        #endif

        updatesTask = Task { [weak self] in
            await self?.listenForTransactions()
        }
        Task { [weak self] in
            await self?.loadProducts()
            await self?.refreshEntitlements()
        }
    }

    deinit {
        updatesTask?.cancel()
    }

    func loadProducts() async {
        do {
            let products = try await Product.products(for: [Self.lifetimeProductID])
            proProduct = products.first
        } catch {
            statusMessage = "StoreKit catalog unavailable right now."
        }
    }

    func refreshEntitlements() async {
        var unlocked = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let tx) = result,
               tx.productID == Self.lifetimeProductID,
               tx.revocationDate == nil {
                unlocked = true
            }
        }
        isProUnlocked = unlocked
        UserDefaults.standard.set(unlocked, forKey: "og.pro.unlocked.cache")
    }

    func purchaseLifetime() async {
        if proProduct == nil {
            await loadProducts()
        }
        guard let product = proProduct else {
            statusMessage = "Lifetime Pro product is not yet active in the App Store. Try again shortly."
            return
        }
        isPurchasing = true
        statusMessage = ""
        defer { isPurchasing = false }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let tx):
                    await tx.finish()
                    isProUnlocked = true
                    UserDefaults.standard.set(true, forKey: "og.pro.unlocked.cache")
                    statusMessage = "✅ Lifetime Pro unlocked! Thank you."
                    showPaywall = false
                case .unverified(_, let err):
                    statusMessage = "Could not verify purchase: \(err.localizedDescription)"
                }
            case .userCancelled:
                statusMessage = ""
            case .pending:
                statusMessage = "Purchase pending approval (Ask to Buy)."
            @unknown default:
                break
            }
        } catch {
            statusMessage = "Purchase failed: \(error.localizedDescription)"
        }
    }

    func restorePurchases() async {
        isPurchasing = true
        statusMessage = "Checking Apple App Store receipts..."
        defer { isPurchasing = false }
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            statusMessage = isProUnlocked
                ? "✅ Lifetime Pro restored!"
                : "No prior Lifetime Pro purchase found for this Apple Account."
            if isProUnlocked { showPaywall = false }
        } catch {
            statusMessage = "Restore failed: \(error.localizedDescription)"
        }
    }

    private func listenForTransactions() async {
        for await result in Transaction.updates {
            if case .verified(let tx) = result {
                await tx.finish()
                await refreshEntitlements()
            }
        }
    }
}
