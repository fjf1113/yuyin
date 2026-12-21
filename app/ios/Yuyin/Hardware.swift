import SceneKit
import SwiftUI
import WatchConnectivity

/// 声音从哪来。传输这一层是：硬件 → 手机 → 家里的电脑。
/// 现在能录的只有吊坠；Apple Watch 先能选、能看，录音适配后面做。
enum Hardware: String, CaseIterable, Identifiable {
    case pendant, watch
    var id: String { rawValue }
    var name: String { self == .pendant ? String(localized: "吊坠 DevKit 1") : "Apple Watch" }
    var title: String { self == .pendant ? String(localized: "Molo DevKit 1") : String(localized: "Molo Watch") }          // 首页左上的大字
    var icon: String { self == .pendant ? "dot.radiowaves.left.and.right" : "applewatch" }
    var records: Bool { self == .pendant }                                           // 现在能不能录音
    /// 首页显示哪个硬件（设置 → 硬件 里选，或在首页右上角切）。
    static var shown: Hardware { Hardware(rawValue: UserDefaults.standard.string(forKey: "hardware") ?? "") ?? .pendant }
}

/// 这台手机有没有配着 Apple Watch。只看配对状态，不往手表传任何东西。
final class WatchLink: NSObject, ObservableObject, WCSessionDelegate {
    enum State { case checking, unsupported, notPaired, paired }
    static let shared = WatchLink()
    @Published var state: State = .checking

    var text: String {
        switch state {
        case .checking: return String(localized: "正在看有没有手表…")
        case .unsupported: return String(localized: "这台设备配不了 Apple Watch")
        case .notPaired: return String(localized: "这台手机还没配对 Apple Watch")
        case .paired: return String(localized: "已和这台手机配对")
        }
    }

    func start() {
        guard WCSession.isSupported() else { state = .unsupported; return }
        guard WCSession.default.delegate == nil else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }
    private func read(_ s: WCSession) { DispatchQueue.main.async { self.state = s.isPaired ? .paired : .notPaired } }
    func session(_ s: WCSession, activationDidCompleteWith st: WCSessionActivationState, error: Error?) { read(s) }
    func sessionWatchStateDidChange(_ s: WCSession) { read(s) }
    func sessionDidBecomeInactive(_ s: WCSession) {}
    func sessionDidDeactivate(_ s: WCSession) { s.activate() }
}

// MARK: 首页上的 3D 手表

/// 用几何体现搭的一块 Apple Watch 表壳（不带表带，也不带任何外部模型文件）。手指拖着转；不碰它时自己慢慢左右摆。
struct Watch3D: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.backgroundColor = .clear
        v.isOpaque = false
        v.antialiasingMode = .multisampling4X
        let (scene, watch, sway) = WatchScene.make()
        v.scene = scene
        context.coordinator.watch = watch
        context.coordinator.sway = sway
        if let y = Config.arg("-yaw") {                              // 截图用：-yaw 弧度 [-pitch 弧度]，停在这个角度不动
            sway.removeAllActions(); sway.eulerAngles.y = 0; sway.parent?.removeAllActions()
            watch.eulerAngles = SCNVector3(Float(Config.arg("-pitch") ?? 0), Float(y), 0)
            context.coordinator.sway = nil
        }
        v.addGestureRecognizer(UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:))))
        return v
    }
    func updateUIView(_ v: SCNView, context: Context) {}

    final class Coordinator: NSObject {
        var watch: SCNNode?, sway: SCNNode?
        private var yaw: Float = 0, pitch: Float = 0
        @objc func pan(_ g: UIPanGestureRecognizer) {
            guard let watch, let view = g.view else { return }
            if g.state == .began {                                   // 一碰就停下自己摆，把当前的角度接过来
                if let s = sway { yaw = s.presentation.eulerAngles.y; s.removeAllActions(); s.eulerAngles.y = 0; self.sway = nil }
            }
            let d = g.translation(in: view)
            g.setTranslation(.zero, in: view)
            yaw += Float(d.x) * 0.011
            pitch = max(-1.2, min(1.2, pitch + Float(d.y) * 0.011))
            watch.eulerAngles = SCNVector3(pitch, yaw, 0)
        }
    }
}

