import SwiftUI
import UIKit
import Charts
import SubscriptionCore

@main
struct SimpleSubscriptionManagerApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(model)
                .tint(SSMStyle.primary)
        }
    }
}

@MainActor
private final class AppModel: ObservableObject {
    @Published private(set) var subscriptions: [Subscription] = []
    @Published private(set) var categories: [SubscriptionCore.Category] = []
    @Published private(set) var presets: [Preset] = []
    @Published private(set) var exchangeRate: Int64 = 160
    @Published private(set) var sharingWorkspaceID: UUID?
    @Published private(set) var sharingLifecycle: SharingLifecycleState?
    @Published private(set) var sharingMembers: [SharedMember] = []
    @Published private(set) var selfMembershipID: UUID?
    @Published var errorMessage: String?

    private let store: LocalStore?

    init() {
        do {
            store = try LocalStore()
            reload()
        } catch {
            store = nil
            errorMessage = error.localizedDescription
        }
    }

    func reload() {
        guard let store else { return }
        do {
            subscriptions = try store.subscriptions()
            categories = try store.categories()
            presets = try store.presetSnapshot()?.presets ?? []
            exchangeRate = try store.exchangeRate()
            sharingWorkspaceID = try store.sharingWorkspaceID()
            sharingLifecycle = try store.sharingLifecycleState()
            sharingMembers = try store.sharingMembers()
            selfMembershipID = try store.sharingSelfMembershipID()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func add(_ subscription: Subscription) throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        try store.add(subscription)
        reload()
    }

    func delete(_ subscription: Subscription) throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        try store.deleteSubscription(id: subscription.id)
        reload()
    }

    func update(_ subscription: Subscription) throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        try store.update(subscription)
        reload()
    }

    @discardableResult
    func addCategory(name: String, color: String) throws -> SubscriptionCore.Category {
        guard let store else { throw LocalStoreError.corruptedStore }
        let category = try store.addCategory(name: name, color: color)
        reload()
        return category
    }

    func deleteCategory(_ category: SubscriptionCore.Category) throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        try store.deleteCategory(id: category.id)
        reload()
    }

    func updateCategory(_ category: SubscriptionCore.Category, name: String, color: String) throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        _ = try store.updateCategory(id: category.id, name: name, color: color)
        reload()
    }

    func updateExchangeRate(_ value: Int64) throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        try store.setExchangeRate(value)
        reload()
    }
}

private enum SSMStyle {
    static let primary = Color(red: 0, green: 122 / 255, blue: 90 / 255)
    static let ink = Color(red: 21 / 255, green: 35 / 255, blue: 31 / 255)
    static let background = Color(uiColor: .systemGroupedBackground)
}

private enum AppTab: Hashable {
    case list, summary, categories, sharing, settings
}

private struct RootTabView: View {
    @State private var selectedTab: AppTab = .list

