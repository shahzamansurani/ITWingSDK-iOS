import StoreKit
import UIKit
import WebKit

public struct ITWingActiveSubscription: Sendable {
    public let productId: String
    public let name: String
    public let displayPrice: String
    public let productType: String
    public let billingPeriod: String
    public let removesAds: Bool
    public let expiryDate: Date?
}

public final class ITWingSubscriptionManager {
    public static let shared = ITWingSubscriptionManager()

    public private(set) var hasPremiumAccess = false
    public private(set) var activeSubscription: ITWingActiveSubscription?
    public private(set) var lastStoreKitMessage: String?

    private var updatesTask: Task<Void, Never>?
    private var loadedStoreProductIds: Set<String> = []
    private var presentationInFlight = false

    private init() {
        if #available(iOS 15.0, *) {
            updatesTask = Task { [weak self] in
                for await result in Transaction.updates {
                    guard case .verified(let transaction) = result else { continue }
                    _ = await self?.verifyWithBackend(transaction: transaction, signedTransaction: result.jwsRepresentation)
                    await transaction.finish()
                    await self?.sync()
                }
            }
        }
    }

    @available(iOS 15.0, *)
    public func sync() async {
        let configs = Dictionary(uniqueKeysWithValues: ITWingSDK.subscriptionProducts()
            .filter { $0.store == "app_store" }
            .map { ($0.productId, $0) })
        let productsById = await loadStoreProducts(configs: Array(configs.values))
        var latest: ITWingActiveSubscription?
        var removesAds = false
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  let productConfig = configs[transaction.productID],
                  transaction.revocationDate == nil,
                  transaction.expirationDate.map({ $0 > Date() }) ?? true else { continue }
            _ = await verifyWithBackend(
                transaction: transaction,
                signedTransaction: result.jwsRepresentation,
                storeProduct: productsById[transaction.productID]
            )
            let candidate = ITWingActiveSubscription(
                productId: transaction.productID,
                name: productConfig.name,
                displayPrice: productsById[transaction.productID]?.displayPrice ?? formattedPrice(productConfig),
                productType: productConfig.productType,
                billingPeriod: productsById[transaction.productID]?.subscription?.subscriptionPeriod.displayLabel ?? productConfig.billingPeriod,
                removesAds: productConfig.removesAds,
                expiryDate: transaction.expirationDate
            )
            if latest == nil || (candidate.expiryDate ?? .distantFuture) > (latest?.expiryDate ?? .distantPast) {
                latest = candidate
            }
            removesAds = removesAds || productConfig.removesAds
        }
        let resolvedSubscription = latest
        let shouldRemoveAds = removesAds
        await MainActor.run {
            self.hasPremiumAccess = resolvedSubscription != nil
            self.activeSubscription = resolvedSubscription
            ITWingSDK.setPremiumAdsBlocked(shouldRemoveAds)
        }
    }

    @available(iOS 15.0, *)
    public func purchase(_ config: SubscriptionProductConfig, from presenter: UIViewController) async -> Bool {
        do {
            guard let product = try await Product.products(for: [config.productId]).first else {
                await MainActor.run {
                    let message = self.storeKitUnavailableMessage(for: config)
                    self.lastStoreKitMessage = message
                    ITWingUI.showError(from: presenter, title: "Purchase unavailable", message: message)
                }
                return false
            }
            ITWingSDK.setPurchaseFlowAdsBlocked(true)
            defer { ITWingSDK.setPurchaseFlowAdsBlocked(false) }
            let result = try await product.purchase()
            guard case .success(let verification) = result,
                  case .verified(let transaction) = verification else {
                return false
            }
            // StoreKit's `.verified` result is the cryptographic purchase
            // authority on-device. Backend verification records and syncs the
            // entitlement across IT Wing services, but a temporary backend or
            // network failure must not turn a completed App Store purchase into
            // an app-visible failure. `sync()` retries this acknowledgement on
            // launch and restore.
            let backendVerified = await verifyWithBackend(
                transaction: transaction,
                signedTransaction: verification.jwsRepresentation,
                storeProduct: product
            )
            if !backendVerified {
                AnalyticsClient.shared.track("app_store_verification_deferred", properties: [
                    "product_id": transaction.productID,
                    "transaction_id": String(transaction.id),
                ])
            }
            await transaction.finish()
            if config.consumable {
                return true
            }
            let active = ITWingActiveSubscription(
                productId: transaction.productID,
                name: config.name,
                displayPrice: product.displayPrice,
                productType: config.productType,
                billingPeriod: product.subscription?.subscriptionPeriod.displayLabel ?? config.billingPeriod,
                removesAds: config.removesAds,
                expiryDate: transaction.expirationDate
            )
            await MainActor.run {
                self.hasPremiumAccess = true
                self.activeSubscription = active
                ITWingSDK.setPremiumAdsBlocked(config.removesAds)
            }
            return true
        } catch {
            await MainActor.run {
                ITWingUI.showError(from: presenter, title: "Purchase failed", message: "The purchase could not be completed. Please try again.")
            }
            return false
        }
    }

    @available(iOS 15.0, *)
    public func restore(from presenter: UIViewController? = nil) async -> Bool {
        do {
            try await AppStore.sync()
            await sync()
            if !hasPremiumAccess, let presenter {
                await MainActor.run {
                    ITWingUI.showError(from: presenter, title: "No purchases found", message: "No active subscription or non-consumable purchase was found for this Apple ID.")
                }
            }
            return hasPremiumAccess
        } catch {
            if let presenter {
                await MainActor.run {
                    ITWingUI.showError(from: presenter, title: "Restore failed", message: error.localizedDescription)
                }
            }
            return false
        }
    }

    @available(iOS 15.0, *)
    @MainActor
    public func showPurchaseDialog(
        from presenter: UIViewController,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard !presentationInFlight else { completion?(false); return }
        presentationInFlight = true
        let configs = ITWingSDK.subscriptionProducts().filter { $0.store == "app_store" }
        guard !configs.isEmpty else {
            presentationInFlight = false
            ITWingUI.showError(from: presenter, title: "No products", message: "No App Store subscriptions or purchases are enabled for this app in IT Wing admin.")
            completion?(false)
            return
        }

        let loading = ITWingPurchaseLoadingViewController()
        loading.modalPresentationStyle = .overFullScreen
        loading.modalTransitionStyle = .crossDissolve
        presenter.present(loading, animated: true)

        Task {
            let productsById = await self.loadStoreProducts(configs: configs)
            // Never turn a transient StoreKit/App Store catalog failure into an
            // empty paywall. Admin configuration remains the source of which
            // plans are offered; StoreKit supplies the authoritative localized
            // price and is still required before a purchase can complete.
            let unavailableProductIds = configs
                .map(\.productId)
                .filter { productsById[$0] == nil }
            let dialog = ITWingPurchaseViewController(
                configs: configs,
                storeProducts: productsById,
                storeKitMessage: unavailableProductIds.isEmpty
                    ? nil
                    : self.missingStoreKitProductsMessage(unavailableProductIds),
                activeSubscription: activeSubscription,
                paywall: ITWingSDK.config.subscriptions.paywall,
                purchase: { [weak self] config, controller in
                    guard let self else { return false }
                    return await self.purchase(config, from: controller)
                },
                restore: { [weak self] controller in
                    guard let self else { return false }
                    return await self.restore(from: controller)
                },
                completion: { [weak self] result in
                    self?.presentationInFlight = false
                    completion?(result)
                }
            )
            dialog.modalPresentationStyle = .fullScreen
            dialog.modalTransitionStyle = .crossDissolve
            let presentDialog = {
                guard presenter.viewIfLoaded?.window != nil else {
                    self.presentationInFlight = false
                    completion?(false)
                    return
                }
                ITWingSDK.markDailyPaywallShown()
                presenter.present(dialog, animated: true)
            }
            if loading.presentingViewController != nil {
                loading.dismiss(animated: false, completion: presentDialog)
            } else {
                presentDialog()
            }
        }
    }

    @available(iOS 15.0, *)
    public func diagnostics() -> [String: Any] {
        let configured = ITWingSDK.subscriptionProducts()
            .filter { $0.store == "app_store" }
            .map(\.productId)
        return [
            "configured_products": configured,
            "loaded_store_products": Array(loadedStoreProductIds).sorted(),
            "missing_store_products": configured.filter { !loadedStoreProductIds.contains($0) },
            "bundle_id": Bundle.main.bundleIdentifier ?? "",
            "last_storekit_message": lastStoreKitMessage ?? "",
        ]
    }

    @available(iOS 15.0, *)
    private func verifyWithBackend(transaction: Transaction, signedTransaction: String, storeProduct: Product? = nil) async -> Bool {
        let config = ITWingSDK.subscriptionProducts().first { $0.store == "app_store" && $0.productId == transaction.productID }
        var payload: [String: Any] = [
            "store": "app_store",
            "product_type": config?.productType ?? (transaction.productType == .autoRenewable ? "subscription" : "inapp"),
            "product_id": transaction.productID,
            "signed_transaction_info": signedTransaction,
            "original_transaction_id": "\(transaction.originalID)",
            "order_id": String(transaction.id)
        ]
        if let webOrderLineItemID = transaction.webOrderLineItemID {
            payload["web_order_line_item_id"] = "\(webOrderLineItemID)"
        }
        if let subscriptionGroupID = storeProduct?.subscription?.subscriptionGroupID ?? config?.subscriptionGroupId, !subscriptionGroupID.isEmpty {
            payload["subscription_group_id"] = subscriptionGroupID
        }
        if let price = transaction.price {
            payload["charged_price"] = NSDecimalNumber(decimal: price).doubleValue
        }
        if #available(iOS 16.0, *), let currency = transaction.currency?.identifier {
            payload["charged_currency"] = currency
        }
        do {
            return try await ITWingSDK.repo?.verifyPurchase(payload: payload) ?? false
        } catch {
            return false
        }
    }

    private func formattedPrice(_ config: SubscriptionProductConfig?) -> String {
        guard let price = config?.price else { return "See price in App Store" }
        return "\(config?.currency ?? "") \(price)"
    }

    @available(iOS 15.0, *)
    private func loadStoreProducts(configs: [SubscriptionProductConfig]) async -> [String: Product] {
        let productIds = Array(Set(configs.map(\.productId).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        guard !productIds.isEmpty else {
            await MainActor.run {
                self.loadedStoreProductIds = []
                self.lastStoreKitMessage = "No App Store product IDs are configured in ITWing admin."
            }
            return [:]
        }

        var lastError: Error?
        for attempt in 1...3 {
            do {
                let products = try await Product.products(for: productIds)
                let productsById = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })
                if !productsById.isEmpty || attempt == 3 {
                    let loadedIds = Set(productsById.keys)
                    let missingIds = productIds.filter { !loadedIds.contains($0) }
                    await MainActor.run {
                        self.loadedStoreProductIds = loadedIds
                        self.lastStoreKitMessage = missingIds.isEmpty ? nil : self.missingStoreKitProductsMessage(missingIds)
                    }
                    return productsById
                }
            } catch {
                lastError = error
                if attempt == 3 { break }
            }
            try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
        }
        await MainActor.run {
            self.loadedStoreProductIds = []
            self.lastStoreKitMessage = "StoreKit could not load App Store products: \(lastError?.localizedDescription ?? "Unknown App Store error")"
        }
        return [:]
    }

    private func storeKitUnavailableMessage(for config: SubscriptionProductConfig) -> String {
        lastStoreKitMessage?.nonEmpty
            ?? missingStoreKitProductsMessage([config.productId])
    }

    private func missingStoreKitProductsMessage(_ productIds: [String]) -> String {
        let ids = productIds.joined(separator: ", ")
        return "The App Store did not return product details for \(ids). Confirm the bundle ID, App Store Connect app record, product status, signed build/TestFlight or StoreKit configuration file, Paid Apps agreements, and exact product ID."
    }
}

