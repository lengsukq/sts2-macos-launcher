import STS2LauncherCore
import SwiftUI

struct SaveUnlockView: View {
    @Bindable var state: AppState
    @State private var accountID: String?
    @State private var bucket: SaveBucket = .vanilla
    @State private var profile = 1
    @State private var items = Set(SaveUnlockItem.allCases.filter { $0 != .achievements })
    @State private var pending: PendingRequest?

    private struct PendingRequest {
        let account: SaveAccountSlot
        let bucket: SaveBucket
        let profile: Int
        let items: Set<SaveUnlockItem>
    }

    private var account: SaveAccountSlot? {
        if let accountID { return state.saveSlots.first { $0.id == accountID } }
        return state.saveSlots.first
    }
    private var slots: [Int] {
        guard let account else { return [] }
        let summary = bucket == .vanilla ? account.vanilla : account.modded
        return (1...3).filter { summary.profileSlotsPresent.contains("profile\($0)") }
    }
    private var supported: Bool {
        state.selectedPayload.map(CompatibilityTarget.current.matches) ?? false
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("存档解锁工具", systemImage: "lock.open.fill").font(.headline)
                    Spacer()
                    Text(supported ? "v0.113.1" : "需要 v0.113.1")
                        .font(.caption).foregroundStyle(supported ? Color.secondary : Color.orange)
                }
                Text("使用原版存档接口生成解锁结果。只修改选中的进度文件，自动备份，保留当前冒险和历史记录。")
                    .font(.caption).foregroundStyle(.secondary)
                if !state.saveSlots.isEmpty {
                    Picker("目标账号", selection: Binding(
                        get: { account?.id ?? "" },
                        set: { accountID = $0; adjustProfile() }
                    )) {
                        ForEach(state.saveSlots) { slot in Text(slot.id).tag(slot.id) }
                    }
                    Picker("存档类型", selection: $bucket) {
                        Text("普通存档").tag(SaveBucket.vanilla)
                        Text("Mod 存档").tag(SaveBucket.modded)
                    }.pickerStyle(.segmented)
                        .onChange(of: bucket) { _, _ in adjustProfile() }
                    Picker("目标槽位", selection: $profile) {
                        ForEach(1...3, id: \.self) { number in
                            Text("存档 \(number)\(slots.contains(number) ? "" : "（未生成）")").tag(number)
                        }
                    }
                    Divider()
                    HStack {
                        Text("解锁项目").font(.subheadline.weight(.medium))
                        Spacer()
                        Button("全选") { items = Set(SaveUnlockItem.allCases) }
                        Button("取消全选") { items.removeAll() }
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 185), alignment: .leading)], alignment: .leading, spacing: 9) {
                        ForEach(SaveUnlockItem.allCases) { item in
                            Toggle(item.title, isOn: Binding(
                                get: { items.contains(item) },
                                set: { value in
                                    if value { items.insert(item) } else { items.remove(item) }
                                }
                            )).toggleStyle(.checkbox)
                        }
                    }
                    Text("卡牌、遗物等单项仅补全图鉴；实际内容池的解锁由纪元控制。全部纪元包含角色解锁。敌人图鉴会为未遇见的敌人补充一条遭遇胜利记录。本地成就不调用 Steam 成就接口。")
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    HStack {
                        Label("自动安全快照", systemImage: "checkmark.shield.fill")
                            .foregroundStyle(.secondary).font(.caption)
                        Spacer()
                        Button(items.count == SaveUnlockItem.allCases.count ? "一键全部解锁" : "解锁选中项目") {
                            if let account {
                                pending = PendingRequest(account: account, bucket: bucket, profile: profile, items: items)
                            }
                        }.buttonStyle(.borderedProminent)
                            .disabled(!supported || !state.canLaunchGame || !slots.contains(profile) || items.isEmpty)
                    }
                    Text("确认后启动游戏生成候选进度；请在主菜单正常退出，不要开始或继续冒险。退出后仅当原进度未变化才应用。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("请先运行游戏生成一个存档。").foregroundStyle(.secondary)
                }
            }.padding(6)
            .disabled(state.isGameRunning || state.isStaging)
        }
        .onAppear { adjustProfile() }
        .onChange(of: state.saveSlots) { _, _ in
            if account == nil { accountID = state.saveSlots.first?.id }
            adjustProfile()
        }
        .confirmationDialog("确认解锁此存档？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { request in
            Button("备份并解锁") {
                state.unlockSave(account: request.account, bucket: request.bucket, profile: request.profile, items: request.items)
                pending = nil
            }
            Button("取消", role: .cancel) { pending = nil }
        } message: { request in
            Text("\(request.account.id) · \(request.bucket.displayName) · 存档 \(request.profile)\n\(request.items.sorted { $0.rawValue < $1.rawValue }.map(\.title).joined(separator: "、"))\n先自动备份，再生成候选结果；不会主动删除当前冒险。")
        }
    }

    private func adjustProfile() {
        if !slots.contains(profile), let first = slots.first { profile = first }
    }
}
