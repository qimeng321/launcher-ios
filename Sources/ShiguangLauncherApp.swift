import SwiftUI
import UniformTypeIdentifiers
import WebKit
import UIKit
import Darwin

@main
struct ShiguangLauncherApp: App {
    @StateObject private var launcher = LauncherModel()

    var body: some Scene {
        WindowGroup {
            LauncherView()
                .environmentObject(launcher)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    LaunchDiagnostics.log("[1.09内存警告] " + NativeMemoryProbe.report() + "；" + BattleLoadTrace.shared.summary() + "；最近资源：" + BattleLoadTrace.shared.snapshot())
                }
                // Files → share/open in 拾光号 is a second route for .srom.
                .onOpenURL { url in
                    if url.pathExtension.lowercased() == "sgpatch" { launcher.importMobilePatch(url) }
                    else { launcher.importPackage(url) }
                }
        }
    }
}

// A native "open as copy" document picker accepts files from iCloud Drive,
// local storage and third-party providers. We validate .srom/.zip in the model.
struct PackageDocumentPicker: UIViewControllerRepresentable {
    let onPicked: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: (URL) -> Void
        init(onPicked: @escaping (URL) -> Void) { self.onPicked = onPicked }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                LaunchDiagnostics.log("[1.10-B144] 文件选择回调未返回 URL")
                return
            }
            LaunchDiagnostics.log("[1.10-B144] 文件选择回调收到：\(url.lastPathComponent)")
            onPicked(url)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            LaunchDiagnostics.log("[1.10-B144] 用户取消文件选择")
        }
    }
}

// Kept in the existing Swift source file so the Xcode target needs no changes.
enum GameQualityPreset: String, CaseIterable, Identifiable {
    case saving, balanced, ultra
    var id: String { rawValue }
    var title: String {
        switch self {
        case .saving: return "省电"
        case .balanced: return "均衡"
        case .ultra: return "高清"
        }
    }
    var detail: String {
        switch self {
        case .saving: return "降低渲染负担，适合长时间游玩"
        case .balanced: return "兼顾清晰度与功耗，推荐日常使用"
        case .ultra: return "优先显示效果，可能更容易发热"
        }
    }
    var ruffleQuality: String {
        switch self {
        case .saving: return "medium"
        case .balanced: return "high"
        case .ultra: return "best"
        }
    }
    static let defaultsKey = "independent.qualityPreset"
    static var saved: GameQualityPreset {
        GameQualityPreset(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .saving
    }
}

// A scheduling ceiling, not a Flash movie frameRate override.
enum GameFrameCapPreset: String, CaseIterable, Identifiable {
    case unlimited, fps60, fps30
    var id: String { rawValue }
    var title: String {
        switch self {
        case .unlimited: return "不限制"
        case .fps60: return "最高 60"
        case .fps30: return "最高 30"
        }
    }
    var fpsLimit: Int {
        switch self {
        case .unlimited: return 0
        case .fps60: return 60
        case .fps30: return 30
        }
    }
    var description: String {
        switch self {
        case .unlimited: return "默认，跟随系统及 Flash 原始运行节奏"
        case .fps60: return "尝试把浏览器动画帧调度限制在每秒最多约 60 次"
        case .fps30: return "尝试减少动画渲染频率，以降低发热和耗电"
        }
    }
    static let defaultsKey = "independent.maxFrameRate"
    static var saved: GameFrameCapPreset {
        GameFrameCapPreset(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .fps30
    }
}


// Nightly-only development branch. The selected kernel is fixed in the
// build pipeline, not switchable from the application UI.
enum DedicatedRuffleEngine {
    static let tag = "nightly-2026-11-13"
    static let shortDescription = "B142 GPU资源按需加载与卸载回收 · PR22908 GC · MVP WASM · DPR1.5"
}

// Native launcher resident size only. This does not measure WKWebView's
// separate WebContent/GPU processes and must not be called total game RAM.
enum NativeMemoryProbe {
    static func report() -> String {
        var info = mach_task_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size /
                                            MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return "启动器常驻内存不可读取(内核返回\(result))" }
        return "启动器RSS=\(info.resident_size / 1_048_576)MiB（不含WebKit独立进程）"
    }
}

struct LauncherView: View {
    @EnvironmentObject private var launcher: LauncherModel
    @State private var showingPicker = false
    @State private var showingLocalFiles = false
    @State private var showingClearConfirmation = false
    @State private var showingServerSettings = false
    @AppStorage(RuntimeServerSettings.loginKey) private var configuredGameServer = ""
    @AppStorage(RuntimeServerSettings.resourceKey) private var configuredResourceServer = ""
    @State private var showingPatchPicker = false
    @State private var showingDeltaPicker = false
    @State private var showingDeltaLocalFiles = false
    @State private var showingPatchClearConfirmation = false
    @State private var showingGame = false
    @AppStorage(RuntimeServerSettings.cloudModeKey) private var cloudMode = RuntimeServerSettings.defaultCloudMode
    @AppStorage(RuntimeServerSettings.cloudProfileKey) private var cloudProfile = 0
    @AppStorage(RuntimeServerSettings.cloudConfigChangeKey) private var cloudConfigChange = 0
    @State private var cloudChecking = false
    @State private var cloudCacheMessage = ""
    @State private var showCloudCacheClear = false
    private var cloudControlsLocked: Bool {
        cloudChecking || launcher.patchBusy || launcher.isImporting || launcher.isClearing || launcher.deltaBusy || launcher.resourceUpdateBusy
    }
    private var canLaunch: Bool { !cloudChecking && !launcher.patchBusy && (cloudMode ? RuntimeServerSettings.cloudReady && !launcher.isImporting && !launcher.isClearing && !launcher.deltaBusy : launcher.canStartGame) }
    @AppStorage(GameQualityPreset.defaultsKey) private var qualityPreset = GameQualityPreset.saving.rawValue
    @AppStorage(GameFrameCapPreset.defaultsKey) private var frameCapPreset = GameFrameCapPreset.fps30.rawValue
    @AppStorage("independent.compatibilityMode103") private var compatibilityMode = false

    private let ink = Color(red: 0.11, green: 0.16, blue: 0.30)
    private let subtleInk = Color(red: 0.42, green: 0.48, blue: 0.60)
    private let blue = Color(red: 0.16, green: 0.40, blue: 0.91)
    private let red = Color(red: 0.88, green: 0.31, blue: 0.37)
    private let green = Color(red: 0.11, green: 0.65, blue: 0.49)

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 32)

