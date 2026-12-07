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
    @State private var manualBundleID = ""
    @State private var resolving = false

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

                // 列表里没有的应用走这条：容器没被登记/映射时，列表里
                // 永远不会出现它，但按 Bundle ID 直接问容器管理器、
                // 再退到「列容器根目录逐个比元数据」，通常还能定位到。
                // 三种模式都有：单目标选中就走，勾选模式勾上并留在本页。
                HStack(spacing: 8) {
                    Image(systemName: "number")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.secondaryText)
                    TextField("直接输入 Bundle ID 定位（列表里没有的应用）", text: $manualBundleID)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Color.primaryText)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit { resolveManual() }
                    Button(action: resolveManual) {
                        Text(resolving ? "定位中…" : "定位")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(resolving ? Color.secondaryText : Color.accentCyan)
                    }
                    .buttonStyle(.plain)
                    .disabled(resolving || manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                    Text("正在读取应用列表…")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondaryText)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .panel()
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

    /// 按 Bundle ID 直接定位应用：列表是从 .csstore 映射来的，映射不到
    /// 的应用（刚装的、记录版式没认出来的）在里面永远不出现。这里绕过
    /// 列表，直接让底层去问容器管理器，再退到「列容器根目录 + 逐个比
    /// 元数据」。定位成功就直接选它，扫描、找广告都照常走。
    private func resolveManual() {
        let identifier = manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty, !resolving else { return }
        resolving = true
        DispatchQueue.global(qos: .userInitiated).async {
            let found = state.channel.container(for: identifier)
            DispatchQueue.main.async {
                resolving = false
                guard let found else {
                    state.alertText = "找不到 \(identifier) 的数据容器：系统没有为它登记容器，或者它跑在别的应用的容器里。导出的日志里会有 container lookup 那一行和具体原因。"
                    return
                }
                // 勾选和扫描都从 state.containers 里取容器，列表没有它就得
                // 先补进去，否则勾上了也扫不到它。
                if !state.containers.contains(where: { $0.bundleID == found.bundleID }) {
                    state.containers.append(found)
                }
                switch mode {
                case .target:
                    state.select(found)
                    dismiss()
                case .launchHack:
                    state.selectLaunchHackTarget(found)
                    dismiss()
                case .check:
                    state.toggleChecked(found.bundleID)
                    manualBundleID = ""
                }
            }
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