    var body: some View {
        TabView(selection: $selectedTab) {
            SubscriptionListView()
                .tabItem { Label("一覧", systemImage: "list.bullet") }
                .tag(AppTab.list)
            SummaryView()
                .tabItem { Label("サマリー", systemImage: "chart.pie") }
                .tag(AppTab.summary)
            CategoryListView()
                .tabItem { Label("カテゴリ", systemImage: "square.grid.2x2") }
                .tag(AppTab.categories)
            SharingView()
                .tabItem { Label("共有", systemImage: "person.2") }
                .tag(AppTab.sharing)
            SettingsView()
                .tabItem { Label("設定", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
    }
}

private struct SubscriptionListView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingNewSubscription = false
    @State private var subscriptionToEdit: Subscription?
    @State private var subscriptionToDelete: Subscription?
    @State private var searchText = ""
    @State private var showInactive = false
    @State private var filterByCategory = false
    @State private var selectedCategoryIDs: Set<UUID> = []
    @State private var includeUncategorized = false

    var body: some View {
        NavigationStack {
            Group {
                if model.subscriptions.isEmpty {
                    ContentUnavailableView {
                        Label("登録はありません", systemImage: "rectangle.stack")
                    } description: {
                        Text("サブスクリプションを追加すると、ここに一覧が表示されます。")
                    } actions: {
                        Button("サブスクリプションを追加") { showingNewSubscription = true }
                            .buttonStyle(.borderedProminent)
                    }
                } else if visibleSubscriptions.isEmpty {
                    ContentUnavailableView("該当する登録はありません", systemImage: "magnifyingglass", description: Text("検索語や絞り込み条件を変更してください。"))
                } else {
                    List {
                        ForEach(visibleSubscriptions) { subscription in
                            Button {
                                subscriptionToEdit = subscription
                            } label: {
                                SubscriptionRow(subscription: subscription)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("登録内容を編集します")
                                .swipeActions(edge: .trailing) {
                                    Button("削除", systemImage: "trash", role: .destructive) {
                                        subscriptionToDelete = subscription
                                    }
                                }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("一覧")
            .searchable(text: $searchText, prompt: "サービス名")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Toggle("無効も表示", isOn: $showInactive)
                        Divider()
                        Button("カテゴリ絞り込みを解除") {
                            filterByCategory = false
                            selectedCategoryIDs = []
                            includeUncategorized = false
                        }
                        Toggle("カテゴリなし", isOn: categoryToggle(for: nil))
                        ForEach(model.categories) { category in
                            Toggle(category.name, isOn: categoryToggle(for: category.id))
                        }
                    } label: {
                        Label("絞り込み", systemImage: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("一覧を絞り込む")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewSubscription = true
                    } label: {
                        Label("追加", systemImage: "plus")
                    }
                    .accessibilityHint("サブスクリプションを登録します")
                    .disabled(model.subscriptions.count >= 1_000)
                }
            }
            .sheet(isPresented: $showingNewSubscription) { NewSubscriptionSheet() }
            .sheet(item: $subscriptionToEdit) { NewSubscriptionSheet(existing: $0) }
            .confirmationDialog(
                "「\(subscriptionToDelete?.name ?? "")」を削除しますか？",
                isPresented: Binding(
                    get: { subscriptionToDelete != nil },
                    set: { if !$0 { subscriptionToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("削除", role: .destructive) { deleteSelectedSubscription() }
                Button("キャンセル", role: .cancel) { subscriptionToDelete = nil }
            } message: {
                Text("削除した登録は元に戻せません。")
            }
            .alert("エラー", isPresented: errorPresented) {
                Button("閉じる", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
            .onAppear { model.reload() }
        }
    }

    private var errorPresented: Binding<Bool> {
        Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
    }

    private var visibleSubscriptions: [Subscription] {
        model.subscriptions.filter { item in
            let matchesSearch = searchText.isEmpty || item.name.localizedCaseInsensitiveContains(searchText)
            let matchesStatus = showInactive || item.status == .active
            let matchesCategory: Bool
            if !filterByCategory {
                matchesCategory = true
            } else if let categoryID = item.categoryID {
                matchesCategory = selectedCategoryIDs.contains(categoryID)
            } else {
                matchesCategory = includeUncategorized
            }
            return matchesSearch && matchesStatus && matchesCategory
        }
    }

    private func categoryToggle(for id: UUID?) -> Binding<Bool> {
        Binding(
            get: { id.map(selectedCategoryIDs.contains) ?? includeUncategorized },
            set: { selected in
                filterByCategory = true
                if let id {
                    if selected { selectedCategoryIDs.insert(id) }
                    else { selectedCategoryIDs.remove(id) }
                } else {
                    includeUncategorized = selected
                }
            }
        )
    }

    private func deleteSelectedSubscription() {
        guard let subscriptionToDelete else { return }
        do { try model.delete(subscriptionToDelete) }
        catch { model.errorMessage = error.localizedDescription }
        self.subscriptionToDelete = nil
    }
}

private struct SubscriptionRow: View {
    @EnvironmentObject private var model: AppModel
    let subscription: Subscription

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color(hex: categoryColor))
                .frame(width: 5)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(subscription.name)
                    .font(.headline)
                    .foregroundStyle(SSMStyle.ink)
                HStack(spacing: 6) {
                    Text(subscription.cycle == .monthly ? "月額" : "年額")
                    if let categoryName { Text(categoryName) }
                    if subscription.status == .inactive {
                        Text("無効")
                            .fontWeight(.semibold)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(displayAmount)
                .font(.headline.monospacedDigit())
                .foregroundStyle(SSMStyle.ink)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private var category: SubscriptionCore.Category? {
        guard let id = subscription.categoryID else { return nil }
        return model.categories.first { $0.id == id }
    }

    private var categoryName: String? { category?.name }
    private var categoryColor: String { category?.color ?? "#78909C" }

    private var displayAmount: String {
        do {
            let yen = subscription.cycle == .monthly
                ? try subscription.monthlyYen(exchangeRate: model.exchangeRate)
                : try subscription.annualYen(exchangeRate: model.exchangeRate)
            return "\(yen.formatted(.number.grouping(.automatic)))円"
        } catch {
            return "—"
        }
    }
}

private struct NewSubscriptionSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var amount = ""
    @State private var cycle: BillingCycle = .monthly
    @State private var currency: Currency = .jpy
    @State private var categoryID: UUID?
    @State private var isActive = true
    @State private var errorMessage: String?
    @State private var showingNewCategory = false
    @State private var showingPresetPicker = false
    private let existing: Subscription?

    init(existing: Subscription? = nil) {
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _amount = State(initialValue: existing?.amount.inputString ?? "")
        _cycle = State(initialValue: existing?.cycle ?? .monthly)
        _currency = State(initialValue: existing?.amount.currency ?? .jpy)
        _categoryID = State(initialValue: existing?.categoryID)
        _isActive = State(initialValue: existing?.status != .inactive)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("サブスクリプション") {
                    if existing == nil {
                        Button {
                            showingPresetPicker = true
                        } label: {
                            Label("プリセットから選択", systemImage: "square.grid.2x2")
                        }
                    }
                    TextField("サービス名", text: $name)
                        .textInputAutocapitalization(.never)
                    Picker("通貨", selection: $currency) {
                        Text("日本円（JPY）").tag(Currency.jpy)
                        Text("米ドル（USD）").tag(Currency.usd)
                    }
                    Picker("支払周期", selection: $cycle) {
                        Text("月額").tag(BillingCycle.monthly)
                        Text("年額").tag(BillingCycle.annual)
                    }
                    HStack {
                        Text(currency == .jpy ? "金額（円）" : "金額（USD）")
                        Spacer()
                        TextField(currency == .jpy ? "0" : "0.00", text: $amount)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(currency == .jpy ? .numberPad : .decimalPad)
                    }
                    Picker("カテゴリ", selection: $categoryID) {
                        Text("カテゴリなし").tag(UUID?.none)
                        ForEach(model.categories) { category in
                            Text(category.name).tag(Optional(category.id))
                        }
                    }
                    Button("新しいカテゴリを作成") { showingNewCategory = true }
                    Toggle("有効", isOn: $isActive)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            .navigationTitle(existing == nil ? "サブスクを追加" : "登録内容を編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save)
                        .disabled(!canSave)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .sheet(isPresented: $showingNewCategory) {
            NewCategorySheet { category in categoryID = category.id }
        }
        .sheet(isPresented: $showingPresetPicker) {
            PresetPickerSheet(presets: model.presets, categories: model.categories) { selection in
                name = selection.name
                amount = selection.amount.inputString
                cycle = selection.cycle
                currency = selection.amount.currency
                categoryID = model.categories.first(where: { $0.name == selection.categoryName })?.id
            }
        }
    }

    private var canSave: Bool {
        guard let validName = try? ValidatedName(name).value,
              let validAmount = try? SubscriptionAmount.parse(amount, currency: currency),
              categoryID == nil || model.categories.contains(where: { $0.id == categoryID }) else { return false }
        guard let existing else { return true }
        return existing.name != validName || existing.cycle != cycle || existing.amount != validAmount
            || existing.categoryID != categoryID || existing.status != (isActive ? .active : .inactive)
    }

    private func save() {
        do {
            let validatedName = try ValidatedName(name).value
            let validatedAmount = try SubscriptionAmount.parse(amount, currency: currency)
            let subscription = Subscription(
                name: validatedName,
                cycle: cycle,
                amount: validatedAmount,
                categoryID: categoryID,
                status: isActive ? .active : .inactive
            )
            if existing == nil { try model.add(subscription) }
            else if let existing {
                try model.update(Subscription(id: existing.id, name: subscription.name, cycle: subscription.cycle, amount: subscription.amount, categoryID: subscription.categoryID, status: subscription.status))
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct PresetPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let presets: [Preset]
    let categories: [SubscriptionCore.Category]
    let onSelect: (PresetSelection) -> Void

    @State private var searchText = ""
    @State private var selectedCategory = "すべて"
    @State private var pendingCycleChoice: Preset?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if presets.isEmpty {
                    ContentUnavailableView(
                        "プリセットはありません",
                        systemImage: "square.grid.2x2",
                        description: Text("プリセットを取得すると、サービス名やプラン名から選べます。")
                    )
                } else if filteredPresets.isEmpty {
                    ContentUnavailableView("該当するプリセットはありません", systemImage: "magnifyingglass", description: Text("検索語やカテゴリを変更してください。"))
                } else {
                    List {
                        Section {
                            Picker("カテゴリ", selection: $selectedCategory) {
                                Text("すべて").tag("すべて")
                                ForEach(categoryNames, id: \.self) { name in Text(name).tag(name) }
                            }
                        }
                        Section("プリセット") {
                            ForEach(filteredPresets) { preset in
                                Button { choose(preset) } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(preset.serviceName)
                                            .font(.headline)
                                            .foregroundStyle(SSMStyle.ink)
                                        if !preset.planName.isEmpty {
                                            Text(preset.planName)
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                        HStack {
                                            Text(preset.category)
                                            Spacer()
                                            Text(priceDescription(preset))
                                                .font(.caption.monospacedDigit())
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint(preset.requiresBillingCycleChoice ? "支払周期を選択します" : "プリセットの内容を登録フォームへ反映します")
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("プリセットを選択")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "サービス・プラン・カテゴリ")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } }
            }
            .confirmationDialog(
                "支払周期を選択",
                isPresented: Binding(get: { pendingCycleChoice != nil }, set: { if !$0 { pendingCycleChoice = nil } }),
                titleVisibility: .visible
            ) {
                if let preset = pendingCycleChoice {
                    if preset.monthlyPrice != nil { Button("月額") { apply(preset, cycle: .monthly) } }
                    if preset.annualPrice != nil { Button("年額") { apply(preset, cycle: .annual) } }
                }
                Button("キャンセル", role: .cancel) { pendingCycleChoice = nil }
            }
            .alert("プリセット", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("閉じる", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var categoryNames: [String] { Array(Set(presets.map(\.category))).sorted() }

    private var filteredPresets: [Preset] {
        presets.filter { preset in
            let matchesCategory = selectedCategory == "すべて" || preset.category == selectedCategory
            let matchesSearch = searchText.isEmpty || [preset.serviceName, preset.planName, preset.category]
                .contains(where: { $0.localizedCaseInsensitiveContains(searchText) })
            return matchesCategory && matchesSearch
        }
    }

    private func priceDescription(_ preset: Preset) -> String {
        [
            preset.monthlyPrice.map { "月額 \($0.inputString) \($0.currency == .jpy ? "円" : "USD")" },
            preset.annualPrice.map { "年額 \($0.inputString) \($0.currency == .jpy ? "円" : "USD")" }
        ].compactMap { $0 }.joined(separator: "・")
    }

    private func choose(_ preset: Preset) {
        if preset.requiresBillingCycleChoice { pendingCycleChoice = preset }
        else { apply(preset, cycle: nil) }
    }

    private func apply(_ preset: Preset, cycle: BillingCycle?) {
        do {
            onSelect(try preset.selection(for: cycle))
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
        pendingCycleChoice = nil
    }
}

private struct SummaryView: View {
    @EnvironmentObject private var model: AppModel
    @State private var period: SummaryPeriod = .monthly

    var body: some View {
        NavigationStack {
            Group {
                if let snapshot {
                    List {
                        Section {
                            Picker("集計期間", selection: $period) {
                                ForEach(SummaryPeriod.allCases, id: \.self) { value in
                                    Text(value.title).tag(value)
                                }
                            }
                            .pickerStyle(.segmented)
                            .accessibilityLabel("集計期間")

                            LabeledContent("有効なサブスクリプション", value: "\(model.subscriptions.filter { $0.status == .active }.count)件")
                            LabeledContent("\(period.title)の合計", value: displayAmount(snapshot))
                            if snapshot.exceedsDisplayLimit {
                                Text("合計が表示上限を超えています")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !snapshot.chartCategories.isEmpty {
                                Chart(snapshot.chartCategories) { row in
                                    SectorMark(
                                        angle: .value("金額", NSDecimalNumber(decimal: row.amountYen).doubleValue),
                                        innerRadius: .ratio(0.48),
                                        angularInset: 2
                                    )
                                    .foregroundStyle(by: .value("カテゴリ", row.name))
                                    .accessibilityLabel(row.name)
                                    .accessibilityValue("\(row.amountYen.formatted(.number.grouping(.automatic)))円")
                                }
                                .chartForegroundStyleScale(
                                    domain: snapshot.chartCategories.map(\.name),
                                    range: snapshot.chartCategories.map(chartColor)
                                )
                                .frame(height: 230)
                                .accessibilityLabel("カテゴリ別の費用")
                            } else {
                                ContentUnavailableView("集計対象はありません", systemImage: "chart.pie")
                                    .frame(maxWidth: .infinity, minHeight: 180)
                            }
                        }

                        if !snapshot.categories.isEmpty {
                            Section("カテゴリ別") {
                                ForEach(snapshot.categories) { row in
                                    NavigationLink(value: row) {
                                        HStack(spacing: 10) {
                                            Circle()
                                                .fill(categoryColor(row))
                                                .frame(width: 14, height: 14)
                                                .accessibilityHidden(true)
                                            Text(row.name)
                                            Spacer()
                                            Text("\(row.amountYen.formatted(.number.grouping(.automatic)))円")
                                                .font(.subheadline.monospacedDigit())
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .navigationDestination(for: SummaryCategory.self) { row in
                        SummaryCategoryDetailView(row: row, period: period)
                    }
                } else {
                    ContentUnavailableView("集計を計算できません", systemImage: "exclamationmark.triangle", description: Text("保存データを確認して再試行してください。"))
                }
            }
            .navigationTitle("サマリー")
            .onAppear { model.reload() }
        }
    }

    private var snapshot: SummarySnapshot? {
        try? SummaryCalculator.calculate(
            subscriptions: model.subscriptions,
            categories: model.categories,
            period: period,
            exchangeRate: model.exchangeRate
        )
    }

    private func displayAmount(_ snapshot: SummarySnapshot) -> String {
        let value = snapshot.displayTotalYen.formatted(.number.grouping(.automatic))
        return snapshot.exceedsDisplayLimit ? "\(value)円以上" : "\(value)円"
    }

    private func chartColor(_ row: SummaryCategory) -> Color {
        guard let categoryID = row.categoryID,
              let category = model.categories.first(where: { $0.id == categoryID }) else {
            return Color(hex: "#78909C")
        }
        return Color(hex: category.color)
    }

    private func categoryColor(_ row: SummaryCategory) -> Color {
        guard let categoryID = row.categoryID,
              let category = model.categories.first(where: { $0.id == categoryID }) else {
            return Color(hex: "#78909C")
        }
        return Color(hex: category.color)
    }
}

private struct SummaryCategoryDetailView: View {
    @EnvironmentObject private var model: AppModel
    let row: SummaryCategory
    let period: SummaryPeriod

    var body: some View {
        List {
            Section("\(period.title)の合計") {
                LabeledContent("合計", value: "\(row.amountYen.formatted(.number.grouping(.automatic)))円")
            }
            Section("サブスクリプション") {
                ForEach(items) { item in
                    LabeledContent(item.name, value: amount(for: item))
                }
            }
        }
        .navigationTitle(row.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var items: [Subscription] {
        model.subscriptions
            .filter { row.subscriptionIDs.contains($0.id) && $0.status == .active }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func amount(for item: Subscription) -> String {
        do {
            let yen = period == .monthly
                ? try item.monthlyYen(exchangeRate: model.exchangeRate)
                : try item.annualYen(exchangeRate: model.exchangeRate)
            return "\(yen.formatted(.number.grouping(.automatic)))円"
        } catch {
            return "—"
        }
    }
}

private struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var rate = "160"
    @State private var confirmationMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("為替設定") {
                    HStack {
                        Text("1 USDあたり")
                        Spacer()
                        TextField("円", text: $rate)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 110)
                        Text("円")
                    }
                    Button("保存") { saveRate() }
                        .disabled(rate == String(model.exchangeRate))
                }
                Section {
                    if let termsURL { Link("利用規約", destination: termsURL) }
                    if let privacyURL { Link("プライバシーポリシー", destination: privacyURL) }
                }
            }
            .navigationTitle("設定")
            .onAppear {
                model.reload()
                rate = String(model.exchangeRate)
            }
            .alert("設定", isPresented: Binding(get: { confirmationMessage != nil }, set: { if !$0 { confirmationMessage = nil } })) {
                Button("閉じる", role: .cancel) { confirmationMessage = nil }
            } message: {
                Text(confirmationMessage ?? "")
            }
        }
    }

    private var termsURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "TERMS_URL") as? String).flatMap { URL(string: $0) }
    }

    private var privacyURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "PRIVACY_URL") as? String).flatMap { URL(string: $0) }
    }

    private func saveRate() {
        guard let value = Int64(rate), value > 0 else {
            confirmationMessage = "為替レートは1以上の整数を入力してください。"
            return
        }
        do {
            try model.updateExchangeRate(value)
            rate = String(model.exchangeRate)
            confirmationMessage = "保存しました。"
        } catch {
            confirmationMessage = error.localizedDescription
        }
    }
}

private struct CategoryListView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingAdd = false
    @State private var categoryToDelete: SubscriptionCore.Category?
    @State private var categoryToEdit: SubscriptionCore.Category?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.categories) { category in
                    Button {
                        categoryToEdit = category
                    } label: {
                        HStack(spacing: 12) {
                            Circle().fill(Color(hex: category.color)).frame(width: 18, height: 18)
                            Text(category.name)
                        }
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button("削除", systemImage: "trash", role: .destructive) { categoryToDelete = category }
                    }
                }
            }
            .navigationTitle("カテゴリ")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingAdd = true } label: { Label("追加", systemImage: "plus") }
                        .disabled(model.categories.count >= 100)
                }
            }
            .sheet(isPresented: $showingAdd) { NewCategorySheet() }
            .sheet(item: $categoryToEdit) { NewCategorySheet(existing: $0) }
            .confirmationDialog(
                "「\(categoryToDelete?.name ?? "")」を削除しますか？",
                isPresented: Binding(get: { categoryToDelete != nil }, set: { if !$0 { categoryToDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("削除", role: .destructive) { deleteSelectedCategory() }
                Button("キャンセル", role: .cancel) { categoryToDelete = nil }
            } message: {
                Text("このカテゴリを使っている登録はカテゴリなしになります。")
            }
            .alert("エラー", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
                Button("閉じる", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
            .onAppear { model.reload() }
        }
    }

    private func deleteSelectedCategory() {
        guard let categoryToDelete else { return }
        do { try model.deleteCategory(categoryToDelete) }
        catch { model.errorMessage = error.localizedDescription }
        self.categoryToDelete = nil
    }
}

private struct NewCategorySheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var color = SubscriptionCore.Category.colors[0]
    @State private var errorMessage: String?
    private let existing: SubscriptionCore.Category?
    private let onCreated: ((SubscriptionCore.Category) -> Void)?

    init(existing: SubscriptionCore.Category? = nil, onCreated: ((SubscriptionCore.Category) -> Void)? = nil) {
        self.existing = existing
        self.onCreated = onCreated
        _name = State(initialValue: existing?.name ?? "")
        _color = State(initialValue: existing?.color ?? SubscriptionCore.Category.colors[0])
    }

    private let columns = [GridItem(.adaptive(minimum: 38))]

    var body: some View {
        NavigationStack {
            Form {
                TextField("カテゴリ名", text: $name)
                Section("色") {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(SubscriptionCore.Category.colors, id: \.self) { choice in
                            CategoryColorButton(color: choice, isSelected: color == choice) { color = choice }
                        }
                    }
                    .padding(.vertical, 8)
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            }
            .navigationTitle(existing == nil ? "カテゴリを追加" : "カテゴリを編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save).disabled(name.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() {
        do {
            if let existing { try model.updateCategory(existing, name: name, color: color) }
            else {
                let category = try model.addCategory(name: name, color: color)
                onCreated?(category)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct CategoryColorButton: View {
    let color: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(Color(hex: color))
                .frame(width: 30, height: 30)
                .overlay(selectionOutline)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(color)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var selectionOutline: some View {
        Circle()
            .strokeBorder(isSelected ? Color.primary : Color.clear, lineWidth: 2)
            .padding(-4)
    }
}

private struct SharingView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingStartConfirmation = false
    @State private var showingUnavailableAlert = false
    @State private var showingLeaveConfirmation = false
    @State private var showingDeleteConfirmation = false
    @State private var unavailableMessage = ""

    var body: some View {
        NavigationStack {
            List {
                if model.sharingWorkspaceID == nil {
                    localOnlySection
                } else {
                    sharedWorkspaceSection
                }
            }
            .navigationTitle("共有")
            .onAppear { model.reload() }
            .sheet(isPresented: $showingStartConfirmation) {
                SharingStartConfirmationSheet {
                    showingStartConfirmation = false
                    showSetupUnavailable()
                }
            }
            .confirmationDialog("共有を解除しますか？", isPresented: $showingLeaveConfirmation, titleVisibility: .visible) {
                Button("共有を解除", role: .destructive) { showSetupUnavailable() }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("共有データがこの端末から削除され、初期カテゴリに戻ります。サーバーの解除が確認されるまで端末データは保持されます。")
            }
            .confirmationDialog("すべての共有を削除しますか？", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
                Button("削除", role: .destructive) { showSetupUnavailable() }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("共有データと招待を削除します。登録内容とカテゴリは端末のローカルデータとして保持されます。")
            }
            .alert("共有", isPresented: $showingUnavailableAlert) {
                Button("閉じる", role: .cancel) {}
            } message: {
                Text(unavailableMessage)
            }
        }
    }

    private var localOnlySection: some View {
        Section {
            Label("この端末だけで管理", systemImage: "iphone")
                .font(.headline)
                .foregroundStyle(SSMStyle.primary)
            Text("サブスクリプションとカテゴリはこの端末に保存されています。共有を始めると、登録内容とカテゴリをサーバーへ送信し、参加者全員が変更できるようになります。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("共有を開始") { showingStartConfirmation = true }
                .buttonStyle(.borderedProminent)
                .tint(SSMStyle.primary)
                .padding(.top, 4)
        }
    }

    private var sharedWorkspaceSection: some View {
        Group {
            Section {
                Text("\(model.sharingMembers.count)人のユーザー")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(SSMStyle.primary)
                    .accessibilityAddTraits(.isHeader)
                ForEach(orderedMembers) { member in memberRow(member) }
            }
            if model.sharingLifecycle == .sharedOwner {
                Section {
                    Button("新規招待", systemImage: "person.badge.plus") { showSetupUnavailable() }
                    Button("すべての共有を削除", systemImage: "trash", role: .destructive) { showingDeleteConfirmation = true }
                }
            } else {
                Section {
                    Button("共有を解除", systemImage: "person.crop.circle.badge.xmark", role: .destructive) { showingLeaveConfirmation = true }
                }
            }
        }
    }

    private var orderedMembers: [SharedMember] {
        model.sharingMembers.sorted {
            if $0.role != $1.role { return $0.role == .owner }
            return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
        }
    }

    private func memberRow(_ member: SharedMember) -> some View {
        HStack(spacing: 12) {
            Text(String(member.label.prefix(1)))
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(memberColor(for: member), in: Circle())
                .accessibilityHidden(true)
            Text(member.label + (member.id == model.selfMembershipID ? "（あなた）" : ""))
                .font(.body)
            Spacer(minLength: 8)
            Text(member.role == .owner ? "オーナー" : "メンバー")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(member.role == .owner ? Color(hex: "#FFF9C4") : Color(uiColor: .tertiarySystemGroupedBackground), in: Capsule())
                .overlay(Capsule().strokeBorder(member.role == .owner ? Color(hex: "#FFCA28") : Color.clear, lineWidth: 1))
        }
        .accessibilityElement(children: .combine)
    }

    private func memberColor(for member: SharedMember) -> Color {
        let colors = [Color(hex: "#007A5A"), Color(hex: "#3D6370"), Color(hex: "#7E57C2")]
        return colors[orderedMembers.firstIndex(where: { $0.id == member.id }) ?? 0]
    }

    private func showSetupUnavailable() {
        unavailableMessage = "共有機能を利用するためのFirebase匿名認証設定がまだ登録されていません。端末のデータは変更していません。"
        showingUnavailableAlert = true
    }
}

private struct SharingStartConfirmationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var agreed = false
    let onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("共有される内容") {
                    Text("この端末のサブスクリプションとカテゴリをサーバーへ送信します。")
                    Text("参加者全員が登録内容とカテゴリを追加・変更・削除できます。")
                }
                Section("アカウントについて") {
                    Text("匿名認証を使います。アプリの再インストールなどで匿名UIDを失うと、共有の管理権限を回復できない場合があります。")
                    if let terms = Bundle.main.object(forInfoDictionaryKey: "TERMS_URL") as? String, let url = URL(string: terms) {
                        Link("利用規約", destination: url)
                    }
                    if let privacy = Bundle.main.object(forInfoDictionaryKey: "PRIVACY_URL") as? String, let url = URL(string: privacy) {
                        Link("プライバシーポリシー", destination: url)
                    }
                }
                Section {
                    Toggle("内容を確認し、共有に同意します", isOn: $agreed)
                    Button("同意して共有を開始", action: onConfirm)
                        .buttonStyle(.borderedProminent)
                        .tint(SSMStyle.primary)
                        .disabled(!agreed)
                }
            }
            .navigationTitle("共有を始める")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
            }
        }
        .presentationDetents([.large])
    }
}

private struct PlaceholderView: View {
    let title: String
    let symbol: String

    var body: some View {
        NavigationStack {
            ContentUnavailableView(title, systemImage: symbol, description: Text("この画面は順次実装します。"))
                .navigationTitle(title)
        }
    }
}

private extension Color {
    init(hex: String) {
        let digits = hex.dropFirst()
        let value = UInt64(digits, radix: 16) ?? 0x78909C
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