                    Image("LauncherArt")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 92, height: 92)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .shadow(color: blue.opacity(0.18), radius: 22, y: 10)
                        .accessibilityHidden(true)

                    Text("启动器")
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .foregroundStyle(ink)
                    .padding(.top, 20)

                    VStack(spacing: 12) {
                        qualityPicker
                        frameCapPicker
                        compatibilityPicker
                        Toggle("JEER 云端模式（免导入）", isOn: $cloudMode)
                            .disabled(cloudControlsLocked)
                            .onChange(of: cloudMode) { _ in launcher.refreshMobilePatchMode() }
                            .padding(12)
                            .background(.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                        if cloudMode {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("游戏年份").font(.system(size: 14, weight: .semibold))
                                Picker("游戏年份", selection: $cloudProfile) {
                                    Text(RuntimeServerSettings.cloudName(0)).tag(0)
                                    Text(RuntimeServerSettings.cloudName(1)).tag(1)
                                }
                                .pickerStyle(.segmented)
                                .id(cloudConfigChange)
                                .disabled(cloudControlsLocked)
                                .onChange(of: cloudProfile) { _ in
                                    launcher.refreshMobilePatchMode()
                                    cloudCacheMessage = ""
                                }
                                Text(RuntimeServerSettings.cloudReady ? "不同年份分别保存资源与手机补丁；进入游戏前检查入口资源变化。" : "此年份尚未配置，请先填写独立的游戏服和资源服地址。")
                                    .font(.system(size: 12)).foregroundStyle(subtleInk)
                            }
                            .padding(12)
                            .background(.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                        }
                        Button { showingServerSettings = true } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "server.rack")
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("服务器设置").font(.system(size: 15, weight: .semibold))
                                    Text(cloudMode ? "\(RuntimeServerSettings.cloudName(cloudProfile)) · \(RuntimeServerSettings.cloudReady ? RuntimeServerSettings.jeerLogin.address : "待配置")" : "游戏服：\(configuredGameServer.isEmpty ? "未设置" : configuredGameServer) · 资源服：\(configuredResourceServer.isEmpty ? "未设置" : "已设置")")
                                        .font(.system(size: 11)).lineLimit(2)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity)
                            .foregroundStyle(ink)
                            .background(.white.opacity(0.9), in: RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                        .disabled(cloudControlsLocked)
                        if !cloudMode && configuredGameServer.isEmpty {
                            Text("请先在服务器设置中填写游戏服务器地址")
                                .font(.system(size: 12))
                                .foregroundStyle(subtleInk)
                        }
                        if cloudMode {
                            VStack(alignment: .leading, spacing: 9) {
                                HStack {
                                    Label("当前年份资源", systemImage: "internaldrive")
                                        .font(.system(size: 14, weight: .semibold))
                                    Spacer()
                                    Button("查看容量") {
                                        cloudCacheMessage = ByteCountFormatter.string(fromByteCount: ResourceHotUpdater.currentCloudCacheBytes(), countStyle: .file)
                                    }.font(.system(size: 12))
                                    Button("清除缓存", role: .destructive) { showCloudCacheClear = true }
                                        .font(.system(size: 12))
                                }
                                .disabled(cloudControlsLocked || !RuntimeServerSettings.cloudReady)
                                Button(cloudChecking ? "正在检查资源…" : "立即检查更新") { prepareCloudGame(enter: false) }
                                    .disabled(cloudControlsLocked || !RuntimeServerSettings.cloudReady)
                                    .font(.system(size: 13, weight: .semibold))
                                if !cloudCacheMessage.isEmpty {
                                    Text(cloudCacheMessage).font(.system(size: 12)).foregroundStyle(subtleInk)
                                }
                            }
                            .padding(12)
                            .background(.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                        } else {
                        HStack(spacing: 9) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            VStack(alignment: .leading, spacing: 3) {
                                Text("资源热更新").font(.system(size: 14, weight: .semibold))
                                Text(cloudMode ? "云端按需加载，无需手动更新底包" : launcher.resourceUpdateStatus)
                                    .font(.system(size: 11)).foregroundStyle(subtleInk)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 4)
                            Button(launcher.resourceUpdateBusy ? "检查中" : "检查更新") {
                                launcher.checkResourceUpdates()
                            }
                            .disabled(cloudMode || !launcher.isInstalledValidated || launcher.resourceUpdateBusy || launcher.isImporting)
                            .font(.system(size: 12, weight: .semibold))
                        }
                        .padding(12)
                        .background(.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                    .padding(.top, 23)

                    VStack(spacing: 15) {
                        if geometry.size.width > 500 {
                            HStack(spacing: 14) { importButton; clearButton }
                        } else {
                            VStack(spacing: 12) { importButton; clearButton }
                        }
                        Button {
                            if canLaunch && !launcher.resourceUpdateBusy {
                                if cloudMode { prepareCloudGame(enter: true) } else { showingGame = true }
                            }
                        } label: {
                            Label(cloudChecking ? "正在同步资源…" : "进入游戏", systemImage: "play.fill")
                                .font(.system(size: 19, weight: .bold))
                                .frame(maxWidth: .infinity)
                                .frame(height: 58)
                                .foregroundStyle(.white)
                                .background(
                                    LinearGradient(colors: [green, Color(red: 0.04, green: 0.51, blue: 0.48)],
                                                   startPoint: .leading, endPoint: .trailing),
                                    in: RoundedRectangle(cornerRadius: 17, style: .continuous)
                                )
                                .opacity(canLaunch && !launcher.isImporting && !launcher.resourceUpdateBusy ? 1 : 0.46)
                        }
                        .disabled(!canLaunch || launcher.isImporting || launcher.resourceUpdateBusy)
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 19)

                    VStack(spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: launcher.isImporting ? "arrow.down.circle.fill" :
                                  (launcher.lastImportFailed ? "xmark.octagon.fill" :
                                  (launcher.canStartGame ? "checkmark.circle.fill" : "info.circle.fill")))
                                .foregroundStyle(launcher.lastImportFailed ? red :
                                                 (launcher.canStartGame && !launcher.isImporting ? green : blue))
                            Text(launcher.isImporting ? "正在安装美化包" :
                                 (launcher.lastImportFailed ? "本次导入失败，请重新选择" :
                                  (launcher.canStartGame ? "美化包已就绪" :
                                   (launcher.hasInstalledPackage ? "美化包校验未通过" : "请先导入美化包"))))
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(ink)
                            Spacer(minLength: 0)
                        }
                        Text(launcher.status)
                            .font(.system(size: 13))
                            .foregroundStyle(subtleInk)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        if let revision = launcher.resourceRevision {
                            Text("识别到核心资源修订号：\(revision)\(revision == "2026110401" ? " · 新核心已更新" : (revision == "2026110304" ? " · 0.18.0" : (revision == "2026110201" ? " · 旧版资源" : " · 兼容性待验证")))")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(revision == "2026110401" || revision == "2026110304" || revision == "2026110201" ? green : subtleInk)
                        }
                        Divider().opacity(0.35)
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: launcher.isInstalledValidated ?
                                  "checkmark.shield" : "exclamationmark.shield")
                                .foregroundStyle(launcher.isInstalledValidated ? green : red)
                            Text(launcher.resourceCheckSummary)
                                .font(.system(size: 12))
                                .foregroundStyle(subtleInk)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        if launcher.isImporting {
                            HStack {
                                Text(launcher.importPhase)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(ink)
                                Spacer()
                                if launcher.isImportFinishing {
                                    Text("收尾处理中")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(blue)
                                } else {
                                    Text("\(Int((launcher.importProgress * 100).rounded(.down)))%")
                                        .font(.system(size: 13, weight: .bold, design: .rounded))
                                        .monospacedDigit()
                                        .foregroundStyle(blue)
                                }
                            }
                            if launcher.isImportFinishing {
                                ProgressView()
                                    .tint(blue)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityLabel("解压已完成，正在核验并安装游戏资源")
                                Text("压缩包解压与 CRC 校验已结束。正在处理安装、检查和旧版备份；此阶段无法准确计算百分比，请勿退出。")
                                    .font(.system(size: 11))
                                    .foregroundStyle(subtleInk)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                ProgressView(value: launcher.importProgress, total: 1.0)
                                    .progressViewStyle(.linear)
                                    .tint(blue)
                                    .accessibilityLabel("资源包复制与解压字节进度")
                            }
                        } else if launcher.isClearing {
                            ProgressView("正在清除美化包…")
                                .tint(blue)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(17)
                    .frame(maxWidth: .infinity)
                    .background(.white.opacity(0.84), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(blue.opacity(0.09), lineWidth: 1))
                    .padding(.top, 23)

                    incrementalUpdatePanel
                        .padding(.top, 18)

                    mobilePatchPanel
                        .padding(.top, 14)

                    Text("支持 .srom / .zip；已安装资源保持私有，不占用共享文件夹额外空间")
                        .font(.system(size: 12))
                        .foregroundStyle(subtleInk.opacity(0.9))
                        .padding(.top, 18)

                    // One-tap log sharing is useful for diagnosing game issues,
                    // without displaying a permanent diagnostics overlay.
                    ShareLink(item: LaunchDiagnostics.logURL) {
                        Label("反馈问题", systemImage: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(subtleInk)
                    }
                    .accessibilityLabel("分享启动器故障日志")
                    .padding(.top, 14)

                    Spacer(minLength: 32)
                }
                .padding(.horizontal, geometry.size.width < 430 ? 25 : 36)
                .frame(maxWidth: 570)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                LinearGradient(colors: [Color(red: 0.96, green: 0.97, blue: 1),
                                        Color(red: 0.99, green: 0.97, blue: 0.99),
                                        Color(red: 0.95, green: 0.97, blue: 1)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()
            }
        }
        .alert("增量更新异常", isPresented: Binding(
            get: { launcher.deltaError != nil },
            set: { if !$0 { launcher.deltaError = nil } }
        )) {
            Button("知道了", role: .cancel) { launcher.deltaError = nil }
        } message: {
            Text(launcher.deltaError ?? "增量更新未完成。")
        }
        .confirmationDialog("游戏资源增量更新确认", isPresented: Binding(
            get: { launcher.deltaPreview != nil },
            set: { if !$0 { launcher.cancelPreparedIncrementalUpdate() } }
        ), titleVisibility: .visible) {
            if let preview = launcher.deltaPreview {
                Button("确认更新 \(preview.fileCount) 个文件") {
                    launcher.installPreparedIncrementalUpdate()
                }
            }
            Button("取消", role: .cancel) { launcher.cancelPreparedIncrementalUpdate() }
        } message: {
            if let preview = launcher.deltaPreview {
                Text("当前：\(preview.currentRevision) → 新版：\(preview.targetRevision)。覆盖 \(preview.overwriteCount) 个文件，新增 \(preview.addedCount) 个文件。更新过程中不能进入游戏；失败自动恢复旧文件。")
            }
        }
        .alert("手机补丁安装失败", isPresented: Binding(
            get: { launcher.patchError != nil },
            set: { if !$0 { launcher.patchError = nil } }
        )) {
            Button("知道了", role: .cancel) { launcher.patchError = nil }
        } message: {
            Text(launcher.patchError ?? "补丁无法安装，请检查补丁格式。")
        }
        .alert("美化包导入失败", isPresented: Binding(
            get: { launcher.importFailureMessage != nil },
            set: { if !$0 { launcher.importFailureMessage = nil } }
        )) {
            Button("重新选择美化包") {
                launcher.importFailureMessage = nil
                showingPicker = true
            }
            Button("稍后再试", role: .cancel) { launcher.importFailureMessage = nil }
        } message: {
            Text(launcher.importFailureMessage ?? "导入失败，请检查资源包后重试。")
        }
        .sheet(isPresented: $showingPicker) {
            PackageDocumentPicker { url in
                LaunchDiagnostics.log("[1.10-B144] 系统选择文件：" + url.lastPathComponent)
                showingPicker = false
                launcher.importPackage(url)
            }
        }
        .sheet(isPresented: $showingDeltaPicker) {
            PackageDocumentPicker { url in
                showingDeltaPicker = false
                launcher.prepareIncrementalUpdate(url)
            }
        }
        .sheet(isPresented: $showingDeltaLocalFiles) {
            NavigationStack {
                let files = launcher.localPackages.filter { ["zip", "srom"].contains($0.pathExtension.lowercased()) }
                Group {
                    if files.isEmpty {
                        VStack(spacing: 12) {
                            Text("Import 文件夹里尚未找到 ZIP / SROM 增量包")
                            Text("请先在“文件”App 将 .zip 或 .srom 增量包放入启动器 → Import 文件夹。")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button("刷新") { launcher.refreshLocalPackages() }
                        }
                        .padding(24)
                    } else {
                        List(files, id: \.path) { url in
                            Button(url.lastPathComponent) {
                                showingDeltaLocalFiles = false
                                launcher.prepareIncrementalUpdate(url)
                            }
                        }
                    }
                }
                .navigationTitle("选择增量包")
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("关闭") { showingDeltaLocalFiles = false }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("刷新") { launcher.refreshLocalPackages() }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingServerSettings) {
            if cloudMode {
                CloudYearSettingsSheet(slot: cloudProfile, onSaved: {
                    launcher.refreshMobilePatchMode()
                    cloudCacheMessage = ""
                })
            } else {
                RuntimeServerSettingsSheet(onSaved: { launcher.checkResourceUpdates() })
            }
        }
        .confirmationDialog("清除当前年份资源缓存？", isPresented: $showCloudCacheClear) {
            Button("清除缓存", role: .destructive) {
                do {
                    try ResourceHotUpdater.clearCurrentCloudCache()
                    cloudCacheMessage = "已清理当前年份的下载资源；补丁、配置及其他年份不受影响。"
                } catch { cloudCacheMessage = "清理失败：\(error.localizedDescription)" }
            }
            Button("取消", role: .cancel) {}
        }
        .onAppear {
            if launcher.isInstalledValidated { launcher.checkResourceUpdates() }
        }
        .onChange(of: launcher.isInstalledValidated) { ready in
            if ready { launcher.checkResourceUpdates() }
        }
        .onChange(of: launcher.isImporting) { importing in
            if !importing && launcher.isInstalledValidated { launcher.checkResourceUpdates() }
        }
        .sheet(isPresented: $showingPatchPicker) {
            PackageDocumentPicker { url in
                showingPatchPicker = false
                launcher.importMobilePatch(url)
            }
        }
        .confirmationDialog("撤销当前手机补丁？", isPresented: $showingPatchClearConfirmation,
                            titleVisibility: .visible) {
            Button("清除补丁（保留游戏资源）", role: .destructive) {
                launcher.clearMobilePatch()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除手机补丁覆盖层，不修改已安装的 .srom 游戏资源。重新进入游戏后恢复原资源。")
        }
        .sheet(isPresented: $showingLocalFiles) {
            NavigationStack {
                Group {
                    if launcher.localPackages.isEmpty {
                        VStack(spacing: 16) {
                            Image(systemName: "folder.badge.questionmark")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)
                            Text("共享文件夹里还没有美化包")
                                .font(.headline)
                            Text("打开系统“文件”App，在“我的 iPad / iPhone → 启动器 → Import”中放入 .srom 或 .zip 文件，再返回这里刷新。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 26)
                            Button("重新扫描") { launcher.refreshLocalPackages() }
                                .buttonStyle(.borderedProminent)
                        }
                    } else {
                        List(launcher.localPackages, id: \.path) { url in
                            Button {
                                showingLocalFiles = false
                                launcher.importPackage(url)
                            } label: {
                                Label(url.lastPathComponent, systemImage: "shippingbox")
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .navigationTitle("选择美化包")
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("关闭") { showingLocalFiles = false }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("刷新") { launcher.refreshLocalPackages() }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog("确定清除已导入的美化包？", isPresented: $showingClearConfirmation,
                            titleVisibility: .visible) {
            Button("清除美化包", role: .destructive) { launcher.clearPackage() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除本应用已安装的游戏/美化资源，不能撤销；不会删除“文件”App 中保存的原始 .srom/.zip。")
        }
        .onAppear {
            launcher.refreshLocalPackages()
            launcher.refreshResourceCheck()
        }
        .fullScreenCover(isPresented: $showingGame) {
            if cloudMode {
                let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("JEERCloudEmptyRoot", isDirectory: true)
                    .appendingPathComponent(RuntimeServerSettings.cloudScope, isDirectory: true)
                GameView(root: root, entry: "Client.swf", cloudMode: true) { showingGame = false }
            } else if let root = launcher.gameRoot {
                GameView(root: root, entry: launcher.selectedEntry) { showingGame = false }
            }
        }
    }

    private var incrementalUpdatePanel: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath.circle")
                    .foregroundStyle(blue)
                Text("游戏资源增量更新")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ink)
                Spacer()
            }
            Text("无需重新导入几 GB 的完整游戏包；支持 .zip / .srom 增量包，仅合并变更资源。")
                .font(.system(size: 12)).foregroundStyle(subtleInk)
                .fixedSize(horizontal: false, vertical: true)
            Text(launcher.deltaStatus)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ink)
                .fixedSize(horizontal: false, vertical: true)
            if launcher.deltaBusy {
                ProgressView(value: launcher.deltaProgress, total: 1.0)
                    .tint(blue)
                HStack {
                    Text(launcher.deltaPhase).foregroundStyle(subtleInk)
                    Spacer()
                    Text("\(Int(launcher.deltaProgress * 100))%")
                        .monospacedDigit().foregroundStyle(blue)
                }
                .font(.system(size: 12))
            }
            HStack(spacing: 10) {
                Button {
                    showingDeltaPicker = true
                } label: {
                    Label("选择增量包", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!launcher.canStartGame || launcher.deltaBusy || launcher.patchBusy)
                Button {
                    launcher.refreshLocalPackages()
                    showingDeltaLocalFiles = true
                } label: {
                    Label("共享文件夹", systemImage: "folder")
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                }
                .buttonStyle(.bordered)
                .disabled(!launcher.canStartGame || launcher.deltaBusy || launcher.patchBusy)
            }
            Text("自动检查版本、校验 CRC32、备份被替换文件，失败时回滚。手机补丁请使用下方独立入口。")
                .font(.system(size: 11)).foregroundStyle(subtleInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(17)
        .background(.white.opacity(0.84), in: RoundedRectangle(cornerRadius: 19))
        .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(blue.opacity(0.09), lineWidth: 1))
    }

    private func prepareCloudGame(enter: Bool) {
        guard !cloudControlsLocked, RuntimeServerSettings.cloudReady else { return }
        cloudChecking = true
        cloudCacheMessage = "正在比较服务器入口文件…"
        Task {
            do {
                let changed = try await ResourceHotUpdater.refreshCloudBootstrap()
                cloudCacheMessage = changed ? "资源已变化，旧缓存已刷新；已暂停旧补丁，请验证后重新导入。" : "入口资源检查通过。其他资源按需下载。"
                launcher.refreshMobilePatchMode()
                cloudChecking = false
                if enter { showingGame = true }
            } catch {
                cloudCacheMessage = "资源检查失败：\(error.localizedDescription)。未进入游戏，请核对服务器后重试。"
                cloudChecking = false
            }
        }
    }

    private var mobilePatchPanel: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "puzzlepiece.extension")
                    .foregroundStyle(blue)
                Text("手机适配补丁")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ink)
                Spacer()
            }
            Text(launcher.patchSummary)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(launcher.patchStatus)
                .font(.system(size: 12))
                .foregroundStyle(subtleInk)
                .fixedSize(horizontal: false, vertical: true)
            if launcher.patchBusy {
                ProgressView("正在校验并安装补丁…")
                    .font(.system(size: 12))
            }
            HStack(spacing: 10) {
                Button {
                    showingPatchPicker = true
                } label: {
                    Label("导入补丁", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!launcher.canImportMobilePatch || cloudChecking)
                Button {
                    showingPatchClearConfirmation = true
                } label: {
                    Label("撤销补丁", systemImage: "arrow.uturn.backward")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.bordered)
                .disabled(launcher.patchSummary == "未安装手机适配补丁" || launcher.patchBusy)
            }
            Text(cloudMode ? "JEER 模式无需底包；支持 resource/ 与 dll/JeerCore.swf 测试补丁。核心兼容性需实测，异常可撤销。退出游戏重新进入生效。" : "支持 .sgpatch / .zip；允许 resource/ 与 dll/SGCore.swf。通用核心补丁不锁资源版本，但新版资源可能不兼容；异常时可撤销。导入后重新进入游戏生效。")
                .font(.system(size: 11))
                .foregroundStyle(subtleInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(15)
        .background(.white.opacity(0.86), in: RoundedRectangle(cornerRadius: 18))
    }

    private var frameCapPicker: some View {
        let current = GameFrameCapPreset(rawValue: frameCapPreset) ?? .unlimited
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "speedometer")
                    .foregroundStyle(blue)
                Text("最高帧率")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ink)
                Spacer()
                Text(current.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(blue)
            }
            HStack(spacing: 5) {
                ForEach(GameFrameCapPreset.allCases) { option in
                    let isSelected = frameCapPreset == option.rawValue
                    Button {
                        frameCapPreset = option.rawValue
                    } label: {
                        Text(option.title)
                            .font(.system(size: 14, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Color.white : ink)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isSelected ? blue : Color.white)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("最高帧率：" + option.title)
                    .accessibilityValue(isSelected ? "已选择" : "未选择")
                }
            }
            .padding(5)
            .background(Color(red: 0.91, green: 0.93, blue: 0.96),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            Text(current.description)
                .font(.system(size: 12))
                .foregroundStyle(subtleInk)
                .fixedSize(horizontal: false, vertical: true)
            Text("实验性帧调度限制，不修改游戏原始帧率。选择后重新进入游戏生效。")
                .font(.system(size: 11))
                .foregroundStyle(subtleInk.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.86), in: RoundedRectangle(cornerRadius: 19))
        .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(blue.opacity(0.10), lineWidth: 1))
    }

    private var compatibilityPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $compatibilityMode) {
                Label("兼容性省资源模式", systemImage: "leaf")
                    .font(.system(size: 15, weight: .semibold))
            }
            .tint(green)
            Text("默认关闭，保留原画质。开启后降低 Ruffle 抗锯齿级别，并对小型背包图标进行短时缓存，适合少数容易发热或网页崩溃的设备；不改变 GPU 后端、地图和触控坐标。")
                .font(.system(size: 12))
                .foregroundStyle(subtleInk)
                .fixedSize(horizontal: false, vertical: true)
            Text("切换后下一次进入游戏生效，原本的画质选择会保留。")
                .font(.system(size: 11))
                .foregroundStyle(subtleInk)
        }
        .padding(15)
        .background(.white.opacity(0.86), in: RoundedRectangle(cornerRadius: 18))
    }

    private var qualityPicker: some View {
        let current = GameQualityPreset(rawValue: qualityPreset) ?? .balanced
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(blue)
                Text("游戏画质")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ink)
                Spacer()
                Text(current.title + "模式")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(blue)
            }
            HStack(spacing: 5) {
                ForEach(GameQualityPreset.allCases) { option in
                    let isSelected = qualityPreset == option.rawValue
                    Button {
                        qualityPreset = option.rawValue
                    } label: {
                        Text(option.title)
                            .font(.system(size: 14, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Color.white : ink)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isSelected ? blue : Color.white)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("游戏画质：" + option.title)
                    .accessibilityValue(isSelected ? "已选择" : "未选择")
                }
            }
            .padding(5)
            .background(Color(red: 0.91, green: 0.93, blue: 0.96),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            Text(current.detail)
                .font(.system(size: 12))
                .foregroundStyle(subtleInk)
                .fixedSize(horizontal: false, vertical: true)
            Text("进入游戏时生效 · 自动记住上次选择")
                .font(.system(size: 11))
                .foregroundStyle(subtleInk.opacity(0.85))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.86), in: RoundedRectangle(cornerRadius: 19))
        .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(blue.opacity(0.10), lineWidth: 1))
    }

    private var importButton: some View {
        Button {
            LaunchDiagnostics.log("[1.11-T01] 用户点击导入美化包")
            showingPicker = true
        } label: {
            Label("导入美化包", systemImage: "square.and.arrow.down.fill")
                .font(.system(size: 17, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 58)
                .foregroundStyle(.white)
                .background(
                    LinearGradient(colors: [blue, Color(red: 0.25, green: 0.56, blue: 0.98)],
                                   startPoint: .leading, endPoint: .trailing),
                    in: RoundedRectangle(cornerRadius: 17, style: .continuous)
                )
        }
        .disabled(launcher.isImporting || launcher.isClearing)
        .buttonStyle(.plain)
    }

    private var clearButton: some View {
        Button { showingClearConfirmation = true } label: {
            Label("清除美化包", systemImage: "trash")
                .font(.system(size: 17, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 58)
                .foregroundStyle(red)
                .background(red.opacity(0.08), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(red.opacity(0.18), lineWidth: 1))
        }
        .disabled(launcher.isImporting || launcher.isClearing || !launcher.hasInstalledPackage)
        .buttonStyle(.plain)
    }
}

struct GameView: View {
    let root: URL
    let entry: String
    var cloudMode: Bool = false
    let close: () -> Void
    @State private var server: GameServer?
    @State private var errorText: String?
    @State private var reloadGeneration = 0
    @State private var showingCacheConfirmation = false
    @State private var isClearingWebCache = false
    @State private var toolsExpanded = false
    @State private var toolMenuGeneration = 0
    @State private var controlGeneration = 0
    @State private var controlAction = ""
    @State private var virtualMouseEnabled = false
    @State private var fpsEnabled = false
    // Saved across WebView reloads; off by default for normal click speed.
    @AppStorage("shiguang.delayedTap103") private var delayedTapEnabled = false

    // Two non-destructive game controls inspired by the compact xin计划 UI.
    // The underlying .srom remains in Application Support/Game at all times.
    var body: some View {
        GeometryReader { lockedGeometry in
            ZStack {
            Color.black.ignoresSafeArea()
            if isClearingWebCache {
                ProgressView("正在清理网页缓存…")
                    .foregroundStyle(.white)
                    .tint(.white)
            } else if let server, let url = server.playURL(for: entry) {
                GameWebView(url: url, controlGeneration: controlGeneration,
                            controlAction: controlAction, delayedTapEnabled: delayedTapEnabled,
                            onStatus: { message in
                    LaunchDiagnostics.log("网页状态：" + message)
                }, onError: { message in
                    errorText = message
                    LaunchDiagnostics.log("网页错误：" + message)
                })
                .id(reloadGeneration) // recreate WKWebView and Flash, leave HTTP service/resources intact
                .frame(width: lockedGeometry.size.width, height: lockedGeometry.size.height)
            } else if let errorText {
                Text(errorText).foregroundStyle(.white).padding(24)
            } else {
                ProgressView("正在启动…").tint(.white)
            }

            // Preserve the entire viewport for the game. Controls float above it.
            VStack {
                HStack(alignment: .top) {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(Color.black.opacity(0.82))
                            .frame(width: 48, height: 48)
                            .background(.white.opacity(0.94), in: Circle())
                            .shadow(color: .black.opacity(0.18), radius: 9, y: 3)
                    }
                    .accessibilityLabel("返回启动器")
                    Spacer()
                    // Fold the iPad utilities into one compact dropdown.
                    VStack(alignment: .trailing, spacing: 9) {
                        Button(action: toggleToolMenu) {
                            Image(systemName: toolsExpanded ? "xmark" : "ellipsis")
                                .font(.system(size: 21, weight: .bold))
                                .foregroundStyle(Color(red: 0.12, green: 0.35, blue: 0.66))
                                .frame(width: 46, height: 46)
                                .background(.white.opacity(0.9), in: Circle())
                                .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
                        }
                        .accessibilityLabel(toolsExpanded ? "收起游戏工具" : "展开游戏工具")
                        if toolsExpanded {
                            ScrollView(.vertical) {
                              LazyVGrid(columns: [GridItem(.flexible(), spacing: 4),
                                                  GridItem(.flexible(), spacing: 4)], spacing: 3) {
                                gameTool("keyboard", "输入键盘") {
                                    sendControl("toggleKeyboard")
                                }
                                gameTool("cursorarrow", virtualMouseEnabled ? "关闭精准鼠标" : "精准鼠标") {
                                    virtualMouseEnabled.toggle()
                                    sendControl(virtualMouseEnabled ? "enableMouse" : "disableMouse")
                                }
                                if virtualMouseEnabled {
                                    gameTool("crosshair", "准星归中") {
                                        sendControl("resetCursor")
                                    }
                                    gameTool("gauge", "切换鼠标速度") {
                                        sendControl("cycleSpeed")
                                    }
                                }
                                gameTool(delayedTapEnabled ? "checkmark.circle.fill" : "hand.tap",
                                         delayedTapEnabled ? "触屏延迟：开" : "触屏延迟：关") {
                                    delayedTapEnabled.toggle()
                                    LaunchDiagnostics.log("[触控辅助] 手指直接点按及精准鼠标延迟抬起：" + (delayedTapEnabled ? "开启" : "关闭"))
                                }
                                gameTool("speedometer", fpsEnabled ? "隐藏刷新率" : "显示刷新率") {
                                    fpsEnabled.toggle()
                                    sendControl("toggleFPS")
                                }
                                gameTool("arrow.clockwise", "刷新游戏") {
                                    collapseToolMenu()
                                    reloadGame()
                                }
                                .disabled(server == nil || isClearingWebCache)
                                gameTool("trash", "清理缓存") {
                                    collapseToolMenu()
                                    showingCacheConfirmation = true
                                }
                                .disabled(isClearingWebCache)
                            }
                              .padding(8)
                            }
                            .frame(width: 214)
                            .frame(maxHeight: max(110, min(194, lockedGeometry.size.height - 92)))
                            .background(.white.opacity(0.95), in: RoundedRectangle(cornerRadius: 15))
                            .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
                        }
                    }
                    // Avoid animating the WebView layout when opening tools.
                }
                .padding(.top, 14)
                Spacer(minLength: 12)
            }
            .padding(.horizontal, 18)

            if let errorText {
                VStack {
                    Spacer()
                    VStack(alignment: .leading, spacing: 10) {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .textSelection(.enabled)
                        ShareLink(item: LaunchDiagnostics.logURL) {
                            Label("导出故障日志", systemImage: "square.and.arrow.up")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        if server != nil && !isClearingWebCache {
                            Button("重新加载游戏") { reloadGame() }
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.white, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.red.opacity(0.88), in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 18)
                        .padding(.bottom, 57)
                }
            }
            }
            .frame(width: lockedGeometry.size.width, height: lockedGeometry.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .confirmationDialog("清理游戏网页缓存？", isPresented: $showingCacheConfirmation,
                            titleVisibility: .visible) {
            Button("清理网页缓存并刷新游戏", role: .destructive) { clearWebCache() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清理本应用 WebKit 的网页磁盘及内存缓存，不删除美化包、已安装游戏资源、账号数据或保存的 diagnostics.txt。")
        }
        .task {
            LaunchDiagnostics.log("进入游戏：\(entry)")
            do {
                if cloudMode {
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                }
                let actualSWF = root.appendingPathComponent(entry)
                guard cloudMode || FileManager.default.fileExists(atPath: actualSWF.path) else {
                    errorText = "已安装目录中没有找到游戏入口：\(entry)。请返回首页查看资源检查，再提供 diagnostics.txt。"
                    LaunchDiagnostics.log("游戏启动前检查失败：\(actualSWF.path) 不存在")
                    return
                }
                let entryFolder = (entry as NSString).deletingLastPathComponent
                let candidate = root.appendingPathComponent(entryFolder, isDirectory: true)
                let packagedWebApp = cloudMode || FileManager.default.fileExists(
                    atPath: candidate.appendingPathComponent("index.html").path
                )
                LaunchDiagnostics.log("网页根目录：\(packagedWebApp ? candidate.path : root.path)；原网页模式：\(packagedWebApp)")
                let service = try GameServer(root: packagedWebApp ? candidate : root,
                                             packagedWebApp: packagedWebApp, cloudMode: cloudMode)
                for _ in 0..<100 {
                    if let reason = service.startError ?? service.bridgeError {
                        errorText = reason
                        LaunchDiagnostics.log("游戏启动失败：" + reason)
                        return
                    }
                    if service.playURL(for: entry) != nil {
                        if Task.isCancelled { service.leaveGame(); return }
                        server = service
                        LaunchDiagnostics.log("本地资源服务就绪：\(service.playURL(for: entry)?.absoluteString ?? "未知 URL")")
                        return
                    }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                errorText = "本地资源服务或 WebSocket 代理启动超时（HTTP: 18765–18769 / WebSocket: 32973）。请提供错误截图。"
                LaunchDiagnostics.log("游戏启动失败：" + (errorText ?? "未知超时"))
            }
            catch {
                errorText = "本地服务创建失败：\(error.localizedDescription)；请检查 Network 框架监听器参数。"
                LaunchDiagnostics.log("本地服务创建失败：" + error.localizedDescription)
            }
        }
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { _ in
            guard server != nil else { return }
            LaunchDiagnostics.log("[1.09定时采样] " + NativeMemoryProbe.report() + "；" + BattleLoadTrace.shared.summary())
        }
        .onDisappear {
            server?.leaveGame()
            server = nil
        }
    }

    private func gameTool(_ icon: String, _ label: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(red: 0.13, green: 0.29, blue: 0.48))
                .lineLimit(2)
                .minimumScaleFactor(0.82)
                .frame(maxWidth: .infinity, minHeight: 42, alignment: .center)
                .padding(.horizontal, 3)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func sendControl(_ action: String) {
        guard server != nil else { return }
        controlAction = action
        controlGeneration += 1
        LaunchDiagnostics.log("[触控辅助] 调用：" + action)
        collapseToolMenu()
    }

    private func toggleToolMenu() {
        toolMenuGeneration += 1
        toolsExpanded.toggle()
        guard toolsExpanded else { return }
        let generation = toolMenuGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            guard toolsExpanded && toolMenuGeneration == generation else { return }
            withAnimation(.easeInOut(duration: 0.18)) { toolsExpanded = false }
        }
    }

    private func collapseToolMenu() {
        toolMenuGeneration += 1
        withAnimation(.easeInOut(duration: 0.18)) { toolsExpanded = false }
    }

    private func reloadGame() {
        guard server != nil && !isClearingWebCache else { return }
        errorText = nil
        virtualMouseEnabled = false
        fpsEnabled = false
        reloadGeneration += 1
        LaunchDiagnostics.log("[游戏控制] 用户点击刷新游戏：重建 WKWebView，保留 .srom 资源和本地 HTTP 服务")
    }

    private func clearWebCache() {
        guard !isClearingWebCache else { return }
        isClearingWebCache = true
        errorText = nil
        virtualMouseEnabled = false
        LaunchDiagnostics.log("[游戏控制] 用户确认清理 WebKit 网页缓存：不会删除 Application Support/Game")
        // Avoid allWebsiteDataTypes(): cookies, localStorage and saved login data are NOT removed.
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
            DispatchQueue.main.async {
                self.isClearingWebCache = false
                self.reloadGeneration += 1
                LaunchDiagnostics.log("[游戏控制] WebKit 内存/磁盘缓存清理完成，已重建 WKWebView；已安装游戏资源未受影响")
            }
        }
    }
}

struct GameWebView: UIViewRepresentable {
    let url: URL
    let controlGeneration: Int
    let controlAction: String
    let delayedTapEnabled: Bool
    let onStatus: (String) -> Void
    let onError: (String) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        // Test-only: reduce Ruffle's backing-store scaling on Retina displays.
        // Preserve CSS viewport and pointer coordinates; failure is logged.
        let dprCapScript = """
        (function () {
          var original = window.devicePixelRatio || 1;
          window.__shiguangNativeDPR = original;
          try {
            var capped = Math.min(original, 1.5);
            Object.defineProperty(window, "devicePixelRatio", {
              configurable: true,
              get: function () { return capped; }
            });
          } catch (error) {
            window.__shiguangDPRCapError = String(error).slice(0, 120);
          }
          window.__shiguangEffectiveDPR = window.devicePixelRatio || 1;
        })();
        """
        configuration.userContentController.addUserScript(WKUserScript(
            source: dprCapScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.add(context.coordinator, name: "gameDiagnostics")
        // Read-only graphics and main-thread responsiveness diagnostics. Do
        // not intercept WebGL getContext, free live Flash objects, or modify
        // the game's own timers; record observations at low frequency.
        let battleLifecycleProbe = #"""
        (function(){
          var lastTick=Date.now(), observed = new WeakSet();
          function log(s){try{window.webkit.messageHandlers.gameDiagnostics.postMessage("诊断："+s);}catch(_e){}}
          function sample(){
            var now=Date.now(), delay=now-lastTick;
            lastTick=now;
            var p=document.querySelector('ruffle-player,ruffle-object,ruffle-embed');
            var roots=[document];
            if(p&&p.shadowRoot)roots.push(p.shadowRoot);
            var canvases=[];
            roots.forEach(function(root){
              try{Array.prototype.forEach.call(root.querySelectorAll('canvas'),function(c){canvases.push(c);});}catch(_e){}
            });
            var maxPixels=0, largest="";
            canvases.forEach(function(c){
              var pixels=(c.width||0)*(c.height||0);
              if(pixels>maxPixels){maxPixels=pixels;largest=String(c.width)+"x"+String(c.height);}
              if(!observed.has(c)){
                observed.add(c);
                c.addEventListener("webglcontextlost",function(){log("WebGL context lost（仅观测，不阻止默认行为）");});
                c.addEventListener("webglcontextrestored",function(){log("WebGL context restored");});
              }
            });
            var api="不可用",movie="未知";
            try{
              var r=p&&typeof p.ruffle==="function"?p.ruffle():p;
              if(r){api=String(r.readyState);movie=String(r.isPlaying);}
            }catch(_e){}
            log("WebKit JS心跳；可见性="+document.visibilityState+"；画布数量="+canvases.length+
                "；最大画布="+(largest||"未知")+"；估计像素="+maxPixels+
                "；播放器readyState="+api+"，isPlaying="+movie+
                "；心跳间隔="+Math.round(delay/1000)+"秒（Safari后台可能节流）");
          }
          window.addEventListener("DOMContentLoaded",function(){
            lastTick=Date.now();
            setInterval(sample,15000);
          });
        })();
        """#
        configuration.userContentController.addUserScript(
            WKUserScript(source: battleLifecycleProbe, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        let diagnostics = #"""
            (function () {
              function report(message) {
                try { window.webkit.messageHandlers.gameDiagnostics.postMessage(message); } catch (_) {}
              }
              function status(message) { report('状态：' + message); }
              function fail(message) { report('错误：' + message); }
              // Forward a bounded subset of Ruffle warnings/errors to the shared log.
              // This is a diagnostic build; do not forward arbitrary console messages.
              var consoleCount = 0;
              ['warn', 'error'].forEach(function (level) {
                var original = console[level];
                console[level] = function () {
                  if (consoleCount < 60) {
                    var detail = Array.prototype.slice.call(arguments, 0, 4).map(function (value) {
                      try { return String(value).slice(0, 240); } catch (_) { return '[不可显示]'; }
                    }).join(' ');
                    if (/ruffle|avm2|flash|stub|wasm|error|failed|unsupported|exception|bytearray|loader|pvm|version|zlib|inflate|uncompress|警告|失败/i.test(detail)) {
                      consoleCount++;
                      report('运行日志[' + level + ']：' + detail.slice(0, 420));
                    }
                  }
                  return original.apply(console, arguments);
                };
              });
              // Capture Flash trace with bounded output. Observe document rather
              // than documentElement because this script runs at document start.
              var traceCount = 0, traceObserver = null, traceTimer = null, traceAttached = false;
              function attachFlashTrace() {
                if (traceAttached) return;
                var node = document.querySelector('ruffle-player,ruffle-object,ruffle-embed');
                if (!node || node.__shiguangTraceInstalled) return;
                try {
                  var player = typeof node.ruffle === 'function' ? node.ruffle() : node;
                  if (!player || !('traceObserver' in player)) return;
                  player.traceObserver = function (value) {
                    if (++traceCount > 120) return;
                    var line = String(value || '').slice(0, 380);
                    if (/password|passwd|token|session|cookie|authorization|账号|密码|密钥/i.test(line)) return;
                    report('Flash trace：' + line);
                  };
                  node.__shiguangTraceInstalled = true;
                  traceAttached = true;
                  // Diagnostics must not watch the entire DOM for the rest
                  // of a long game session after the player is available.
                  if (traceObserver) { traceObserver.disconnect(); traceObserver = null; }
                  if (traceTimer !== null) { clearInterval(traceTimer); traceTimer = null; }
                  report('状态：Flash trace 已接入');
                } catch (err) {
                  report('状态：Flash trace 监听错误：' + String(err).slice(0, 120));
                }
              }
              traceObserver = new MutationObserver(attachFlashTrace);
              traceObserver.observe(document, { childList: true, subtree: true });
              var traceChecks = 0;
              traceTimer = setInterval(function () {
                attachFlashTrace();
                if (++traceChecks >= 120) {
                  clearInterval(traceTimer); traceTimer = null;
                  if (traceObserver) { traceObserver.disconnect(); traceObserver = null; }
                }
              }, 500);
              // Observe Ruffle runtime progress without collecting packets or credentials.
              function reportPlayerState(label) {
                var node = document.querySelector('ruffle-player,ruffle-object,ruffle-embed');
                if (!node) { status(label + '：未找到 Ruffle 播放器'); return; }
                try {
                  var player = typeof node.ruffle === 'function' ? node.ruffle() : node;
                  var state = player ? String(player.readyState) : '无 API';
                  var playing = player ? String(player.isPlaying) : '未知';
                  var suspended = player && 'suspended' in player ? String(player.suspended) : '未知';
                  status(label + '：readyState=' + state + ' isPlaying=' + playing + ' suspended=' + suspended);
                } catch(e) { fail(label + '：Ruffle 状态读取失败：' + String(e).slice(0, 130)); }
              }
              window.addEventListener('DOMContentLoaded', function () {
                status('1.09 Nightly 修正版：原生DPR=' + String(window.__shiguangNativeDPR || '?')
                  + '，实际DPR=' + String(window.devicePixelRatio || '?')
                  + '，覆盖状态=' + (window.__shiguangDPRCapError || '正常'));
                setTimeout(function () { reportPlayerState('启动5秒'); }, 5000);
                setTimeout(function () { reportPlayerState('启动20秒'); }, 20000);
                // Verify the actual Ruffle host position on iPad: this catches
                // future layout regressions without reading any game/account data.
                setTimeout(function () {
                  var host = document.querySelector('ruffle-object,ruffle-player,ruffle-embed,object[data$=".swf"]');
                  if (!host) { status('布局检查：未找到游戏画布'); return; }
                  var rect = host.getBoundingClientRect();
                  var vw = window.innerWidth, vh = window.innerHeight;
                  var cx = rect.left + rect.width / 2, cy = rect.top + rect.height / 2;
                  status('布局检查：画面=' + Math.round(rect.width) + '×' + Math.round(rect.height) +
                    '；中心=' + Math.round(cx) + ',' + Math.round(cy) +
                    '；屏幕=' + vw + '×' + vh +
                    '；偏移=' + Math.round(cx - vw/2) + ',' + Math.round(cy - vh/2));
                }, 8000);
              });
              window.addEventListener('error', function (event) {
                if (event.message) fail('网页脚本错误：' + event.message);
                else if (event.target && (event.target.src || event.target.href))
                  fail('资源加载失败：' + (event.target.src || event.target.href));
              }, true);
              window.addEventListener('unhandledrejection', function (event) {
                fail('网页执行失败：' + String(event.reason));
              });
              window.addEventListener('DOMContentLoaded', function () {
                status('HTML 已加载，等待游戏脚本与 Flash…');
                if (window.location.pathname === '/') {
                  var resourcePaths = ['/assets/index.js', '/Client.swf', '/ruffle/ruffle.js', '/config/doorConfig.xml', '/config/dll.xml', '/resource/main_resource.swf', '/config/ServerR.xml', '/login/Login.swf', '/version.swf'];
                  function checkResourcePaths() {
                    resourcePaths.forEach(function (path) {
                      fetch(path, { method: 'HEAD', cache: 'no-store' })
                        .then(function (response) { report('资源检测：' + path + ' → HTTP ' + response.status); })
                        .catch(function (error) { fail('资源请求失败：' + path + '；' + String(error)); });
                    });
                  }
                  fetch('/assets/index.js', { method: 'GET', cache: 'no-store' })
                    .then(function (response) {
                      if (!response.ok) throw new Error('HTTP ' + response.status);
                      return response.text();
                    })
                    .then(function (source) {
                      var match = source.match(/["']([^"']+\\.wasm(?:\\?[^"']*)?)["']/i);
                      if (match) {
                        var wasmPath = match[1].split(/[?#]/)[0];
                        if (wasmPath.indexOf('/') !== 0) {
                          if (wasmPath.indexOf('./') === 0) wasmPath = '/assets/' + wasmPath.slice(2);
                          else if (wasmPath.indexOf('assets/') === 0) wasmPath = '/' + wasmPath;
                          else wasmPath = '/assets/' + wasmPath;
                        }
                        resourcePaths.splice(1, 0, wasmPath);
                      } else {
                        status('资源诊断：未能从 assets/index.js 识别 WASM 路径');
                      }
                      checkResourcePaths();
                    })
                    .catch(function (error) {
                      fail('WASM 路径识别失败：' + String(error));
                      checkResourcePaths();
                    });
                }
                var checks = 0, previous = '';
                var timer = setInterval(function () {
                  var ruffle = !!window.RufflePlayer;
                  var player = document.querySelector('ruffle-player,ruffle-object,ruffle-embed');
                  var swf = document.querySelector('object[data$=".swf"],embed[src$=".swf"]');
                  var video = document.querySelector('video[src$="/video.mp4"]');
                  var summary = 'Ruffle=' + (ruffle ? '已载入' : '未载入') +
                    '；Flash=' + (player ? '已接管' : (swf ? '待接管' : '未创建')) +
                    '；启动遮罩=' + (video ? '存在' : '已关闭');
                  if (summary !== previous) { status(summary); previous = summary; }
                  if (++checks >= 15) {
                    clearInterval(timer);
                    if (!player && swf) fail('检测到 Flash 对象，但 Ruffle 未接管；请查看游戏启动日志。');
                  }
                }, 1000);
              });
            })();
            """#
        configuration.userContentController.addUserScript(
            WKUserScript(source: diagnostics, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        // Make the choice available before Ruffle's asynchronous startup.
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.__shiguangDelayedTapChoice = \(delayedTapEnabled ? "true" : "false");",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        context.coordinator.lastControlGeneration = controlGeneration
        context.coordinator.lastDelayedTapEnabled = delayedTapEnabled
        webView.navigationDelegate = context.coordinator
        // Opaque backing matches the always-black Flash stage and avoids
        // an unnecessary transparent layer during long GPU-heavy sessions.
        webView.isOpaque = true
        webView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastDelayedTapEnabled != delayedTapEnabled {
            context.coordinator.lastDelayedTapEnabled = delayedTapEnabled
            let value = delayedTapEnabled ? "true" : "false"
            webView.evaluateJavaScript(
                "window.__shiguangDelayedTapChoice=\(value); window.ShiguangControls && window.ShiguangControls.setDelayedTap(\(value));"
            ) { _, error in
                if let error { LaunchDiagnostics.log("[触控辅助] 延迟点按设置异常：" + error.localizedDescription) }
            }
        }
        guard context.coordinator.lastControlGeneration != controlGeneration else { return }
        context.coordinator.lastControlGeneration = controlGeneration
        let allowed = ["toggleKeyboard", "enableMouse", "disableMouse",
                       "resetCursor", "cycleSpeed", "toggleFPS"]
        guard allowed.contains(controlAction) else { return }
        let js = "window.ShiguangControls && window.ShiguangControls." + controlAction + "()"
        webView.evaluateJavaScript(js) { _, error in
            if let error {
                LaunchDiagnostics.log("[触控辅助] 指令执行异常：" + error.localizedDescription)
            }
        }
    }
    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "gameDiagnostics")
    }
    func makeCoordinator() -> Coordinator {
        Coordinator(onStatus: onStatus, onError: onError)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastControlGeneration = 0
        var lastDelayedTapEnabled = false
        private var navigationCount = 0
        let onStatus: (String) -> Void
        let onError: (String) -> Void
        init(onStatus: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onStatus = onStatus
            self.onError = onError
        }
        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let details = message.body as? String else { return }
            if details.hasPrefix("诊断：") {
                // Keep heartbeat out of SwiftUI state updates; persist for the
                // abrupt WKWebView termination case even if UI is unresponsive.
                LaunchDiagnostics.log("[1.09网页探针] " + String(details.dropFirst(3)))
            }
            else if details.hasPrefix("状态：") { onStatus(String(details.dropFirst(3))) }
            else if details.hasPrefix("错误：") { onError(String(details.dropFirst(3))) }
            else { onStatus(details) }
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.targetFrame?.isMainFrame == true {
                let path = navigationAction.request.url?.path ?? "未知"
                LaunchDiagnostics.log("[页面生命周期] 主框架请求：\(path)，方式=\(navigationAction.navigationType.rawValue)")
            }
            decisionHandler(.allow)
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            navigationCount += 1
            let path = webView.url?.path ?? "未知"
            LaunchDiagnostics.log("[页面生命周期] 主框架开始第\(navigationCount)次导航：\(path)")
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            LaunchDiagnostics.log("[1.09崩溃快照] " + NativeMemoryProbe.report() + "；" + BattleLoadTrace.shared.summary() + "；最近关键资源：" + BattleLoadTrace.shared.snapshot())
            LaunchDiagnostics.log("[严重诊断] WebKit 内容进程终止，已保留资源与诊断日志；需要手动刷新")
            onError("游戏网页进程已终止，可能存在内存压力或渲染异常。请点「重新加载游戏」重试，并导出 diagnostics.txt 排查。")
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let value = lastDelayedTapEnabled ? "true" : "false"
            webView.evaluateJavaScript("window.__shiguangDelayedTapChoice=\(value); window.ShiguangControls && window.ShiguangControls.setDelayedTap(\(value));") { _, _ in }
            LaunchDiagnostics.log("[页面生命周期] 主框架完成第\(navigationCount)次导航：\(webView.url?.path ?? "未知")")
            onStatus("网页主文档已打开，检查启动脚本与服务响应…")
            webView.evaluateJavaScript("({title:document.title,body:(document.body?.innerText||'').slice(0,180), scripts:[...document.scripts].map(s=>s.getAttribute('src')).filter(Boolean).slice(0,8), ruffle:!!window.RufflePlayer})") { [weak self] result, error in
                if let error {
                    self?.onError("网页状态读取失败：" + error.localizedDescription)
                } else if let data = result as? [String: Any] {
                    self?.onStatus("页面诊断：" + String(describing: data))
                    if let body = data["body"] as? String, body.contains("Invalid entry") || body.contains("游戏资源入口不存在") {
                        self?.onError("加载到错误页面，而不是游戏：" + body)
                    }
                }
            }
        }
        private func reportNavigationError(_ error: Error, webView: WKWebView) {
            let nsError = error as NSError
            let requestURL = (nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
                ?? webView.url?.absoluteString ?? "未知地址"
            onError("网页加载失败 [\(nsError.domain):\(nsError.code)] \(nsError.localizedDescription)\n请求地址：\(requestURL)")
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            reportNavigationError(error, webView: webView)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            reportNavigationError(error, webView: webView)
        }
    }
}


// MARK: - Mutable endpoint settings (no IPA rebuild for future migrations)
private struct RuntimeServerSettingsSheet: View {
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var loginAddress = RuntimeServerSettings.storedLogin?.address ?? ""
    @State private var resourceAddress = RuntimeServerSettings.storedResourceBaseURL?.absoluteString ?? ""
    @State private var errorText: String?
    @State private var showClearCacheConfirmation = false
    @State private var cacheMessage: String?
    @State private var testingResourceConnection = false
    @State private var resourceConnectionResult: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("原版模式服务器（云端模式不受此设置影响）") {
                    TextField("请输入游戏服 IP:端口", text: $loginAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section("原版模式资源服务器（底包热更新）") {
                    TextField("http://服务器IP:端口/", text: $resourceAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Text("导入底包后尝试获取远端版本清单；对有 SHA-256 校验的变更文件增量缓存。若无清单，则只按需补齐缺失资源，绝不盲目覆盖已有底包文件。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(testingResourceConnection ? "正在测试连接…" : "测试连接") {
                        let address = resourceAddress
                        testingResourceConnection = true
                        resourceConnectionResult = nil
                        Task {
                            let result = await RuntimeServerSettings.testResourceConnection(address)
                            await MainActor.run {
                                testingResourceConnection = false
                                resourceConnectionResult = result
                            }
                        }
                    }
                    .disabled(testingResourceConnection || resourceAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let resourceConnectionResult {
                        Text(resourceConnectionResult)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                Section {
                    Button("清除已下载的热更新缓存", role: .destructive) {
                        showClearCacheConfirmation = true
                    }
                    if let cacheMessage { Text(cacheMessage).font(.footnote) }
                } footer: {
                    Text("设置只保存在本机。点击保存后，退出并重新进入游戏生效；不会修改已导入的底包或手机补丁。")
                }
            }
            .navigationTitle("服务器设置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let issue = RuntimeServerSettings.save(loginAddress: loginAddress,
                                                                  resourceAddress: resourceAddress) {
                            errorText = issue
                        } else {
                            LaunchDiagnostics.log("[服务器设置] 游戏服与资源服已保存；下次进入游戏生效")
                            onSaved()
                            dismiss()
                        }
                    }
                }
            }
            .alert("配置无效", isPresented: Binding(
                get: { errorText != nil }, set: { if !$0 { errorText = nil } }
            )) {
                Button("确定", role: .cancel) { errorText = nil }
            } message: { Text(errorText ?? "") }
            .confirmationDialog("清除本机所有热更新缓存？", isPresented: $showClearCacheConfirmation) {
                Button("清除缓存", role: .destructive) {
                    do {
                        try ResourceHotUpdater.clearAllCachedResources()
                        cacheMessage = "热更新缓存已清理。原始资源包不受影响。"
                    } catch { cacheMessage = "清理失败：\(error.localizedDescription)" }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }
}


// JEER year profiles deliberately require the actual endpoint for each year.
// The mobile launcher cannot switch a desktop server's active year remotely.
private struct CloudYearSettingsSheet: View {
    let slot: Int
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var login: String
    @State private var resource: String
    @State private var port: String
    @State private var errorText = ""
    init(slot: Int, onSaved: @escaping () -> Void) {
        self.slot = slot
        self.onSaved = onSaved
        _name = State(initialValue: RuntimeServerSettings.cloudName(slot))
        _login = State(initialValue: RuntimeServerSettings.cloudLoginAddress(slot))
        _resource = State(initialValue: RuntimeServerSettings.cloudResourceAddress(slot))
        _port = State(initialValue: RuntimeServerSettings.cloudGamePortText(slot))
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("年份配置") {
                    TextField("年份名称，例如 2009–2010", text: $name)
                    TextField("登录服 IPv4:端口", text: $login)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    TextField("资源服 http://IP:端口/路径/", text: $resource)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    TextField("游戏频道端口", text: $port).keyboardType(.numberPad)
                    Text("请使用该年份真实的服务器入口；若服务端一次只运行一个年份，需要先在电脑端切换或独立部署。App 不会远程改变服务端年份。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
            }
            .navigationTitle("JEER 年份设置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let issue = RuntimeServerSettings.saveCloud(slot: slot, name: name, loginAddress: login, resourceAddress: resource, gamePort: port) {
                            errorText = issue
                        } else { onSaved(); dismiss() }
                    }
                }
            }
        }
    }
}