@available(iOS 15.0, *)
private final class ITWingPurchaseLoadingViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.35)

        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 18
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.16
        card.layer.shadowRadius = 18
        card.layer.shadowOffset = CGSize(width: 0, height: 8)

        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = ITWingSDK.uiColor("primary", defaultValue: .systemBlue)
        spinner.startAnimating()

        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.text = "Loading App Store plans…"
        label.font = .systemFont(ofSize: 16, weight: .semibold)
        label.textColor = .label
        label.numberOfLines = 0
        label.textAlignment = .center

        view.addSubview(card)
        card.addSubview(spinner)
        card.addSubview(label)
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 28),
            card.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -28),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            spinner.topAnchor.constraint(equalTo: card.topAnchor, constant: 22),
            spinner.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            label.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 14),
            label.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
            label.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -22),
        ])
    }
}

@available(iOS 15.0, *)
private final class ITWingPurchaseViewController: UIViewController {
    private let configs: [SubscriptionProductConfig]
    private let storeProducts: [String: Product]
    private let storeKitMessage: String?
    private let activeSubscription: ITWingActiveSubscription?
    private let paywall: PaywallConfig
    private let purchase: (SubscriptionProductConfig, UIViewController) async -> Bool
    private let restore: (UIViewController) async -> Bool
    private let completion: ((Bool) -> Void)?
    private let statusLabel = UILabel()
    private var deliveredResult = false

