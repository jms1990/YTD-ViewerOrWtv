import SwiftUI
import SceneKit
import SceneKit.ModelIO
import ModelIO
import UIKit
import UniformTypeIdentifiers

/// Interchange-model workshop backed by SceneKit/Model I/O. It is intentionally separate
/// from GTA RSC7 parsing: only formats actually imported by SceneKit/Model I/O are editable.
struct ModelWorkshopView: View {
    let initialURL: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scene = SCNScene()
    @State private var rootNode: SCNNode?
    @State private var selectedNode: SCNNode?
    @State private var status = "Loading model…"
    @State private var error: String?
    @State private var scale: Double = 1
    @State private var rotation: Double = 0
    @State private var showHierarchy = true
    @State private var vertexCount = 0
    @State private var triangleCount = 0
    @State private var meshCount = 0
    @State private var modelName = ""
    // Viewer controls (display / lighting / inspection)
    private enum DisplayMode: String, CaseIterable, Identifiable { case solid = "Solid", wireframe = "Wireframe"; var id: String { rawValue } }
    private enum LightingMode: String, CaseIterable, Identifiable { case auto = "Auto", studio = "Studio"; var id: String { rawValue } }
    @State private var displayMode: DisplayMode = .solid
    @State private var lightingMode: LightingMode = .auto
    @State private var keyIntensity: Double = 1000
    @State private var ambientIntensity: Double = 300
    @State private var showStats = true
    @State private var materials: [ViewerMaterialInfo] = []
    @State private var fileSizeText = ""
    @State private var dimensionsText = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    SceneKitViewport(scene: scene, defaultLighting: lightingMode == .auto)
                        .frame(minHeight: 280)
                    VStack(alignment: .leading, spacing: 4) {
                        Label("3D VIEWPORT", systemImage: "cube.transparent").font(.system(size: 10, weight: .black)).tracking(1.4)
                        Text("Drag to orbit • pinch to zoom • two-finger pan").font(.system(size: 9)).foregroundStyle(.white.opacity(0.7))
                    }.padding(10).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 9)).padding(10)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(modelName.isEmpty ? initialURL.lastPathComponent : modelName).font(.system(size: 15, weight: .bold))
                                Text("\(meshCount) meshes • \(vertexCount) vertices • \(triangleCount) faces")
                                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                                Text("\(fileSizeText) • \(dimensionsText)")
                                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { pickModel() } label: { Label("Import", systemImage: "square.and.arrow.down").font(.system(size: 11, weight: .bold)) }.buttonStyle(.bordered)
                            Button { exportOBJ() } label: { Label("Export OBJ", systemImage: "square.and.arrow.up").font(.system(size: 11, weight: .bold)) }.buttonStyle(.borderedProminent).disabled(rootNode == nil)
                        }
                        if let exportedURL {
                            ShareLink(item: exportedURL) { Label("Share exported OBJ", systemImage: "square.and.arrow.up") }
                                .font(.system(size: 11, weight: .bold))
                        }
                        GroupBox("Display & lighting") {
                            VStack(alignment: .leading, spacing: 9) {
                                Picker("Shading", selection: $displayMode) { ForEach(DisplayMode.allCases) { Text($0.rawValue).tag($0) } }
                                    .pickerStyle(.segmented).onChange(of: displayMode) { _ in applyDisplayMode() }
                                Picker("Lighting", selection: $lightingMode) { ForEach(LightingMode.allCases) { Text($0.rawValue).tag($0) } }
                                    .pickerStyle(.segmented).onChange(of: lightingMode) { _ in applyLighting() }
                                if lightingMode == .studio {
                                    HStack { Text("Key light"); Slider(value: $keyIntensity, in: 0...3000).onChange(of: keyIntensity) { _ in applyLighting() }; Text("\(Int(keyIntensity))").monospacedDigit() }
                                    HStack { Text("Ambient"); Slider(value: $ambientIntensity, in: 0...2000).onChange(of: ambientIntensity) { _ in applyLighting() }; Text("\(Int(ambientIntensity))").monospacedDigit() }
                                }
                                Button("Reset camera") { frameCamera() }.buttonStyle(.bordered)
                            }.font(.system(size: 11))
                        }
                        GroupBox("Materials & textures (\(materials.count))") {
                            if materials.isEmpty {
                                Text("No materials found.").font(.footnote).foregroundStyle(.secondary)
                            } else {
                                VStack(alignment: .leading, spacing: 10) {
                                    ForEach(materials) { m in
                                        HStack(alignment: .top, spacing: 10) {
                                            if let thumb = m.thumbnail {
                                                Image(uiImage: thumb).resizable().scaledToFit().frame(width: 44, height: 44)
                                                    .background(Color.black.opacity(0.3)).clipShape(RoundedRectangle(cornerRadius: 6))
                                            } else {
                                                RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.25)).frame(width: 44, height: 44)
                                                    .overlay(Image(systemName: "photo").font(.system(size: 12)).foregroundStyle(.secondary))
                                            }
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(m.name).font(.system(size: 12, weight: .semibold))
                                                Text("on \(m.nodeName)").font(.system(size: 10)).foregroundStyle(.secondary)
                                                Text("Diffuse: \(m.diffuse)").font(.system(size: 10, design: .monospaced))
                                                if let n = m.normal { Text("Normal: \(n)").font(.system(size: 10, design: .monospaced)) }
                                                if let s = m.specular { Text("Specular: \(s)").font(.system(size: 10, design: .monospaced)) }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        GroupBox("Transform selected object") {
                            VStack(alignment: .leading, spacing: 9) {
                                HStack { Text("Uniform scale"); Slider(value: $scale, in: 0.01...10, onEditingChanged: { _ in applyTransform() }); Text(scale, format: .number.precision(.fractionLength(2))).monospacedDigit() }
                                HStack { Text("Y rotation"); Slider(value: $rotation, in: -180...180, onEditingChanged: { _ in applyTransform() }); Text("\(Int(rotation))°").monospacedDigit() }
                                HStack {
                                    Button("Reset transform") { scale = 1; rotation = 0; applyTransform() }.buttonStyle(.bordered)
                                    Button("Center model") { centerModel() }.buttonStyle(.bordered)
                                    Spacer()
                                    Button { showHierarchy.toggle() } label: { Image(systemName: "list.bullet.indent") }.buttonStyle(.bordered)
                                }
                            }.font(.system(size: 11))
                        }
                        if showHierarchy {
                            GroupBox("Scene hierarchy") {
                                if let rootNode {
                                    ForEach(Array(rootNode.childNodes.enumerated()), id: \.offset) { _, node in
                                        Button { select(node) } label: {
                                            HStack { Image(systemName: selectedNode === node ? "cube.fill" : "cube"); Text(node.name ?? "Mesh node"); Spacer(); if selectedNode === node { Image(systemName: "checkmark.circle.fill") } }
                                                .font(.system(size: 11)).foregroundStyle(selectedNode === node ? .cyan : .primary)
                                        }
                                    }
                                } else { Text("No model loaded").font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                        Text(status).font(.system(size: 10)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        Text("Editable interchange formats only. GTA .ydr/.ydd/.yft resources still require a dedicated RSC7 drawable/fragment parser and serializer; this viewport does not claim to rebuild those files.")
                            .font(.system(size: 10)).foregroundStyle(.orange)
                    }.padding(12)
                }
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("3D Model Workshop").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } } }
            .task { load(initialURL) }
            .alert("Model workshop", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK", role: .cancel) {} } message: { Text(error ?? "Unknown error") }
        }
    }

    /// GTA resource formats and common interchange formats SceneKit/Model I/O cannot read on iOS.
    /// Reported explicitly so the viewer never pretends to support them.
    private static func unsupportedReason(for ext: String) -> String? {
        switch ext {
        case "ydr", "ydd", "yft", "ybn", "yld", "ypt", "ydr_hi":
            return "\(ext.uppercased()) is a GTA V RAGE resource (RSC7). YTD Studio has no drawable/fragment/collision parser yet, so it cannot be rendered. Export it to OBJ with a desktop tool (e.g. CodeWalker) and open the OBJ here."
        case "fbx":
            return "FBX is not readable by iOS SceneKit/Model I/O and no FBX parser is bundled. Convert it to OBJ, DAE or USDZ first."
        case "gltf", "glb":
            return "glTF/GLB is not readable by iOS SceneKit/Model I/O and no glTF loader is bundled. Convert it to OBJ, DAE or USDZ first."
        default: return nil
        }
    }

    /// Opens the native Files browser (same hardened presenter as the importer) and loads the choice.
    private func pickModel() {
        ModDocumentPicker.present(multiple: false) { urls in
            if let url = urls.first { load(url) }
        }
    }

    /// Copies a picked file into app-owned temp storage so SceneKit can read it lazily after the
    /// security scope closes.
    private func stage(_ url: URL) throws -> URL {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("YTDStudio-Model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(url.lastPathComponent)
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordError) { src in
            do { try FileManager.default.copyItem(at: src, to: dest) } catch { copyError = error }
        }
        if let coordError { throw coordError }
        if let copyError { throw copyError }
        return dest
    }

    private func load(_ original: URL) {
        let ext = original.pathExtension.lowercased()
        if let reason = Self.unsupportedReason(for: ext) {
            status = reason
            self.error = reason
            return
        }
        do {
            let url = try stage(original)
            let loaded: SCNScene
            if ["dae", "scn"].contains(ext) {
                loaded = try SCNScene(url: url, options: [.checkConsistency: true, .flattenScene: false])
            } else {
                let asset = MDLAsset(url: url, vertexDescriptor: nil, bufferAllocator: nil)
                guard asset.count > 0 else { throw NSError(domain: "YTDModelLoad", code: 2, userInfo: [NSLocalizedDescriptionKey: "The file contains no model objects (or is not a valid \(ext.uppercased()) file)."]) }
                asset.loadTextures()
                loaded = SCNScene(mdlAsset: asset)
            }
            let wrapper = SCNNode(); wrapper.name = "Imported Model"; loaded.rootNode.addChildNode(wrapper)
            let originalChildren = loaded.rootNode.childNodes.filter { $0 !== wrapper }
            originalChildren.forEach { $0.removeFromParentNode(); wrapper.addChildNode($0) }

            scene = loaded; modelName = original.lastPathComponent
            rootNode = wrapper; selectedNode = wrapper
            recalculateStats()
            guard vertexCount > 0 else {
                rootNode = nil; selectedNode = nil; materials = []
                throw NSError(domain: "YTDModelLoad", code: 3, userInfo: [NSLocalizedDescriptionKey: "The file loaded but contains no renderable geometry."])
            }
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            fileSizeText = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            centerModel(); installLights(); applyDisplayMode(); applyLighting(); frameCamera(); collectMaterials()
            status = "Loaded \(original.lastPathComponent) with SceneKit/Model I/O. Changes can be exported as Wavefront OBJ."
        } catch {
            self.error = "This model could not be loaded: \(error.localizedDescription)"
            status = "Unsupported or invalid interchange model. GTA RSC7 resources are not SceneKit interchange files."
        }
    }

    private func installLights() {
        scene.rootNode.childNode(withName: "YTD_LIGHTS", recursively: false)?.removeFromParentNode()
        let holder = SCNNode(); holder.name = "YTD_LIGHTS"
        let ambient = SCNNode(); ambient.name = "YTD_AMBIENT"; ambient.light = SCNLight(); ambient.light?.type = .ambient
        let key = SCNNode(); key.name = "YTD_KEY"; key.light = SCNLight(); key.light?.type = .directional
        key.eulerAngles = SCNVector3(-Float.pi / 4, Float.pi / 4, 0)
        holder.addChildNode(ambient); holder.addChildNode(key)
        scene.rootNode.addChildNode(holder)
    }

    private func applyLighting() {
        guard let holder = scene.rootNode.childNode(withName: "YTD_LIGHTS", recursively: false) else { return }
        holder.isHidden = lightingMode != .studio
        holder.childNode(withName: "YTD_KEY", recursively: false)?.light?.intensity = CGFloat(keyIntensity)
        holder.childNode(withName: "YTD_AMBIENT", recursively: false)?.light?.intensity = CGFloat(ambientIntensity)
    }

    private func applyDisplayMode() {
        guard let rootNode else { return }
        let mode: SCNFillMode = displayMode == .wireframe ? .lines : .fill
        rootNode.enumerateHierarchy { node, _ in
            node.geometry?.materials.forEach { $0.fillMode = mode }
        }
    }

    /// Places a camera that frames the whole model regardless of its units (GTA models are metres).
    private func frameCamera() {
        guard let rootNode else { return }
        scene.rootNode.childNode(withName: "YTD_CAMERA", recursively: false)?.removeFromParentNode()
        let (minV, maxV) = rootNode.boundingBox
        let dx = maxV.x - minV.x, dy = maxV.y - minV.y, dz = maxV.z - minV.z
        let radius = max(0.001, sqrt(dx * dx + dy * dy + dz * dz) / 2)
        let camera = SCNCamera(); camera.zNear = Double(radius) / 100; camera.zFar = Double(radius) * 100
        let node = SCNNode(); node.name = "YTD_CAMERA"; node.camera = camera
        node.position = SCNVector3(0, radius * 0.4, radius * 2.6)
        node.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(node)
    }

    private func collectMaterials() {
        guard let rootNode else { materials = []; return }
        var found: [ViewerMaterialInfo] = []
        rootNode.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry else { return }
            for (i, m) in geometry.materials.enumerated() {
                let diffuse = ViewerMaterialInfo.describe(m.diffuse)
                let normal = ViewerMaterialInfo.describe(m.normal)
                let specular = ViewerMaterialInfo.describe(m.specular)
                found.append(ViewerMaterialInfo(
                    nodeName: node.name ?? "Mesh node",
                    name: m.name ?? "Material \(i + 1)",
                    diffuse: diffuse.text,
                    normal: normal.hasContent ? normal.text : nil,
                    specular: specular.hasContent ? specular.text : nil,
                    thumbnail: diffuse.image))
            }
        }
        materials = found
    }
    private func select(_ node: SCNNode) { selectedNode = node; scale = Double(node.scale.x); rotation = Double(node.eulerAngles.y * 180 / .pi) }
    private func applyTransform() {
        guard let node = selectedNode else { return }
        let s = Float(scale); node.scale = SCNVector3(s,s,s); node.eulerAngles.y = Float(rotation * .pi / 180)
    }
    private func centerModel() {
        guard let rootNode else { return }
        let (minV,maxV) = rootNode.boundingBox
        rootNode.position = SCNVector3(-(minV.x+maxV.x)/2, -(minV.y+maxV.y)/2, -(minV.z+maxV.z)/2)
    }
    private func recalculateStats() {
        guard let rootNode else { return }
        var meshes = 0, vertices = 0, triangles = 0
        rootNode.enumerateChildNodes { node, _ in
            guard let geometry = node.geometry else { return }
            meshes += 1
            vertices += geometry.sources(for: .vertex).first?.vectorCount ?? 0
            triangles += geometry.elements.reduce(0) { partial, element in
                partial + (element.primitiveType == .triangles ? element.primitiveCount : 0)
            }
        }
        meshCount = meshes; vertexCount = vertices; triangleCount = triangles
        let (minV, maxV) = rootNode.boundingBox
        dimensionsText = String(format: "%.2f × %.2f × %.2f units", maxV.x - minV.x, maxV.y - minV.y, maxV.z - minV.z)
    }
    private func exportOBJ() {
        guard let rootNode else { return }
        do {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("YTDStudio_\(UUID().uuidString).obj")
            var lines = ["# Exported by YTD Studio Model Workshop", "o YTDStudioModel"]
            var vertexOffset = 1
            rootNode.enumerateChildNodes { node, _ in
                guard let geometry = node.geometry, let source = geometry.sources(for: .vertex).first,
                      source.usesFloatComponents, source.componentsPerVector >= 3 else { return }
                let bytes = [UInt8](source.data)
                func value(_ index: Int, _ component: Int) -> Float {
                    let offset = source.dataOffset + index * source.dataStride + component * MemoryLayout<Float>.size
                    guard offset + 4 <= bytes.count else { return 0 }
                    let raw = UInt32(bytes[offset]) | UInt32(bytes[offset+1]) << 8 | UInt32(bytes[offset+2]) << 16 | UInt32(bytes[offset+3]) << 24
                    return Float(bitPattern: raw)
                }
                for i in 0..<source.vectorCount {
                    let p = node.convertPosition(SCNVector3(value(i,0),value(i,1),value(i,2)), to: scene.rootNode)
                    lines.append(String(format: "v %.7f %.7f %.7f", p.x,p.y,p.z))
                }
                for element in geometry.elements where element.primitiveType == .triangles {
                    let idx = element.data.withUnsafeBytes { raw -> [UInt32] in
                        guard let base = raw.baseAddress else { return [] }
                        return (0..<(element.primitiveCount*3)).map { i in
                            if element.bytesPerIndex == 2 { return UInt32(base.loadUnaligned(fromByteOffset: i*2, as: UInt16.self)) }
                            return base.loadUnaligned(fromByteOffset: i*4, as: UInt32.self)
                        }
                    }
                    for i in stride(from: 0, to: idx.count - (idx.count % 3), by: 3) {
                        lines.append("f \(idx[i]+UInt32(vertexOffset)) \(idx[i+1]+UInt32(vertexOffset)) \(idx[i+2]+UInt32(vertexOffset))")
                    }
                }
                vertexOffset += source.vectorCount
            }
            guard vertexOffset > 1 else { throw NSError(domain: "YTDModelExport", code: 1, userInfo: [NSLocalizedDescriptionKey: "No exportable triangle geometry was found."]) }
            try lines.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
            status = "OBJ exported to temporary file. Use the share sheet in Files to save it."
            exportedURL = url
        } catch { self.error = error.localizedDescription }
    }
    @State private var exportedURL: URL?
}