enum WatchScene {
    // 尺寸照官方规格（46 毫米款）：高 46、宽 39、厚 9.7 毫米；屏幕 416 × 496 像素。场景里 1 个单位 = 1 毫米。
    private static let W: CGFloat = 39, H: CGFloat = 46, corner: CGFloat = 11.5
    private static let backDepth: CGFloat = 6.3, glassDepth: CGFloat = 3.4          // 后半是铝，前半整块是玻璃

    private static func material(_ color: UIColor, metal: CGFloat, rough: CGFloat) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = color
        m.metalness.contents = metal
        m.roughness.contents = rough
        return m
    }

    /// 黑玻璃。照物理算，四周一亮玻璃就发灰，所以不用环境反射：纯黑的底 + 灯打出来的高光 + 一道很淡的反光。
    private static func glassMaterial() -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .blinn
        m.diffuse.contents = UIColor(white: 0.0, alpha: 1)
        m.specular.contents = UIColor(white: 0.9, alpha: 1)
        m.shininess = 80
        let size = CGSize(width: 256, height: 256)
        m.reflective.contents = UIGraphicsImageRenderer(size: size).image { ctx in       // 球面反光图：左上一道斜的亮
            UIColor.black.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            let g = ctx.cgContext
            g.translateBy(x: 96, y: 84); g.rotate(by: -0.5)
            g.setShadow(offset: .zero, blur: 28, color: UIColor.white.cgColor)
            UIColor(white: 1, alpha: 0.9).setFill()
            UIBezierPath(roundedRect: CGRect(x: -70, y: -13, width: 140, height: 26), cornerRadius: 13).fill()
        }
        m.reflective.intensity = 0.55
        m.fresnelExponent = 1.2
        return m
    }

    /// 圆角矩形挤出来的一块，前后的棱可以磨圆。
    private static func slab(_ w: CGFloat, _ h: CGFloat, corner: CGFloat, depth: CGFloat, round: CGFloat, mode: SCNChamferMode) -> SCNShape {
        let p = UIBezierPath(roundedRect: CGRect(x: -w / 2, y: -h / 2, width: w, height: h), cornerRadius: corner)
        p.flatness = 0.02
        let s = SCNShape(path: p, extrusionDepth: depth)
        s.chamferRadius = round
        s.chamferMode = mode
        let prof = UIBezierPath()                                    // 棱的截面：四分之一圆。要从 (0,1)（面上）画到 (1,0)（侧壁上），反了会翻出一圈薄边
        prof.move(to: CGPoint(x: 0, y: 1))
        prof.addQuadCurve(to: CGPoint(x: 1, y: 0), controlPoint: CGPoint(x: 1, y: 1))
        s.chamferProfile = prof
        return s
    }

    private static func rounded(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        let f = UIFont.systemFont(ofSize: size, weight: weight)
        return f.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? f
    }

    /// 表盘上亮着的那块，照手表上 App 的样子排：左上名字、右上时间、中间一条声波、下面一行说明和录音键。
    private static func face() -> UIImage {
        let size = CGSize(width: 416, height: 496)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let g = ctx.cgContext
            UIColor.black.setFill()
            g.fill(CGRect(origin: .zero, size: size))
            let blue = UIColor(red: 0.26, green: 0.63, blue: 1, alpha: 1), cyan = UIColor(red: 0.35, green: 0.90, blue: 1, alpha: 1)
            func text(_ s: String, _ font: UIFont, _ color: UIColor, x: CGFloat, y: CGFloat, right: Bool = false) {
                let a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                let w = (s as NSString).size(withAttributes: a).width
                (s as NSString).draw(at: CGPoint(x: right ? size.width - w - x : x, y: y), withAttributes: a)
            }
            let f = DateFormatter(); f.dateFormat = "H:mm"
            text("Molo", rounded(44, .semibold), blue, x: 34, y: 36)
            text(f.string(from: Date()), rounded(44, .medium), .white, x: 34, y: 36, right: true)

            // 声波：一排圆头的竖条，从青到蓝
            let bars: [CGFloat] = [0.16, 0.30, 0.52, 0.36, 0.72, 0.94, 0.58, 0.40, 0.82, 1.0, 0.64, 0.34, 0.56, 0.78, 0.44, 0.26, 0.14]
            let bw: CGFloat = 12, gap: CGFloat = 9, midY: CGFloat = 232
            let x0 = (size.width - CGFloat(bars.count) * (bw + gap) + gap) / 2
            let wave = UIBezierPath()
            for (i, b) in bars.enumerated() {
                let h = 22 + 150 * b
                wave.append(UIBezierPath(roundedRect: CGRect(x: x0 + CGFloat(i) * (bw + gap), y: midY - h / 2, width: bw, height: h), cornerRadius: bw / 2))
            }
            g.saveGState()
            wave.addClip()
            let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [cyan.cgColor, blue.cgColor, UIColor(red: 0.30, green: 0.36, blue: 1, alpha: 1).cgColor] as CFArray, locations: [0, 0.55, 1])!
            g.drawLinearGradient(grad, start: CGPoint(x: x0, y: 0), end: CGPoint(x: size.width - x0, y: 0), options: [])
            g.restoreGState()

            text(String(localized: "录音适配"), rounded(34, .semibold), .white, x: 34, y: 366)
            text(String(localized: "开发中"), rounded(28, .regular), UIColor(white: 0.60, alpha: 1), x: 34, y: 410)
            // 右下：录音键（外圈 + 红点），暗着，表示还不能按
            let c = CGPoint(x: size.width - 34 - 40, y: 410)
            UIColor(white: 1, alpha: 0.32).setStroke()
            let ring = UIBezierPath(arcCenter: c, radius: 38, startAngle: 0, endAngle: .pi * 2, clockwise: true)
            ring.lineWidth = 5
            ring.stroke()
            UIColor(red: 1, green: 0.27, blue: 0.23, alpha: 0.62).setFill()
            UIBezierPath(arcCenter: c, radius: 27, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
        }
    }

    /// 给金属反射用的环境：一间浅灰的棚，里面几块柔光箱，金属上会有几道亮。（玻璃不用它，见 glassMaterial。）
    private static func studio() -> UIImage {
        let size = CGSize(width: 1024, height: 512)
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let g = ctx.cgContext
            let base = [UIColor(white: 0.66, alpha: 1).cgColor, UIColor(white: 0.44, alpha: 1).cgColor, UIColor(red: 0.20, green: 0.26, blue: 0.40, alpha: 1).cgColor] as CFArray
            g.drawLinearGradient(CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: base, locations: [0, 0.5, 1])!,
                                 start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ white: CGFloat) {      // 一块边缘发虚的亮板
                g.saveGState()
                g.setShadow(offset: .zero, blur: 46, color: UIColor(white: 1, alpha: white).cgColor)
                UIColor(white: 1, alpha: white).setFill()
                UIBezierPath(roundedRect: CGRect(x: x * size.width, y: y * size.height, width: w * size.width, height: h * size.height), cornerRadius: 22).fill()
                g.restoreGState()
            }
            box(0.06, 0.08, 0.24, 0.30, 1.0)       // 主光：左上一大块
            box(0.56, 0.12, 0.07, 0.62, 0.95)      // 一条竖的轮廓光
            box(0.78, 0.16, 0.16, 0.20, 0.7)       // 右上补一小块
            box(0.36, 0.30, 0.10, 0.14, 0.45)
        }
    }

    /// 垫在下面的一团影子。
    private static func shadow() -> UIImage {
        let size = CGSize(width: 256, height: 64)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let colors = [UIColor(red: 0.02, green: 0.05, blue: 0.16, alpha: 0.42).cgColor, UIColor(red: 0.02, green: 0.05, blue: 0.16, alpha: 0).cgColor] as CFArray
            let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
            ctx.cgContext.scaleBy(x: 1, y: size.height / size.width)
            ctx.cgContext.drawRadialGradient(grad, startCenter: CGPoint(x: 128, y: 128), startRadius: 0, endCenter: CGPoint(x: 128, y: 128), endRadius: 128, options: [])
        }
    }

    /// 回：场景、能拖着转的那个节点、自己慢慢摆的那个节点。
    static func make() -> (SCNScene, SCNNode, SCNNode) {
        let scene = SCNScene()
        scene.lightingEnvironment.contents = studio()
        scene.lightingEnvironment.intensity = 1.7

        let watch = SCNNode()
        func put(_ g: SCNGeometry, _ m: SCNMaterial, at p: SCNVector3 = SCNVector3Zero, euler: SCNVector3 = SCNVector3Zero, scale: SCNVector3 = SCNVector3(1, 1, 1)) {
            g.materials = [m]
            let n = SCNNode(geometry: g)
            n.position = p; n.eulerAngles = euler; n.scale = scale
            watch.addChildNode(n)
        }
        let silver = material(UIColor(red: 0.88, green: 0.89, blue: 0.91, alpha: 1), metal: 1, rough: 0.40)
        let steel = material(UIColor(red: 0.62, green: 0.63, blue: 0.66, alpha: 1), metal: 1, rough: 0.30)
        let glass = glassMaterial()
        let dark = material(UIColor(white: 0.03, alpha: 1), metal: 0, rough: 0.6)
        let zBack = Float(-backDepth / 2), zGlass = Float(backDepth / 2 + glassDepth)      // 最后面、最前面

        // 表壳：后半是铝，棱磨圆；前半整块黑玻璃，边上弯下去
        put(slab(W, H, corner: corner, depth: backDepth, round: 2.3, mode: .back), silver)
        put(slab(W, H, corner: corner, depth: glassDepth, round: 2.4, mode: .front), glass, at: SCNVector3(0, 0, Float(backDepth / 2 + glassDepth / 2)))

        // 亮着的屏幕（比例照 416 × 496）
        let plane = SCNPlane(width: 33.6, height: 40.06)
        plane.cornerRadius = 8.8
        let lit = SCNMaterial()
        lit.lightingModel = .constant
        lit.diffuse.contents = face()
        put(plane, lit, at: SCNVector3(0, 0, zGlass + 0.03))

        // 右边：数码表冠（一圈防滑纹 + 端面）和侧边按钮
        let cx = Float(W / 2), sideZ: Float = 1.1                 // 侧壁平的那一段的正中
        put(SCNCylinder(radius: 3.9, height: 0.5), steel, at: SCNVector3(cx + 0.15, 9, sideZ), euler: SCNVector3(0, 0, Float.pi / 2))
        put(SCNCylinder(radius: 3.45, height: 2.3), silver, at: SCNVector3(cx + 1.45, 9, sideZ), euler: SCNVector3(0, 0, Float.pi / 2))
        for k in 0..<30 {                                              // 防滑纹：绕一圈的细棱
            let a = Float(k) / 30 * 2 * .pi
            put(SCNBox(width: 1.9, height: 0.30, length: 0.26, chamferRadius: 0.1), steel,
                at: SCNVector3(cx + 1.45, 9 + 3.5 * cos(a), sideZ + 3.5 * sin(a)), euler: SCNVector3(a, 0, 0))
        }
        put(SCNCylinder(radius: 2.7, height: 0.3), steel, at: SCNVector3(cx + 2.62, 9, sideZ), euler: SCNVector3(0, 0, Float.pi / 2))
        put(SCNCylinder(radius: 2.1, height: 0.3), silver, at: SCNVector3(cx + 2.66, 9, sideZ), euler: SCNVector3(0, 0, Float.pi / 2))
        put(SCNBox(width: 1.0, height: 11.5, length: 2.9, chamferRadius: 0.5), silver, at: SCNVector3(cx + 0.12, -8, sideZ))

        // 左边：两条扬声器的缝
        for y: Float in [-5.2, 5.2] {
            put(SCNBox(width: 0.5, height: 6.6, length: 0.9, chamferRadius: 0.25), dark, at: SCNVector3(-cx + 0.12, y, sideZ))
        }
        // 上下：插表带的槽（表带拿掉以后就看得见）
        for y: Float in [Float(H / 2) - 0.42, -Float(H / 2) + 0.42] {
            put(SCNBox(width: 15, height: 0.9, length: 2.8, chamferRadius: 0.45), dark, at: SCNVector3(0, y, sideZ))      // 只能开在上下边平的那 16 毫米里
        }
        // 背面：一块鼓起来的传感器玻璃，中间和四周几个小窗
        put(SCNSphere(radius: 15.2), glass, at: SCNVector3(0, 0, zBack), scale: SCNVector3(1, 1, 0.085))
        let window = material(UIColor(red: 0.08, green: 0.20, blue: 0.16, alpha: 1), metal: 0.2, rough: 0.15)
        put(SCNCylinder(radius: 4.4, height: 0.2), window, at: SCNVector3(0, 0, zBack - 1.26), euler: SCNVector3(Float.pi / 2, 0, 0))
        for k in 0..<4 {
            let a = Float(k) * .pi / 2 + .pi / 4
            put(SCNCylinder(radius: 1.8, height: 0.2), window, at: SCNVector3(8.3 * cos(a), 8.3 * sin(a), zBack - 1.07), euler: SCNVector3(Float.pi / 2, 0, 0))
        }

        // 外面套两层：最外一层略微侧过来、上下轻轻浮动；中间一层自己慢慢左右摆；手指拖的是最里面那层
        let sway = SCNNode()
        sway.addChildNode(watch.flattenedClone())
        let dragged = SCNNode()                                        // 拖动转的是它（压成一个模型之后的那份）
        dragged.addChildNode(sway.childNodes[0])
        sway.addChildNode(dragged)
        let tilt = SCNNode()
        tilt.eulerAngles = SCNVector3(0.07, -0.38, 0.0)               // 略微侧过来，看得到表冠
        tilt.addChildNode(sway)
        scene.rootNode.addChildNode(tilt)
        let turn = SCNAction.rotateBy(x: 0, y: 0.42, z: 0, duration: 5)
        turn.timingMode = .easeInEaseOut
        sway.eulerAngles.y = -0.21
        sway.runAction(.repeatForever(.sequence([turn, turn.reversed()])))
        let bob = SCNAction.moveBy(x: 0, y: 1.6, z: 0, duration: 2.6)
        bob.timingMode = .easeInEaseOut
        tilt.runAction(.repeatForever(.sequence([bob, bob.reversed()])))

        let ground = SCNPlane(width: 54, height: 12)
        let gm = SCNMaterial()
        gm.lightingModel = .constant
        gm.diffuse.contents = shadow()
        gm.writesToDepthBuffer = false
        ground.materials = [gm]
        let groundNode = SCNNode(geometry: ground)
        groundNode.position = SCNVector3(0, -34, -6)
        scene.rootNode.addChildNode(groundNode)

        let cam = SCNCamera()
        cam.fieldOfView = 30
        cam.zNear = 10
        cam.zFar = 1000
        let camNode = SCNNode()
        camNode.camera = cam
        camNode.position = SCNVector3(0, -3, 162)
        scene.rootNode.addChildNode(camNode)

        let key = SCNLight()
        key.type = .directional
        key.intensity = 900
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-0.7, -0.7, 0)
        scene.rootNode.addChildNode(keyNode)
        let rim = SCNLight()                                          // 左上再来一盏：给玻璃的圆边勾一道亮线，免得黑玻璃融进深色背景
        rim.type = .directional
        rim.intensity = 800
        let rimNode = SCNNode()
        rimNode.light = rim
        rimNode.eulerAngles = SCNVector3(-0.95, 0.95, 0)
        scene.rootNode.addChildNode(rimNode)
        return (scene, dragged, sway)
    }
}