    init(
        configs: [SubscriptionProductConfig],
        storeProducts: [String: Product],
        storeKitMessage: String?,
        activeSubscription: ITWingActiveSubscription?,
        paywall: PaywallConfig = PaywallConfig(),
        purchase: @escaping (SubscriptionProductConfig, UIViewController) async -> Bool,
        restore: @escaping (UIViewController) async -> Bool,
        completion: ((Bool) -> Void)?
    ) {
        self.configs = configs
        self.storeProducts = storeProducts
        self.storeKitMessage = storeKitMessage
        self.activeSubscription = activeSubscription
        self.paywall = paywall
        self.purchase = purchase
        self.restore = restore
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        let primary = ITWingSDK.uiColor("primary", defaultValue: .systemBlue)
        view.backgroundColor = .white
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false; scroll.alwaysBounceVertical = true
        let content = UIStackView(); content.translatesAutoresizingMaskIntoConstraints = false; content.axis = .vertical; content.spacing = 12
        let surface = UIView(); surface.translatesAutoresizingMaskIntoConstraints = false; surface.backgroundColor = .white; surface.layer.cornerRadius = 0; surface.clipsToBounds = true
        let footer = UIStackView(); footer.translatesAutoresizingMaskIntoConstraints = false; footer.axis = .vertical; footer.spacing = 6; footer.backgroundColor = .white; footer.isLayoutMarginsRelativeArrangement = true; footer.layoutMargins = UIEdgeInsets(top: 8, left: 22, bottom: 12, right: 22)
        let purchaseSpinner = UIActivityIndicatorView(style: .medium); purchaseSpinner.color = primary; purchaseSpinner.hidesWhenStopped = true
        scroll.isScrollEnabled = false; scroll.alwaysBounceVertical = false; scroll.showsVerticalScrollIndicator = false; scroll.bounces = false
        view.addSubview(surface); surface.addSubview(scroll); scroll.addSubview(content); surface.addSubview(footer)

        let top = UIView(); top.translatesAutoresizingMaskIntoConstraints = false
        let heroGradient = CAGradientLayer(); heroGradient.colors = [UIColor(red: 0.81, green: 0.89, blue: 1, alpha: 1).cgColor, UIColor(red: 0.96, green: 0.98, blue: 1, alpha: 1).cgColor]; heroGradient.startPoint = CGPoint(x: 0.5, y: 0); heroGradient.endPoint = CGPoint(x: 0.5, y: 1); top.layer.insertSublayer(heroGradient, at: 0)
        let crown = UIImageView(image: UIImage(systemName: "crown.fill")); crown.translatesAutoresizingMaskIntoConstraints = false; crown.tintColor = UIColor(red: 1.0, green: 0.70, blue: 0.08, alpha: 1); crown.contentMode = .scaleAspectFit
        let close = UIButton(type: .system); close.translatesAutoresizingMaskIntoConstraints = false; close.setImage(UIImage(systemName: "xmark"), for: .normal); close.tintColor = .secondaryLabel; close.accessibilityLabel = "Close paywall"; close.addAction(UIAction { [weak self] _ in self?.dismissResult(false) }, for: .touchUpInside)
        top.addSubview(crown); top.addSubview(close)
        NSLayoutConstraint.activate([top.heightAnchor.constraint(equalToConstant: 156), crown.widthAnchor.constraint(equalToConstant: 126), crown.heightAnchor.constraint(equalToConstant: 110), crown.centerXAnchor.constraint(equalTo: top.centerXAnchor), crown.centerYAnchor.constraint(equalTo: top.centerYAnchor), close.trailingAnchor.constraint(equalTo: top.trailingAnchor, constant: -10), close.topAnchor.constraint(equalTo: top.topAnchor, constant: 10), close.widthAnchor.constraint(equalToConstant: 44), close.heightAnchor.constraint(equalToConstant: 44)])
        content.addArrangedSubview(top)

        let heading = label(paywall.headline, size: 32, weight: .bold, color: ITWingSDK.uiColor("premium_title_color", defaultValue: .label)); heading.textAlignment = .center; heading.numberOfLines = 0; content.addArrangedSubview(heading)
        let subtitle = label(paywall.subtitle, size: 15, weight: .regular, color: ITWingSDK.uiColor("premium_text_color", defaultValue: .secondaryLabel)); subtitle.textAlignment = .center; subtitle.numberOfLines = 0; content.addArrangedSubview(subtitle)

        let benefits = UIStackView(); benefits.axis = .vertical; benefits.spacing = 8
        for benefit in paywall.benefits.prefix(5) {
            let row = UIStackView(); row.axis = .horizontal; row.alignment = .center; row.spacing = 10
            let icon = UIImageView(image: UIImage(systemName: "checkmark.circle.fill")); icon.tintColor = primary; icon.translatesAutoresizingMaskIntoConstraints = false
            let text = label(benefit, size: 14, weight: .medium, color: .label); text.numberOfLines = 0
            row.addArrangedSubview(icon); row.addArrangedSubview(text); icon.widthAnchor.constraint(equalToConstant: 28).isActive = true; icon.heightAnchor.constraint(equalToConstant: 28).isActive = true; benefits.addArrangedSubview(row)
        }
        content.addArrangedSubview(benefits)

        let planTitle = label("Choose your plan", size: 17, weight: .bold, color: .label); content.addArrangedSubview(planTitle)
        let plans = UIStackView(); plans.axis = .vertical; plans.spacing = 10; content.addArrangedSubview(plans)
        var planRows: [UIView] = []; var selection = configs.firstIndex { $0.id == paywall.defaultProductId || $0.productId == paywall.defaultProductId } ?? 0; var purchaseButton: UIButton!
        func selectPlan(_ index: Int) {
            selection = max(0, min(index, configs.count - 1))
            for (rowIndex, row) in planRows.enumerated() { let selected = rowIndex == selection; row.layer.borderColor = (selected ? primary : UIColor.separator).cgColor; row.layer.borderWidth = selected ? 2 : 1; row.backgroundColor = selected ? primary.withAlphaComponent(0.08) : .white; if let radio = row.viewWithTag(909) as? UIButton { radio.setImage(UIImage(systemName: selected ? "checkmark.circle.fill" : "circle"), for: .normal); radio.tintColor = selected ? primary : .secondaryLabel } }
            let config = configs[selection]; let owned = activeSubscription?.productId == config.productId; purchaseButton.setTitle(owned ? "Active purchase" : actionTitle(for: config), for: .normal); purchaseButton.isEnabled = !owned; purchaseButton.alpha = owned ? 0.72 : 1
        }
        for (index, config) in configs.enumerated() {
            let product = storeProducts[config.productId]; let row = UIView(); row.translatesAutoresizingMaskIntoConstraints = false; row.layer.cornerRadius = 17; row.clipsToBounds = true; row.isAccessibilityElement = true
            let radio = UIButton(type: .system); radio.translatesAutoresizingMaskIntoConstraints = false; radio.tag = 909; radio.addAction(UIAction { _ in selectPlan(index) }, for: .touchUpInside)
            let name = label(config.name.nonEmpty ?? product?.displayName ?? config.productId, size: 16, weight: .bold, color: .label); name.numberOfLines = 2
            let price = label(product?.displayPrice ?? configuredPrice(config), size: 18, weight: .bold, color: primary); price.textAlignment = .right; price.numberOfLines = 2; price.setContentCompressionResistancePriority(.required, for: .horizontal)
            let period = label(config.productType == "inapp" || config.billingPeriod == "lifetime" ? "One-time purchase" : periodLabel(config: config, product: product), size: 12, weight: .regular, color: .secondaryLabel); period.textAlignment = .right
            let copy = UIStackView(arrangedSubviews: [name, period]); copy.axis = .vertical; copy.alignment = .fill; copy.spacing = 2
            let line = UIStackView(arrangedSubviews: [radio, copy, price]); line.translatesAutoresizingMaskIntoConstraints = false; line.axis = .horizontal; line.alignment = .center; line.spacing = 10; row.addSubview(line)
            NSLayoutConstraint.activate([radio.widthAnchor.constraint(equalToConstant: 24), radio.heightAnchor.constraint(equalToConstant: 44), line.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12), line.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14), line.topAnchor.constraint(equalTo: row.topAnchor, constant: 8), line.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -8)])
            let offer = offerText(config: config, product: product); if let offer { name.text = "\(name.text ?? "")  ·  \(offer)" }
            row.accessibilityLabel = "\(name.text ?? "Plan"), \(price.text ?? "")"; planRows.append(row); plans.addArrangedSubview(row)
        }
        statusLabel.numberOfLines = 0; statusLabel.font = .systemFont(ofSize: 13, weight: .semibold); statusLabel.textColor = primary; statusLabel.isHidden = activeSubscription == nil && storeKitMessage?.nonEmpty == nil; statusLabel.text = activeSubscription == nil ? storeKitMessage?.nonEmpty : activeDescription(); content.addArrangedSubview(statusLabel)
        let terms = label("", size: 12, weight: .regular, color: .secondaryLabel); terms.numberOfLines = 0; terms.textAlignment = .center; content.addArrangedSubview(terms)
        purchaseButton = filledButton(title: paywall.ctaLabel, color: primary); purchaseButton.heightAnchor.constraint(equalToConstant: 56).isActive = true; footer.addArrangedSubview(purchaseSpinner); footer.addArrangedSubview(purchaseButton)
        func updateTerms() { let config = configs[selection]; terms.text = config.productType == "inapp" || config.billingPeriod == "lifetime" ? "Pay once for lifetime access.\nNo automatic renewal." : "Subscription renews automatically at the displayed price.\nCancel anytime in your App Store account settings." }
        purchaseButton.addAction(UIAction { [weak self, weak purchaseButton] _ in guard let self else { return }; let config = configs[selection]; purchaseButton?.isEnabled = false; purchaseSpinner.startAnimating(); purchaseButton?.setTitle("Opening App Store…", for: .normal); self.statusLabel.isHidden = false; self.statusLabel.text = "Opening secure App Store checkout…"; Task { let success = await self.purchase(config, self); await MainActor.run { if success { purchaseSpinner.stopAnimating(); self.dismissResult(true) } else { purchaseSpinner.stopAnimating(); purchaseButton?.isEnabled = true; purchaseButton?.setTitle(self.actionTitle(for: config), for: .normal); self.statusLabel.text = "The purchase was not completed. You can retry or restore an existing purchase." } } } }, for: .touchUpInside)
        let restoreButton = legalButton(title: paywall.restoreLabel, primary: primary); restoreButton.addAction(UIAction { [weak self, weak restoreButton] _ in guard let self else { return }; restoreButton?.isEnabled = false; purchaseSpinner.startAnimating(); restoreButton?.setTitle("Checking…", for: .normal); self.statusLabel.isHidden = false; self.statusLabel.text = "Checking your App Store purchases…"; Task { let restored = await self.restore(self); await MainActor.run { purchaseSpinner.stopAnimating(); restoreButton?.isEnabled = true; restoreButton?.setTitle(restored ? "Restored" : self.paywall.restoreLabel, for: .normal); self.statusLabel.isHidden = false; self.statusLabel.text = restored ? "Your purchase was restored successfully." : "No active purchase was found on this App Store account."; if restored { self.deliver(true) } } } }, for: .touchUpInside)
        let legalLinks = UIStackView(); legalLinks.axis = .horizontal; legalLinks.alignment = .center; legalLinks.distribution = .fillEqually; legalLinks.spacing = 4; let privacy = legalButton(title: "Privacy", primary: primary); privacy.addAction(UIAction { [weak self] _ in self?.presentLegal(kind: "privacy", title: "Privacy Policy") }, for: .touchUpInside); let termsLink = legalButton(title: "Terms of Use", primary: primary); termsLink.addAction(UIAction { [weak self] _ in self?.presentLegal(kind: "terms", title: "Terms of Use") }, for: .touchUpInside); legalLinks.addArrangedSubview(restoreButton); legalLinks.addArrangedSubview(termsLink); legalLinks.addArrangedSubview(privacy); footer.addArrangedSubview(legalLinks)
        NSLayoutConstraint.activate([surface.leadingAnchor.constraint(equalTo: view.leadingAnchor), surface.trailingAnchor.constraint(equalTo: view.trailingAnchor), surface.topAnchor.constraint(equalTo: view.topAnchor), surface.bottomAnchor.constraint(equalTo: view.bottomAnchor), scroll.leadingAnchor.constraint(equalTo: surface.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: surface.trailingAnchor), scroll.topAnchor.constraint(equalTo: surface.topAnchor), scroll.bottomAnchor.constraint(equalTo: footer.topAnchor), footer.leadingAnchor.constraint(equalTo: surface.leadingAnchor), footer.trailingAnchor.constraint(equalTo: surface.trailingAnchor), footer.bottomAnchor.constraint(equalTo: surface.bottomAnchor), content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 22), content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -22), content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 0), content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16), content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -44)])
        view.layoutIfNeeded(); heroGradient.frame = top.bounds
        selectPlan(selection); updateTerms()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        deliver(false)
    }

    private func actionTitle(for config: SubscriptionProductConfig) -> String {
        let label = (config.name.nonEmpty ?? config.billingPeriod.replacingOccurrences(of: "_", with: " ").capitalized).trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " Plan", with: "", options: [.caseInsensitive, .backwards])
        let configured = paywall.ctaLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if configured.range(of: "{plan}", options: .caseInsensitive) != nil {
            return configured.replacingOccurrences(of: "{plan}", with: label.lowercased(), options: .caseInsensitive)
        }
        if configured.caseInsensitiveCompare("Subscribe yearly") == .orderedSame || configured.caseInsensitiveCompare("Continue") == .orderedSame {
            return config.productType.lowercased() == "inapp" || config.billingPeriod.lowercased() == "lifetime"
                ? "Buy \(label.lowercased())"
                : "Subscribe \(label.lowercased())"
        }
        return configured.isEmpty ? "Subscribe \(label.lowercased())" : configured
    }

    private func productCard(config: SubscriptionProductConfig, primary: UIColor) -> UIView {
        let product = storeProducts[config.productId]
        let card = UIStackView()
        card.axis = .vertical
        card.spacing = 7
        card.isLayoutMarginsRelativeArrangement = true
        card.layoutMargins = UIEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        card.backgroundColor = ITWingSDK.uiColor("premium_card_background_color", defaultValue: .secondarySystemBackground)
        card.layer.cornerRadius = 14
        card.layer.borderWidth = 1
        card.layer.borderColor = ITWingSDK.uiColor("premium_card_border_color", defaultValue: .separator).cgColor

        let name = label(config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (product?.displayName ?? config.productId) : config.name, size: 16, weight: .bold, color: .label)
        name.numberOfLines = 2
        name.textAlignment = .center
        card.addArrangedSubview(name)
        let billing = config.productType == "inapp" || config.billingPeriod == "lifetime"
            ? "Lifetime"
            : periodLabel(config: config, product: product)
        let price = label("\(product?.displayPrice ?? configuredPrice(config)) billed \(billing.lowercased())", size: 28, weight: .heavy, color: primary)
        price.numberOfLines = 2
        price.textAlignment = .center
        price.adjustsFontSizeToFitWidth = true
        price.minimumScaleFactor = 0.75
        price.setContentCompressionResistancePriority(.required, for: .vertical)
        card.addArrangedSubview(price)

        if let offer = offerText(config: config, product: product) {
            card.addArrangedSubview(label(offer, size: 13, weight: .semibold, color: primary))
        }
        let oneTime = config.productType == "inapp" || config.billingPeriod == "lifetime"
        let productType = oneTime ? "One-time purchase" : "Subscription"
        card.addArrangedSubview(label("Plan: \(config.name.nonEmpty ?? product?.displayName ?? config.productId)", size: 13, weight: .semibold, color: .secondaryLabel))
        card.addArrangedSubview(label("Billing: \(productType) | \(billing)", size: 13, weight: .semibold, color: .secondaryLabel))
        let description = config.productDescription?.nonEmpty
            ?? product?.description.nonEmpty
            ?? config.entitlements?.keys.map { $0.replacingOccurrences(of: "_", with: " ") }.joined(separator: ", ").nonEmpty
            ?? "Secure App Store checkout. Active purchases are restored automatically."
        let descriptionLabel = label(description, size: 13, weight: .regular, color: .secondaryLabel)
        descriptionLabel.numberOfLines = 0
        card.addArrangedSubview(descriptionLabel)

        let owned = activeSubscription?.productId == config.productId
        let button = filledButton(title: owned ? "Active purchase" : (activeSubscription == nil || oneTime ? "Continue" : "Change plan"), color: primary)
        button.isEnabled = !owned
        button.alpha = button.isEnabled ? 1 : 0.65
        button.addAction(UIAction { [weak self, weak button] _ in
            guard let self else { return }
            button?.isEnabled = false
            button?.setTitle("Opening App Store...", for: .normal)
            self.statusLabel.isHidden = false
            self.statusLabel.text = "Opening secure App Store checkout..."
            Task {
                let success = await self.purchase(config, self)
                await MainActor.run {
                    if success {
                        self.statusLabel.text = "Purchase completed successfully."
                        self.dismissResult(true)
                    } else {
                        button?.isEnabled = true
                        button?.setTitle(self.activeSubscription == nil || oneTime ? "Continue" : "Change plan", for: .normal)
                        self.statusLabel.text = "The purchase was not completed. You can retry or restore an existing purchase."
                    }
                }
            }
        }, for: .touchUpInside)
        card.addArrangedSubview(button)
        return card
    }

    private func periodLabel(config: SubscriptionProductConfig, product: Product?) -> String {
        guard let period = product?.subscription?.subscriptionPeriod else {
            return config.billingPeriod.replacingOccurrences(of: "_", with: " ").capitalized
        }
        let unit: String
        switch period.unit {
        case .day: unit = period.value == 1 ? "day" : "days"
        case .week: unit = period.value == 1 ? "week" : "weeks"
        case .month: unit = period.value == 1 ? "month" : "months"
        case .year: unit = period.value == 1 ? "year" : "years"
        @unknown default: unit = "period"
        }
        return period.value == 1 ? unit.capitalized : "\(period.value) \(unit)"
    }

    private func activeDescription() -> String {
        guard let activeSubscription else { return "" }
        let expiry = activeSubscription.expiryText
        return "Premium is active\nPlan: \(activeSubscription.name)\nBilling: \(activeSubscription.billingDisplay)\n\(expiry)"
    }

    private func offerText(config: SubscriptionProductConfig, product: Product?) -> String? {
        if let original = config.formattedOriginalPrice?.nonEmpty {
            return "\(config.offerLabel?.nonEmpty ?? "Limited offer"): was \(original)"
        }
        if product?.subscription?.introductoryOffer != nil {
            return config.offerLabel?.nonEmpty ?? "Introductory offer available"
        }
        return config.offerLabel?.nonEmpty
    }

    private func configuredPrice(_ config: SubscriptionProductConfig) -> String {
        guard let price = config.price else { return "See price in App Store" }
        return "\(config.currency ?? "") \(String(format: "%.2f", price))".trimmingCharacters(in: .whitespaces)
    }

    private func label(_ text: String, size: CGFloat, weight: UIFont.Weight, color: UIColor) -> UILabel {
        let result = UILabel()
        result.text = text
        result.font = .systemFont(ofSize: size, weight: weight)
        result.textColor = color
        return result
    }

    private func filledButton(title: String, color: UIColor) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        button.backgroundColor = color
        button.layer.cornerRadius = 12
        button.heightAnchor.constraint(equalToConstant: 46).isActive = true
        return button
    }

    private func outlinedButton(title: String, color: UIColor) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(color, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        button.layer.cornerRadius = 12
        button.layer.borderWidth = 1
        button.layer.borderColor = color.cgColor
        button.heightAnchor.constraint(equalToConstant: 46).isActive = true
        return button
    }

    private func legalButton(title: String, primary: UIColor) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(primary, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        button.titleLabel?.numberOfLines = 2
        button.titleLabel?.textAlignment = .center
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return button
    }

    private func presentLegal(kind: String, title: String) {
        let urlString = ITWingSDK.appUrl(kind)
            ?? (kind == "terms" ? "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/" : nil)
        let controller = ITWingLegalViewController(
            title: title,
            urlString: urlString,
            content: ITWingSDK.legalContent(kind)
        )
        controller.modalPresentationStyle = .fullScreen
        present(controller, animated: true)
    }

    private func dismissResult(_ result: Bool) {
        deliver(result)
        dismiss(animated: true)
    }

    private func deliver(_ result: Bool) {
        guard !deliveredResult else { return }
        deliveredResult = true
        completion?(result)
    }
}