/// One row of the materials inspector.
private struct ViewerMaterialInfo: Identifiable {
    let id = UUID()
    let nodeName: String
    let name: String
    let diffuse: String
    let normal: String?
    let specular: String?
    let thumbnail: UIImage?

    struct Description { var text: String; var image: UIImage?; var hasContent: Bool }

    static func describe(_ property: SCNMaterialProperty) -> Description {
        guard let contents = property.contents else { return Description(text: "none", image: nil, hasContent: false) }
        if let color = contents as? UIColor {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            return Description(text: String(format: "colour RGB(%d, %d, %d)", Int(r * 255), Int(g * 255), Int(b * 255)), image: nil, hasContent: true)
        }
        var image: UIImage?
        var label = "texture"
        if let img = contents as? UIImage { image = img }
        else if let url = contents as? URL { label = url.lastPathComponent; image = UIImage(contentsOfFile: url.path) }
        else if let path = contents as? String { label = (path as NSString).lastPathComponent; image = UIImage(contentsOfFile: path) }
        else if CFGetTypeID(contents as CFTypeRef) == CGImage.typeID { image = UIImage(cgImage: contents as! CGImage) }
        if let image {
            let w = Int(image.size.width * image.scale), h = Int(image.size.height * image.scale)
            return Description(text: "\(label) \(w)×\(h)", image: image, hasContent: true)
        }
        return Description(text: "\(label) (not loadable – file missing next to the model?)", image: nil, hasContent: true)
    }
}

private struct SceneKitViewport: UIViewRepresentable {
    let scene: SCNScene
    let defaultLighting: Bool
    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(); view.scene = scene; view.allowsCameraControl = true
        view.autoenablesDefaultLighting = defaultLighting
        view.backgroundColor = UIColor(red: 0.025, green: 0.035, blue: 0.05, alpha: 1)
        view.antialiasingMode = .multisampling4X
        return view
    }
    func updateUIView(_ uiView: SCNView, context: Context) {
        if uiView.scene !== scene { uiView.scene = scene }
        uiView.autoenablesDefaultLighting = defaultLighting
        // Re-point the free camera at the framing camera of the (possibly new) scene.
        if let cam = scene.rootNode.childNode(withName: "YTD_CAMERA", recursively: false), uiView.pointOfView !== cam {
            uiView.pointOfView = cam
        }
    }
}
