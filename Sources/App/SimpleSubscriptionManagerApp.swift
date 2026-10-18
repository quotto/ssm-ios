import SwiftUI
import UIKit
import SubscriptionCore

@main
struct SimpleSubscriptionManagerApp: App {
    var body: some Scene {
        WindowGroup {
            RootTabView()
                .tint(SSMStyle.primary)
        }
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
            PlaceholderView(title: "サマリー", symbol: "chart.pie")
                .tabItem { Label("サマリー", systemImage: "chart.pie") }
                .tag(AppTab.summary)
            PlaceholderView(title: "カテゴリ", symbol: "square.grid.2x2")
                .tabItem { Label("カテゴリ", systemImage: "square.grid.2x2") }
                .tag(AppTab.categories)
            PlaceholderView(title: "共有", symbol: "person.2")
                .tabItem { Label("共有", systemImage: "person.2") }
                .tag(AppTab.sharing)
            PlaceholderView(title: "設定", symbol: "gearshape")
                .tabItem { Label("設定", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
    }
}

private struct SubscriptionListView: View {
    @State private var showingNewSubscription = false

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("登録はありません", systemImage: "rectangle.stack")
            } description: {
                Text("サブスクリプションを追加すると、ここに一覧が表示されます。")
            } actions: {
                Button("サブスクリプションを追加") {
                    showingNewSubscription = true
                }
                .buttonStyle(.borderedProminent)
            }
            .navigationTitle("一覧")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewSubscription = true
                    } label: {
                        Label("追加", systemImage: "plus")
                    }
                    .accessibilityHint("サブスクリプションを登録します")
                }
            }
            .sheet(isPresented: $showingNewSubscription) {
                NewSubscriptionSheet()
            }
        }
    }
}

private struct NewSubscriptionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var amount = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("サブスクリプション") {
                    TextField("サービス名", text: $name)
                        .textInputAutocapitalization(.never)
                    TextField("金額（円）", text: $amount)
                        .keyboardType(.numberPad)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            .navigationTitle("新規登録")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { validate() }
                        .disabled(name.isEmpty || amount.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func validate() {
        do {
            _ = try ValidatedName(name)
            _ = try SubscriptionAmount.parse(amount, currency: .jpy)
            // Persistence and full form behavior are introduced in the next implementation slice.
            errorMessage = "登録処理を準備しています。"
        } catch {
            errorMessage = error.localizedDescription
        }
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