@available(iOS 15.0, *)
private final class ITWingLegalViewController: UIViewController {
    private let legalTitle: String
    private let urlString: String?
    private let content: String?

    init(title: String, urlString: String?, content: String?) {
        legalTitle = title
        self.urlString = urlString
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let toolbar = UIView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.backgroundColor = .systemBackground

        let backButton = UIButton(type: .system)
        backButton.translatesAutoresizingMaskIntoConstraints = false
        backButton.setImage(UIImage(systemName: "chevron.left"), for: .normal)
        backButton.tintColor = ITWingSDK.uiColor("primary", defaultValue: .systemBlue)
        backButton.accessibilityLabel = "Back"
        backButton.addTarget(self, action: #selector(close), for: .touchUpInside)

        let titleLabel = UILabel()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = legalTitle
        titleLabel.font = .systemFont(ofSize: 18, weight: .bold)
        titleLabel.textColor = .label
        titleLabel.textAlignment = .center
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.8

        let separator = UIView()
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.backgroundColor = .separator

        toolbar.addSubview(backButton)
        toolbar.addSubview(titleLabel)
        toolbar.addSubview(separator)

        let webView = WKWebView(frame: .zero)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(toolbar)
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            toolbar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 56),
            backButton.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 8),
            backButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 44),
            backButton.heightAnchor.constraint(equalToConstant: 44),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: backButton.trailingAnchor, constant: 8),
            titleLabel.centerXAnchor.constraint(equalTo: toolbar.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: toolbar.trailingAnchor, constant: -52),
            separator.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        if let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let kind = legalTitle.lowercased().contains("privacy") ? "privacy" : "terms"
            let format = ITWingSDK.config.app.legal[kind]?.format ?? "text"
            webView.loadHTMLString(styledLegalHTML(content: content, format: format), baseURL: nil)
        } else if let urlString, let url = URL(string: urlString) {
            webView.load(URLRequest(url: url))
        } else {
            webView.loadHTMLString(styledLegalHTML(content: "This document is temporarily unavailable.", format: "text"), baseURL: nil)
        }
    }

    private func styledLegalHTML(content: String, format: String) -> String {
        let appleEULAURL = "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/"
        let style = """
        <meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
        <style>
        :root{color-scheme:light}*{box-sizing:border-box}
        body{margin:0;padding:24px 20px 40px;font-family:-apple-system,BlinkMacSystemFont,"Helvetica Neue",Arial,sans-serif;font-size:16px;line-height:1.62;color:#111827;background:#fff;overflow-wrap:anywhere}
        h1{font-size:26px;line-height:1.22;margin:0 0 20px;color:#111827}h2{font-size:20px;line-height:1.3;margin:28px 0 10px;color:#111827}h3{font-size:17px;line-height:1.35;margin:22px 0 8px;color:#111827}
        p{margin:0 0 14px}ul,ol{padding-left:24px;margin:8px 0 18px}li{margin:0 0 8px}a{color:#4f46e5;text-decoration:underline;font-weight:600}strong,b{color:#111827}hr{border:0;border-top:1px solid #e5e7eb;margin:24px 0}
        </style>
        """
        if format.lowercased() == "html" {
            var linkedContent = content
            if linkedContent.range(of: appleEULAURL, options: .caseInsensitive) == nil,
               linkedContent.range(of: "Apple Standard EULA", options: .caseInsensitive) != nil {
                linkedContent = linkedContent.replacingOccurrences(
                    of: "Apple Standard EULA",
                    with: "<a href=\"\(appleEULAURL)\">Apple Standard EULA</a>",
                    options: .caseInsensitive
                )
            } else if linkedContent.range(of: "href=\"\(appleEULAURL)", options: .caseInsensitive) == nil,
                      linkedContent.range(of: "href='\(appleEULAURL)", options: .caseInsensitive) == nil {
                linkedContent = linkedContent.replacingOccurrences(
                    of: appleEULAURL,
                    with: "<a href=\"\(appleEULAURL)\">Apple Standard EULA</a>",
                    options: .caseInsensitive
                )
            }
            if linkedContent.range(of: "<html", options: .caseInsensitive) != nil {
                if let headEnd = linkedContent.range(of: "</head>", options: .caseInsensitive) {
                    var document = linkedContent
                    document.insert(contentsOf: style, at: headEnd.lowerBound)
                    return document
                }
                return linkedContent.replacingOccurrences(of: "<html>", with: "<html><head>\(style)</head>", options: .caseInsensitive)
            }
            return "<html><head>\(style)</head><body>\(linkedContent)</body></html>"
        }
        var escaped = content
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        escaped = escaped.replacingOccurrences(
            of: appleEULAURL,
            with: "<a href=\"\(appleEULAURL)\">Apple Standard EULA</a>",
            options: .caseInsensitive
        )
        if escaped.range(of: "href=\"\(appleEULAURL)", options: .caseInsensitive) == nil {
            escaped = escaped.replacingOccurrences(
                of: "Apple Standard EULA",
                with: "<a href=\"\(appleEULAURL)\">Apple Standard EULA</a>",
                options: .caseInsensitive
            )
        }
        let paragraphs = escaped
            .components(separatedBy: "\n\n")
            .map { "<p>\($0.replacingOccurrences(of: "\n", with: "<br>"))</p>" }
            .joined()
        return "<html><head>\(style)</head><body>\(paragraphs)</body></html>"
    }

    @objc private func close() {
        dismiss(animated: true)
    }
}

