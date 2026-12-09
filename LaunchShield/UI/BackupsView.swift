import SwiftUI

/// 备份记录（界面重设计定稿，Grace 2026-11-26 亲定）：只到应用一级——
/// 一个应用一行，行尾一个「还原」，把这个应用的备份整包写回；点不进去，
/// 看不到具体备份文件。单个文件的恢复/删除入口随之撤下（底层函数不动），
/// 应用级删除藏在长按菜单里，全部还原/全部删除保留在页首。
struct BackupsView: View {
    @EnvironmentObject private var state: AppState
    @State private var showRestoreAll = false
    @State private var showDeleteAll = false
    @State private var appToDelete: String?
    @State private var appToRestore: String?
    @State private var cleanupResult: CleanupResult?

    /// 「清理残留备份文件」的结果弹窗（Grace 2026-12-09 定稿渲染）。
    private struct CleanupResult: Identifiable {
        let id = UUID()
        let icon: String
        let title: String
        let message: String
    }

    var body: some View {
        // 每渲染一次只分组一次：appGroups 是计算属性，上万条备份时
        // 每次访问都重新分组＋按应用排序，滚动会掉帧。
        let groups = appGroups
        return SheetPage("备份记录") {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if state.backups.isEmpty {
                        // 清理残留备份文件（Grace 2026-12-09 定）：只在备份
                        // 为空时显示、置顶——记录都没了却还占着空间时，
                        // 靠它把不挂记录的残留文件夹清掉。
                        framedButton("清理残留备份文件", tint: Color.accentCyan) {
                            state.cleanOrphanedBackups { icon, title, message in
                                cleanupResult = CleanupResult(icon: icon, title: title, message: message)
                            }
                        }
                        Text("还没有备份。去除操作会先备份每个文件，备份记录出现在这里。")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.secondaryText)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .panel()
                    } else {
                        summaryCard(groupCount: groups.count)
                        HStack(spacing: 10) {
                            framedButton("全部删除", tint: Color.red) { showDeleteAll = true }
                            framedButton("全部还原", tint: Color.accentCyan) { showRestoreAll = true }
                        }
                        // 清理残留备份文件（2026-12-09 工单）：同时清通道写前
                        // 快照库 Documents/Backups 里超过保留期的 unit。记录
                        // 不为空时也要能点，不然积压的旧快照一直没入口。
                        framedButton("清理残留备份文件", tint: Color.accentCyan) {
                            state.cleanOrphanedBackups { icon, title, message in
                                cleanupResult = CleanupResult(icon: icon, title: title, message: message)
                            }
                        }
                        VStack(spacing: 0) {
                            ForEach(Array(groups.enumerated()), id: \.element.bundleID) { index, group in
                                if index > 0 {
                                    Divider().overlay(Color.primaryText.opacity(0.06)).padding(.leading, 60)
                                }
                                appRow(group)
                            }
                        }
                        .padding(.horizontal, 16)
                        .panel()
                        Text("备份里具体是哪些文件看不到，也不用看——还原就是整包写回去。长按一个应用可以删掉它的全部备份。")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }
        }
        .appAlert(state)
        .overlay {
            if state.isBusy, let progress = state.workProgress {
                ZStack {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                    WorkProgressOverlay(progress: progress)
                }
            }
        }
        // 弹窗重构（Grace 2026-11-26）：确认框统一走居中卡片对话框。
        .overlay {
            if showRestoreAll {
                AppDialog(icon: "arrow.uturn.backward",
                          title: "确定要全部还原吗？",
                          message: "请先完全退出目标应用。",
                          actions: [AppDialogAction(title: "逐个写回并核对 MD5", style: .destructive) {
                              showRestoreAll = false
                              state.restoreAll()
                          }],
                          onCancel: { showRestoreAll = false })
            } else if showDeleteAll {
                AppDialog(icon: "trash", iconTint: .red,
                          title: "确定要删除全部备份吗？",
                          message: "会先把备份恢复回文件，再删除备份；恢复失败的那几份会留着不删，并告诉你。数据库文件的备份还原不了、会直接删除；原来的位置已不存在的，也会直接删除。",
                          actions: [AppDialogAction(title: "全部删除", style: .destructive) {
                              showDeleteAll = false
                              state.deleteAllBackups()
                          }],
                          onCancel: { showDeleteAll = false })
            } else if let bundleID = appToRestore {
                AppDialog(icon: "arrow.uturn.backward",
                          title: "把这个应用的备份全部还原吗？",
                          message: "只还原这个应用的备份，其他应用的不动。请先完全退出这个应用。同一文件有多份备份时，写回最早的那份。",
                          actions: [AppDialogAction(title: "逐个写回并核对 MD5", style: .destructive) {
                              if let group = appGroups.first(where: { $0.bundleID == bundleID }) {
                                  state.restoreBackups(group.records)
                              }
                              appToRestore = nil
                          }],
                          onCancel: { appToRestore = nil })
            } else if let bundleID = appToDelete {
                AppDialog(icon: "trash", iconTint: .red,
                          title: "确定要删除这个应用的全部备份吗？",
                          message: "只动这个应用的备份，其他应用的不动。会先把备份恢复回文件，再删除；恢复失败的会留着不删（原来的位置已不存在的直接删除）。",
                          actions: [AppDialogAction(title: "全部删除", style: .destructive) {
                              state.deleteBackups(forApp: bundleID)
                              appToDelete = nil
                          }],
                          onCancel: { appToDelete = nil })
            } else if let result = cleanupResult {
                AppDialog(icon: result.icon,
                          title: result.title,
                          message: result.message,
                          actions: [AppDialogAction(title: "好") {
                              cleanupResult = nil
                          }],
                          cancelTitle: nil)
            }
        }
    }

    private func summaryCard(groupCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(groupCount) 个应用有备份")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.primaryText)
            Text("共 \(state.backups.count) 份 · 占用约 \(Format.bytes(state.backups.reduce(0) { $0 + $1.originalSize }))")
                .font(.system(size: 12))
                .foregroundStyle(Color.secondaryText)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel()
    }

    private func framedButton(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primaryText.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    /// 按应用归并：一个应用一行（图标＋名字＋份数/最近时间＋还原）。
    private var appGroups: [(bundleID: String, name: String, records: [BackupRecord])] {
        Dictionary(grouping: state.backups, by: { $0.bundleID }).map { bundleID, records in
            (bundleID: bundleID,
             name: records.first?.appName ?? bundleID,
             records: records.sorted { $0.createdAt > $1.createdAt })
        }.sorted { $0.name < $1.name }
    }

    private func appRow(_ group: (bundleID: String, name: String, records: [BackupRecord])) -> some View {
        HStack(spacing: 12) {
            AppIconView(bundleID: group.bundleID, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(group.name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.primaryText)
                    .lineLimit(1)
                Text("\(group.records.count) 份 · 最近 \(Format.date(group.records.first?.createdAt ?? Date()))")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondaryText)
            }
            Spacer(minLength: 8)
            Button {
                appToRestore = group.bundleID
            } label: {
                Text("还原")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.appBackground)
                    .padding(.horizontal, 17)
                    .frame(height: 36)
                    .background(Color.primaryText, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 13)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                appToRestore = group.bundleID
            } label: {
                Label("还原这个应用的备份", systemImage: "arrow.uturn.backward")
            }
            Button(role: .destructive) {
                appToDelete = group.bundleID
            } label: {
                Label("删除这个应用的备份", systemImage: "trash")
            }
        }
    }
}
