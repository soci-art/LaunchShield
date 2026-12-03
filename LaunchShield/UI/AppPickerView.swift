import SwiftUI

struct AppPickerView: View {
    /// target＝选单个目标应用（点一行就定、关页）；
    /// check＝手动勾选（点一行勾上/取消，可勾多个，点「完成」才关页）。
    /// target＝选单个目标应用（点一行就定、关页）；
    /// check＝手动勾选（点一行勾上/取消，可勾多个，点「完成」才关页）；
    /// launchHack＝给 LaunchHack 页选它自己的目标应用。
    enum Mode { case target, check, launchHack }
    var mode: Mode = .target

    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""

    private var filtered: [ContainerInfo] {
        // 第 61 条：切换目标应用时不显示系统应用。过滤走应用层
        // 名单（isSystemApp），iOS 26 和 iOS 27 都一样生效。
        let visible = state.containers.filter {
            !AppState.isSystemApp($0) && state.isMainApp($0)
        }
        // 白名单应用沉到列表最底下（Grace 2026-11-30）：两个勾选
        // 界面都这样——白名单的本来就不能勾，别混在能勾的应用
        // 中间碍眼。分组内原有顺序不变。
        let sunk = visible.filter { !state.isWhitelisted($0.bundleID) }
            + visible.filter { state.isWhitelisted($0.bundleID) }
        guard !query.isEmpty else { return sunk }
        return sunk.filter {
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.bundleID.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        // 每渲染一次只筛一次。原来 ForEach 里用 filtered.last 判断分隔线，
        // 每一行都会把整个列表重新筛一遍，应用一多，列表就很卡。
        let rows = filtered
        return SheetPage(mode == .check ? "手动勾选" : "选择目标应用") {
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.secondaryText)
                    TextField("搜索应用名或 Bundle ID", text: $query)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.primaryText)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                .padding(.horizontal, 14)
                .frame(height: 44)
                .panel(radius: 14)

                if !state.channelReady {
                    Text(state.channel.unavailableReason)
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .panel()
                } else if state.containers.isEmpty {
                    if state.fullScanPrompt != nil {
                        // 全盘扫描在等用户确认：确认卡在首页上，这个选择页
                        // 盖着它，不说清的话用户只会一直干等。
                        VStack(alignment: .leading, spacing: 6) {
                            Text("这台设备需要全盘扫描一次，才能把应用找齐。")
                                .font(.system(size: 12))
                                .foregroundStyle(Color.secondaryText)
                            Text("请关闭本页，在首页点「开始扫描」。")
                                .font(.system(size: 12))
                                .foregroundStyle(Color.secondaryText)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .panel()
                    } else if let progress = state.fullScanProgress {
                        // 全盘扫描进行中（Grace 2026-12-03）：以前这里只有
                        // 一句「正在读取应用列表…」，没进度没解释，用户等了
                        // 九分钟以为坏了。把首页同款进度搬进来，再把为什么
                        // 要扫、扫时别切后台说清。
                        VStack(alignment: .leading, spacing: 8) {
                            Text("正在全盘扫描，找齐所有应用…")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color.primaryText)
                            if progress.total > 0 {
                                ProgressView(value: Double(progress.done), total: Double(progress.total))
                                    .tint(Color.accentCyan)
                                Text("已扫 \(progress.done) / \(progress.total)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.secondaryText)
                            } else {
                                ProgressView()
                                    .tint(Color.accentCyan)
                            }
                            Text("全盘扫描是把所有应用找齐的一步：第一次打开、系统更新后、或距上次扫描超过一周时都要扫一遍，约几分钟。请保持应用在前台，切到后台扫描会暂停，扫完列表就会出来。")
                                .font(.system(size: 12))
                                .foregroundStyle(Color.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .panel()
                    } else {
                        Text("正在读取应用列表…")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.secondaryText)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .panel()
                    }
                }

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { container in
                            Button {
                                if mode == .check {
                                    state.toggleChecked(container.bundleID)
                                } else if mode == .launchHack {
                                    state.selectLaunchHackTarget(container)
                                    dismiss()
                                } else {
                                    state.select(container)
                                    dismiss()
                                }
                            } label: {
                                row(container)
                            }
                            .buttonStyle(.plain)
                            .disabled(rowDisabled(container))
                            .opacity(rowDisabled(container) ? 0.45 : 1)
                            if container.id != rows.last?.id {
                                Divider()
                                    .overlay(Color.primaryText.opacity(0.06))
                                    .padding(.leading, 90)
                            }
                        }
                    }
                    .padding(.horizontal, 15)
                    .panel()
                }

                if mode == .check {
                    HStack {
                        Text("已勾选 \(state.checkedIDs.count) 个应用（游戏除外）")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.secondaryText)
                        Spacer()
                        Button {
                            dismiss()
                        } label: {
                            Text("完成")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.accentCyan)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 9)
                                .background(Color.accentWash.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }

            }
            .padding(20)
        }
        .appAlert(state)
        .onAppear {
            // 打开选择页就强制刷一次：容器列表现在有 5 分钟缓存，
            // 不强制的话，刚装/刚删的应用要等缓存过期才看得到。
            state.refreshContainers()
        }
    }

    /// 白名单应用两个模式都不让点；手动勾选模式里游戏也不让勾
    /// （勾选处理一直是游戏除外，和一键勾选同口径）。
    private func rowDisabled(_ container: ContainerInfo) -> Bool {
        if state.isWhitelisted(container.bundleID) { return true }
        if mode == .check && container.isGame { return true }
        return false
    }

    private func row(_ container: ContainerInfo) -> some View {
        // 前面的打勾方块按模式各算各的（Grace 2026-11-30）：
        // LaunchHack 模式只认 LaunchHack 自己选中的那个应用，
        // 不许把主页手动勾选的勾带进来；其余模式认主页勾选。
        let checked = mode == .launchHack
            ? (state.launchHackTargetChosen && container.bundleID == state.launchHackTarget.bundleID)
            : state.checkedIDs.contains(container.bundleID)
        return HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(checked ? Color.accentCyan : Color.primaryText.opacity(0.06))
                    .frame(width: 34, height: 34)
                Image(systemName: checked ? "checkmark" : (container.isSystem ? "gearshape" : "app"))
                    .font(.system(size: 14, weight: checked ? .bold : .regular))
                    .foregroundStyle(checked ? Color.white : Color.primaryText.opacity(0.7))
            }
            appIcon(container.bundleID)
            VStack(alignment: .leading, spacing: 3) {
                Text(container.name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.primaryText)
                    .lineLimit(1)
                Text(container.bundleID)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Color.secondaryText)
                    .lineLimit(1)
            }
            Spacer()
            if state.isWhitelisted(container.bundleID) {
                // 重设计定稿：白名单应用只挂一个灰色小标，不抢眼。
                Text("白名单")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.secondaryText)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.primaryText.opacity(0.07), in: Capsule())
            } else if mode == .target && state.targetChosen && container.bundleID == state.target.bundleID {
                // 重设计定稿：当前应用用青色对勾圆，不再用文字标。
                // LaunchHack 模式不在右侧显示这个圆（Grace 2026-11-30）：
                // 它选中了哪个，前面方块的勾已经说明白了。
                ZStack {
                    Circle().fill(Color.accentCyan)
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.appBackground)
                }
                .frame(width: 26, height: 26)
            }
        }
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }

    /// 第 86 条：打勾方块和名字中间的应用图标。还没取到（或取不到）
    /// 时用通用图样占位；取到了 AppState 把图补进 appIcons，列表
    /// 自动刷新。打勾方块保持原样不动。
    private func appIcon(_ bundleID: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primaryText.opacity(0.06))
            if let icon = state.appIcons[bundleID] {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "app")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.primaryText.opacity(0.7))
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