private extension String {
    var nonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

private final class ITWingInsetLabel: UILabel {
    var contentInsets = UIEdgeInsets.zero

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: contentInsets))
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(
            width: size.width + contentInsets.left + contentInsets.right,
            height: size.height + contentInsets.top + contentInsets.bottom
        )
    }
}

open class ITWingPremiumView: UIView {
    private let badgeLabel = ITWingInsetLabel()
    private let badgeRow = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let detailsStack = UIStackView()
    private let planLabel = UILabel()
    private let billingLabel = UILabel()
    private let priceLabel = UILabel()
    private let expiryLabel = UILabel()
    private let messageLabel = UILabel()
    private let actionButton = UIButton(type: .system)
    private let restoreButton = UIButton(type: .system)
    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var observers: [NSObjectProtocol] = []
    private var isOpeningPlans = false

    public override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = ITWingSDK.uiColor("premium_card_background_color", defaultValue: .secondarySystemBackground)
        card.layer.cornerRadius = 20
        card.layer.borderWidth = 1
        card.layer.borderColor = ITWingSDK.uiColor("premium_card_border_color", defaultValue: .separator).cgColor
        card.clipsToBounds = true
        addSubview(card)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = false
        scrollView.showsVerticalScrollIndicator = true
        scrollView.clipsToBounds = true
        card.addSubview(scrollView)

        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        badgeLabel.font = .systemFont(ofSize: 12, weight: .bold)
        badgeLabel.textAlignment = .center
        badgeLabel.layer.cornerRadius = 10
        badgeLabel.clipsToBounds = true
        badgeLabel.isUserInteractionEnabled = false
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        badgeLabel.contentInsets = UIEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)

        badgeRow.axis = .horizontal
        badgeRow.alignment = .center
        badgeRow.distribution = .fill
        badgeRow.addArrangedSubview(badgeLabel)
        badgeRow.addArrangedSubview(UIView())

        titleLabel.font = .systemFont(ofSize: 18, weight: .bold)
        titleLabel.textColor = ITWingSDK.uiColor("premium_title_color", defaultValue: ITWingSDK.uiColor("text_color", defaultValue: .label))
        titleLabel.numberOfLines = 0
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        subtitleLabel.font = .systemFont(ofSize: 14, weight: .regular)
        subtitleLabel.textColor = ITWingSDK.uiColor("premium_text_color", defaultValue: ITWingSDK.uiColor("secondary_text_color", defaultValue: .secondaryLabel))
        subtitleLabel.numberOfLines = 0
        subtitleLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        detailsStack.axis = .vertical
        detailsStack.spacing = 5
        [planLabel, billingLabel, priceLabel, expiryLabel].forEach {
            $0.font = .systemFont(ofSize: 13, weight: .semibold)
            $0.textColor = ITWingSDK.uiColor("premium_text_color", defaultValue: ITWingSDK.uiColor("secondary_text_color", defaultValue: .secondaryLabel))
            $0.numberOfLines = 0
            $0.setContentCompressionResistancePriority(.required, for: .vertical)
            detailsStack.addArrangedSubview($0)
        }

        messageLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        messageLabel.textColor = ITWingSDK.uiColor("primary", defaultValue: .systemBlue)
        messageLabel.numberOfLines = 0
        messageLabel.isHidden = true
        messageLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        actionButton.layer.cornerRadius = 13
        actionButton.backgroundColor = ITWingSDK.uiColor("premium_button_color", defaultValue: ITWingSDK.uiColor("primary", defaultValue: .systemBlue))
        actionButton.setTitleColor(ITWingSDK.uiColor("premium_button_text_color", defaultValue: .white), for: .normal)
        actionButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        actionButton.heightAnchor.constraint(equalToConstant: 46).isActive = true
        actionButton.setContentCompressionResistancePriority(.required, for: .vertical)
        actionButton.addTarget(self, action: #selector(openPurchaseDialog), for: .touchUpInside)

        restoreButton.layer.cornerRadius = 13
        restoreButton.layer.borderWidth = 1
        restoreButton.layer.borderColor = ITWingSDK.uiColor("premium_button_color", defaultValue: ITWingSDK.uiColor("primary", defaultValue: .systemBlue)).cgColor
        restoreButton.setTitleColor(ITWingSDK.uiColor("premium_button_color", defaultValue: ITWingSDK.uiColor("primary", defaultValue: .systemBlue)), for: .normal)
        restoreButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        restoreButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        restoreButton.setContentCompressionResistancePriority(.required, for: .vertical)
        restoreButton.addTarget(self, action: #selector(restorePurchases), for: .touchUpInside)

        stack.addArrangedSubview(badgeRow)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subtitleLabel)
        stack.addArrangedSubview(detailsStack)
        stack.addArrangedSubview(messageLabel)
        stack.addArrangedSubview(actionButton)
        stack.addArrangedSubview(restoreButton)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: card.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -14),
            stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -28),
        ])
        observers = [.itwingPremiumEntitlementDidChange, .itwingAdsAvailabilityDidChange, .itwingConfigDidChange].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
            }
        }
        refresh()
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    open override var intrinsicContentSize: CGSize {
        let fittingWidth = bounds.width > 0 ? bounds.width : 320
        let contentHeight = stack.systemLayoutSizeFitting(
            CGSize(width: max(0, fittingWidth - 28), height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height + 28
        return CGSize(width: UIView.noIntrinsicMetric, height: ceil(contentHeight))
    }

    open override func sizeThatFits(_ size: CGSize) -> CGSize {
        let fittingWidth = size.width > 0 && size.width < .greatestFiniteMagnitude ? size.width : 320
        let contentHeight = stack.systemLayoutSizeFitting(
            CGSize(width: max(0, fittingWidth - 28), height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height + 28
        return CGSize(width: fittingWidth, height: ceil(contentHeight))
    }

    open override func layoutSubviews() {
        super.layoutSubviews()
        let contentHeight = stack.systemLayoutSizeFitting(
            CGSize(width: max(0, bounds.width - 28), height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height + 28
        scrollView.isScrollEnabled = contentHeight > bounds.height + 1
    }

    open override func didMoveToWindow() {
        super.didMoveToWindow()
        refresh()
        if #available(iOS 15.0, *) {
            Task {
                await ITWingSubscriptionManager.shared.sync()
                await MainActor.run { self.refresh() }
            }
        }
    }

    public func refresh() {
        applyColors()
        if let active = ITWingSubscriptionManager.shared.activeSubscription {
            badgeLabel.text = "ACTIVE"
            titleLabel.text = "Premium active"
            subtitleLabel.text = "Ads are disabled while this purchase remains active."
            detailsStack.isHidden = false
            planLabel.text = "Plan: \(active.name)"
            billingLabel.text = "Billing: \(active.productTypeDisplay) | \(active.billingDisplay)"
            priceLabel.text = "Price: \(active.displayPrice)"
            expiryLabel.text = active.expiryText
            actionButton.setTitle("Change plan", for: .normal)
            actionButton.isEnabled = !active.isOneTimePurchase
            actionButton.alpha = actionButton.isEnabled ? 1 : 0.72
            restoreButton.setTitle("Manage subscription", for: .normal)
            restoreButton.isHidden = active.isOneTimePurchase
        } else {
            badgeLabel.text = "AVAILABLE"
            titleLabel.text = "Remove ads"
            subtitleLabel.text = "Unlock premium and remove ads while your plan is active."
            detailsStack.isHidden = true
            actionButton.setTitle("View plans", for: .normal)
            actionButton.isEnabled = true
            actionButton.alpha = 1
            restoreButton.setTitle("Restore purchases", for: .normal)
            restoreButton.isHidden = false
        }
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        layoutIfNeeded()
    }

    private func applyColors() {
        let primary = ITWingSDK.uiColor("premium_button_color", defaultValue: ITWingSDK.uiColor("primary", defaultValue: .systemBlue))
        actionButton.backgroundColor = primary
        actionButton.setTitleColor(ITWingSDK.uiColor("premium_button_text_color", defaultValue: .white), for: .normal)
        restoreButton.layer.borderColor = primary.cgColor
        restoreButton.setTitleColor(primary, for: .normal)
        badgeLabel.textColor = primary
        badgeLabel.backgroundColor = .clear
        badgeLabel.layer.borderWidth = 1
        badgeLabel.layer.borderColor = primary.withAlphaComponent(0.45).cgColor
    }

    @objc private func openPurchaseDialog() {
        guard !isOpeningPlans else { return }
        guard let presenter = UIApplication.shared.itwingVisibleViewController else { return }
        if #available(iOS 15.0, *) {
            isOpeningPlans = true
            actionButton.isEnabled = false
            actionButton.alpha = 0.72
            actionButton.setTitle("Loading plans…", for: .normal)
            ITWingSubscriptionManager.shared.showPurchaseDialog(from: presenter) { [weak self] _ in
                self?.isOpeningPlans = false
                self?.refresh()
            }
        } else {
            ITWingUI.showError(from: presenter, title: "iOS update needed", message: "Purchases require iOS 15 or later.")
        }
    }

    @objc private func restorePurchases() {
        guard let presenter = UIApplication.shared.itwingVisibleViewController else { return }
        if let active = ITWingSubscriptionManager.shared.activeSubscription,
           !active.isOneTimePurchase,
           let url = URL(string: "https://apps.apple.com/account/subscriptions") {
            UIApplication.shared.open(url)
            return
        }
        if #available(iOS 15.0, *) {
            restoreButton.isEnabled = false
            restoreButton.setTitle("Checking purchases...", for: .normal)
            Task {
                let restored = await ITWingSubscriptionManager.shared.restore(from: presenter)
                await MainActor.run {
                    self.restoreButton.isEnabled = true
                    self.messageLabel.isHidden = false
                    self.messageLabel.text = restored ? "Purchase restored." : "No active purchase was found."
                    self.refresh()
                }
            }
        } else {
            ITWingUI.showError(from: presenter, title: "iOS update needed", message: "Purchases require iOS 15 or later.")
        }
    }
}

private extension ITWingActiveSubscription {
    var productTypeDisplay: String {
        isOneTimePurchase ? "One-time purchase" : "Subscription"
    }

    var isOneTimePurchase: Bool {
        productType == "inapp" || billingPeriod == "lifetime"
    }

    var billingDisplay: String {
        billingPeriod.replacingOccurrences(of: "_", with: " ").capitalized
    }

    var expiryText: String {
        if let expiryDate {
            return "Expires: \(DateFormatter.localizedString(from: expiryDate, dateStyle: .medium, timeStyle: .short))"
        }
        return isOneTimePurchase ? "Expiry: Lifetime" : "Expiry: Managed by App Store"
    }
}

@available(iOS 15.0, *)
private extension Product.SubscriptionPeriod {
    var displayLabel: String {
        let unitName: String
        switch unit {
        case .day: unitName = value == 1 ? "day" : "days"
        case .week: unitName = value == 1 ? "week" : "weeks"
        case .month: unitName = value == 1 ? "month" : "months"
        case .year: unitName = value == 1 ? "year" : "years"
        @unknown default: unitName = "period"
        }
        return value == 1 ? unitName : "\(value) \(unitName)"
    }
}