// MARK: 设置 → 硬件

/// 传输这一层的总览：硬件 → 手机 → 家里的电脑，每一段现在什么情况；下面选首页显示哪个硬件。
struct HardwareView: View {
    @EnvironmentObject var pendant: Pendant
    @EnvironmentObject var store: ChunkStore
    @EnvironmentObject var link: ServerLink
    @ObservedObject private var watch = WatchLink.shared
    @AppStorage("hardware") private var shown = Hardware.pendant.rawValue

    private var pendantText: (String, Color) {
        switch pendant.link {
        case .connected: return pendant.paused ? (String(localized: "已连接 · 暂停着"), .orange) : (String(localized: "已连接 · 每秒 \(store.packetsPerSec) 包"), .green)
        case .scanning, .connecting: return (String(localized: "正在找…"), .orange)
        case .bluetoothOff: return (String(localized: "手机的蓝牙关着"), .red)
        case .denied: return (String(localized: "没有蓝牙权限"), .red)
        case .unsupported: return (String(localized: "这台设备没有蓝牙"), .gray)
        case .off: return (String(localized: "没连着"), .red)
        }
    }

    var body: some View {
        List {
            Section {
                hop("1", "硬件", "吊坠 · 蓝牙", pendantText.0, pendantText.1)
                hop("2", "手机", "先存下来，10 秒一包", store.uploading ? String(localized: "在传…") : store.pendingMs > 0 ? String(localized: "还有 \(dur(store.pendingMs)) 没传") : String(localized: "都传了"), store.pendingMs > 0 && !store.uploading ? .orange : .green)
                hop("3", "家里的电脑", "收到后转成文字", link.summary.0, [Color.green, .orange, .red][link.summary.1])
            } header: { Text("声音怎么走") } footer: { Text("硬件收声音，手机存着并传回家，家里的电脑转成文字。哪一段断了，前一段先替它存着。") }

            Section {
                ForEach(Hardware.allCases) { h in
                    Button { shown = h.rawValue } label: {
                        HStack(spacing: 12) {
                            Image(systemName: h.icon).font(.system(size: 20)).frame(width: 34).foregroundStyle(Color.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(h.name).foregroundStyle(Color.primary)
                                    Text(h.records ? "在录" : "开发中").font(.system(size: 11)).foregroundStyle(h.records ? Color.green : Color.orange)
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background((h.records ? Color.green : Color.orange).opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                                }
                                Text(h == .pendant ? pendantText.0 : watch.text + String(localized: "。录音适配还没做")).font(.footnote).foregroundStyle(Color.secondary)
                            }
                            Spacer()
                            if shown == h.rawValue { Image(systemName: "checkmark").fontWeight(.semibold) }
                        }
                    }
                }
            } header: { Text("硬件") } footer: { Text("打勾的那个显示在首页。现在只有吊坠能录音；选了 Apple Watch，吊坠照常录、照常传。") }
        }
        .navigationTitle("硬件").navigationBarTitleDisplayMode(.inline)
        .onAppear { watch.start() }
    }

    private func hop(_ n: String, _ title: LocalizedStringKey, _ sub: LocalizedStringKey, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: n).font(.system(size: 13, weight: .bold)).foregroundStyle(.white).frame(width: 24, height: 24).background(Color.tint, in: Circle())
            TwoLine(title: title, sub: sub)
            Spacer()
            Circle().fill(color).frame(width: 8, height: 8)
            Text(value).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
        }
    }
}
