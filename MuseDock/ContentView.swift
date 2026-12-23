//
//  ContentView.swift
//  MuseDock
//

import SwiftUI
import UIKit

struct SlotInfo: Identifiable, Equatable {
    let id: Int
    var name: String
    var note: String
}

struct SlotEdit: Identifiable {
    let id: Int
    var name: String
    var note: String
}

final class DockStore: ObservableObject {
    static let slotCount = 10

    @Published var slots: [SlotInfo]

    init() {
        let defaults = UserDefaults.standard
        var list: [SlotInfo] = []
        for index in 1...Self.slotCount {
            let name = defaults.string(forKey: "musedock.name.\(index)") ?? "Muse 账号 \(index)"
            let note = defaults.string(forKey: "musedock.note.\(index)") ?? ""
            list.append(SlotInfo(id: index, name: name, note: note))
        }
        slots = list
    }

    func save(_ slot: SlotInfo) {
        guard let position = slots.firstIndex(where: { $0.id == slot.id }) else { return }
        slots[position] = slot
        UserDefaults.standard.set(slot.name, forKey: "musedock.name.\(slot.id)")
        UserDefaults.standard.set(slot.note, forKey: "musedock.note.\(slot.id)")
    }

    func defaultName(for id: Int) -> String {
        return "Muse 账号 \(id)"
    }
}

struct ContentView: View {
    @StateObject private var store = DockStore()
    @State private var editing: SlotEdit?
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var showingAlert = false

    private let palette: [Color] = [
        Color(red: 0.42, green: 0.36, blue: 1.00),
        Color(red: 0.98, green: 0.42, blue: 0.52),
        Color(red: 0.11, green: 0.72, blue: 0.64),
        Color(red: 0.97, green: 0.60, blue: 0.20),
        Color(red: 0.26, green: 0.56, blue: 0.98),
        Color(red: 0.78, green: 0.35, blue: 0.95),
        Color(red: 0.22, green: 0.78, blue: 0.42),
        Color(red: 0.93, green: 0.34, blue: 0.34),
        Color(red: 0.24, green: 0.68, blue: 0.87),
        Color(red: 0.85, green: 0.56, blue: 0.20)
    ]

    private var background: LinearGradient {
        LinearGradient(
            gradient: Gradient(colors: [
                Color(red: 0.06, green: 0.07, blue: 0.13),
                Color(red: 0.09, green: 0.10, blue: 0.18),
                Color(red: 0.05, green: 0.06, blue: 0.10)
            ]),
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var body: some View {
        ZStack {
            background.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    ForEach(store.slots) { slot in
                        slotCard(slot)
                    }
                    guideCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
        }
        .sheet(item: $editing) { item in
            EditSlotView(slot: item, onSave: { saved in
                store.save(SlotInfo(id: saved.id, name: saved.name, note: saved.note))
                editing = nil
            })
        }
        .alert(isPresented: $showingAlert) {
            Alert(title: Text(alertTitle), message: Text(alertMessage), dismissButton: .default(Text("知道了")))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Muse 多账号")
                .font(.system(size: 28, weight: .heavy))
                .foregroundColor(.white)
            Text("iOS 14+ · 每个账号独立 Gecko 容器 · 互不串号")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Color.white.opacity(0.58))
        }
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private func slotCard(_ slot: SlotInfo) -> some View {
        let color = palette[(slot.id - 1) % palette.count]
        return HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(color)
                    .frame(width: 46, height: 46)
                Text("\(slot.id)")
                    .font(.system(size: 20, weight: .heavy))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(slot.name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)

                Text(slot.note.isEmpty ? "独立登录态 · 点「打开」进入" : slot.note)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.52))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button(action: {
                editing = SlotEdit(id: slot.id, name: slot.name, note: slot.note)
            }) {
                Image(systemName: "pencil")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color.white.opacity(0.72))
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())

            Button(action: {
                open(slot: slot.id)
            }) {
                Text("打开")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 9)
                    .background(color)
                    .clipShape(Capsule())
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.075))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.09), lineWidth: 1)
        )
    }

    private var guideCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("使用说明")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)

            Text("1. 先用 TrollStore / AltStore / 爱思安装 Muse1.tipa ～ Muse10.tipa（装几个用几个，每个对应一个独立账号容器）。")
                .font(.system(size: 12.5))
                .foregroundColor(Color.white.opacity(0.62))
                .fixedSize(horizontal: false, vertical: true)

            Text("2. 打开本应用，点卡片右边的小铅笔给账号改名字、填备注（比如邮箱/额度）。")
                .font(.system(size: 12.5))
                .foregroundColor(Color.white.opacity(0.62))
                .fixedSize(horizontal: false, vertical: true)

            Text("3. 点「打开」会直接启动对应的 Muse 分身并进入 muse.ai 登录页；登录一次后，下次打开自动恢复该账号页面。")
                .font(.system(size: 12.5))
                .foregroundColor(Color.white.opacity(0.62))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.05))
        )
        .padding(.top, 4)
    }

    private func open(slot: Int) {
        guard let url = URL(string: "musedock\(slot)://") else { return }
        UIApplication.shared.open(url, options: [:]) { success in
            if !success {
                DispatchQueue.main.async {
                    alertTitle = "没有找到 Muse \(slot)"
                    alertMessage = "请先安装 Muse\(slot).tipa（TrollStore / AltStore / 爱思助手），安装完成后再回来点「打开」。"
                    showingAlert = true
                }
            }
        }
    }
}

struct EditSlotView: View {
    @Environment(\.presentationMode) private var presentationMode

    let original: SlotEdit
    var onSave: (SlotEdit) -> Void

    @State private var name: String
    @State private var note: String

    init(slot: SlotEdit, onSave: @escaping (SlotEdit) -> Void) {
        self.original = slot
        self.onSave = onSave
        _name = State(initialValue: slot.name)
        _note = State(initialValue: slot.note)
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("账号名称")) {
                    TextField("例如：主号 / 小号 A", text: $name)
                }
                Section(header: Text("备注（可选）")) {
                    TextField("例如：邮箱、周额度、代理", text: $note)
                }
                Section(footer: Text("保存后回主页点「打开」，会启动 Muse\(original.id) 独立分身（需先安装 Muse\(original.id).tipa）。")) {
                    EmptyView()
                }
            }
            .navigationBarTitle("编辑 Muse \(original.id)", displayMode: .inline)
            .navigationBarItems(
                leading: Button("取消") {
                    presentationMode.wrappedValue.dismiss()
                },
                trailing: Button("保存") {
                    var updated = original
                    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    updated.name = trimmedName.isEmpty ? "Muse 账号 \(original.id)" : trimmedName
                    updated.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSave(updated)
                }
            )
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}
