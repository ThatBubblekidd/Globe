//
//  ContentView.swift
//  Globe
//
//  Created by Micah John McDuffie on 11/25/25.
//

import SwiftUI
import SceneKit
import AppKit

struct ContentView: View {
    var body: some View {
        SceneKitView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

//////////////////////////////////////////////////////////
// MARK: - TILE SOURCE (Imagery Only)
//////////////////////////////////////////////////////////

protocol TileSource {
    func urlForTile(z: Int, x: Int, y: Int) -> URL?
}

struct ImageryTileSource: TileSource {
    func urlForTile(z: Int, x: Int, y: Int) -> URL? {
        // Esri World Imagery – natural Earth satellite imagery
        let urlString = "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/\(z)/\(y)/\(x)"
        return URL(string: urlString)
    }
}

//////////////////////////////////////////////////////////
// MARK: - WEB MERCATOR HELPERS
//////////////////////////////////////////////////////////

struct WebMercator {
    
    static func tileBounds(z: Int, x: Int, y: Int)
    -> (lonMin: Double, lonMax: Double, latMin: Double, latMax: Double) {
        let lonMin = xToLon(x: x,     z: z)
        let lonMax = xToLon(x: x + 1, z: z)
        let latMax = yToLat(y: y,     z: z)
        let latMin = yToLat(y: y + 1, z: z)
        return (lonMin, lonMax, latMin, latMax)
    }
    
    private static func xToLon(x: Int, z: Int) -> Double {
        let n = pow(2.0, Double(z))
        return Double(x) / n * 360.0 - 180.0
    }
    
    private static func yToLat(y: Int, z: Int) -> Double {
        let n = pow(2.0, Double(z))
        let latRad = atan(sinh(Double.pi * (1 - 2 * Double(y) / n)))
        return latRad * 180.0 / Double.pi
    }
    
    static func latLonToXYZ(latDeg: Double, lonDeg: Double, radius: Float) -> SCNVector3 {
        let latRad = latDeg * Double.pi / 180.0
        // Negate longitude so imagery is not mirrored (Web Mercator -> globe)
        let lonRad = -lonDeg * Double.pi / 180.0

        let x = radius * Float(cos(latRad) * cos(lonRad))
        let y = radius * Float(sin(latRad))
        let z = radius * Float(cos(latRad) * sin(lonRad))
        return SCNVector3(x, y, z)
    }
}

extension SCNVector3 {
    func normalized() -> SCNVector3 {
        let len = sqrt(x*x + y*y + z*z)
        guard len > 0 else { return SCNVector3(0,0,0) }
        return SCNVector3(x / len, y / len, z / len)
    }
}

//////////////////////////////////////////////////////////
// MARK: - DYNAMIC TILED GLOBE (FULL-GLOBE, LOW Z)
//////////////////////////////////////////////////////////

private struct TileKey: Hashable {
    let z: Int
    let x: Int
    let y: Int
}

class DynamicTiledGlobeNode: SCNNode {
    let radius: Float
    
    // Zoom range:
    // z=2 -> 4x4=16 tiles
    // z=3 -> 8x8=64
    // z=4 -> 16x16=256
    // z=5 -> 32x32=1024  (more detail when close)
    let minZoom = 2
    let maxZoom = 5
    
    private(set) var currentZoom: Int? = nil
    private var tileNodes: [TileKey: SCNNode] = [:]
    
    private let imagerySource = ImageryTileSource()
    
    init(radius: Float = 1.0) {
        self.radius = radius
        super.init()
    }
    
    required init?(coder: NSCoder) { fatalError() }
    
    // Map camera distance to a zoom level in [minZoom, maxZoom]
    func zoomLevel(for distance: CGFloat) -> Int {
        // Closer camera => higher zoom (more detail)
        if distance < 0.7 { return 5 }      // very close
        if distance < 1.5 { return 4 }      // close
        if distance < 3.0 { return 3 }      // medium
        return 2                            // far out
    }
    
    // Only rebuild tiles when zoom "band" changes
    func updateForCameraDistance(_ distance: CGFloat) {
        let target = max(minZoom, min(maxZoom, zoomLevel(for: distance)))
        if target == currentZoom { return }       // nothing to do
        
        currentZoom = target
        rebuildTiles(forZoom: target)
    }
    
    private func rebuildTiles(forZoom z: Int) {
        clearAllTiles()
        
        let numTiles = 1 << z
        for y in 0..<numTiles {
            for x in 0..<numTiles {
                let key = TileKey(z: z, x: x, y: y)
                let node = makeTileNode(z: z, x: x, y: y)
                tileNodes[key] = node
                addChildNode(node)
            }
        }
    }
    
    private func clearAllTiles() {
        for (_, node) in tileNodes {
            node.removeFromParentNode()
        }
        tileNodes.removeAll()
    }
    
    private func makeTileNode(z: Int, x: Int, y: Int) -> SCNNode {
        let bounds = WebMercator.tileBounds(z: z, x: x, y: y)
        let geo = buildTileGeometry(lonMin: bounds.lonMin,
                                    lonMax: bounds.lonMax,
                                    latMin: bounds.latMin,
                                    latMax: bounds.latMax)
        
        let imageryMat = SCNMaterial()
        imageryMat.diffuse.contents = NSColor.clear    // transparent until the tile loads
        imageryMat.isDoubleSided = false
        imageryMat.lightingModel = .constant
        
        geo.materials = [imageryMat]
        
        loadImageryTile(z: z, x: x, y: y, into: imageryMat)
        
        return SCNNode(geometry: geo)
    }
    
    private func buildTileGeometry(lonMin: Double, lonMax: Double,
                                   latMin: Double, latMax: Double) -> SCNGeometry {
        let seg = 16   // more segments per tile for smoother curvature and smaller gaps

        var vertices: [SCNVector3] = []
        var normals:  [SCNVector3] = []
        var uvs:      [CGPoint] = []
        var indices:  [Int32]   = []

        for j in 0...seg {
            for i in 0...seg {
                // Base UVs in [0,1]
                var u = Double(i) / Double(seg)
                var v = Double(j) / Double(seg)

                // Pull UVs slightly inward so neighboring tiles overlap a bit
                let pad = 0.002   // 0.2% inset on each side
                u = u * (1.0 - 2.0 * pad) + pad
                v = v * (1.0 - 2.0 * pad) + pad

                let lon = lonMin + (lonMax - lonMin) * u
                let lat = latMin + (latMax - latMin) * v

                let p = WebMercator.latLonToXYZ(latDeg: lat, lonDeg: lon, radius: radius)
                vertices.append(p)
                normals.append(p.normalized())

                // Flip v for correct texture orientation
                uvs.append(CGPoint(x: u, y: 1.0 - v))
            }
        }
        
        for j in 0..<seg {
            for i in 0..<seg {
                let w = seg + 1
                let a = Int32(j*w + i)
                let b = Int32(j*w + i + 1)
                let c = Int32((j+1)*w + i)
                let d = Int32((j+1)*w + i + 1)

                indices.append(contentsOf: [a, c, b])
                indices.append(contentsOf: [b, c, d])
            }
        }

        let srcV = SCNGeometrySource(vertices: vertices)
        let srcN = SCNGeometrySource(normals: normals)
        let srcT = SCNGeometrySource(textureCoordinates: uvs)

        let data = Data(bytes: indices,
                        count: indices.count * MemoryLayout<Int32>.size)
        let elem = SCNGeometryElement(
            data: data,
            primitiveType: .triangles,
            primitiveCount: indices.count / 3,
            bytesPerIndex: MemoryLayout<Int32>.size
        )

        return SCNGeometry(sources: [srcV, srcN, srcT], elements: [elem])
    }
    
    private func loadImageryTile(z: Int, x: Int, y: Int, into mat: SCNMaterial) {
        guard let url = imagerySource.urlForTile(z: z, x: x, y: y) else { return }
        
        URLSession.shared.dataTask(with: url) { data, _, error in
            guard error == nil,
                  let data = data,
                  let image = NSImage(data: data) else { return }
            DispatchQueue.main.async {
                mat.diffuse.contents = image
            }
        }.resume()
    }
}

//////////////////////////////////////////////////////////
// MARK: - CAMERA CONTROLLER (inertia + calls LOD)
//////////////////////////////////////////////////////////

class CameraController: NSObject, SCNSceneRendererDelegate {
    
    var cameraNode: SCNNode
    var orbitNode: SCNNode
    var centerNode: SCNNode
    weak var globe: DynamicTiledGlobeNode?
    
    var minDistance: CGFloat = 0.4    // can get much closer to the surface
    var maxDistance: CGFloat = 10.0
    var distance: CGFloat
    
    private var last: NSPoint = .zero
    private var isDragging = false
    
    private var rotX: Float = 0
    private var rotY: Float = 0
    
    private var velX: Float = 0
    private var velY: Float = 0
    private let damping: Float = 0.92
    
    init(cameraNode: SCNNode,
         orbitNode: SCNNode,
         centerNode: SCNNode,
         globe: DynamicTiledGlobeNode)
    {
        self.cameraNode = cameraNode
        self.orbitNode = orbitNode
        self.centerNode = centerNode
        self.globe = globe
        
        let c = cameraNode.position
        self.distance = CGFloat(
            sqrt(Double(c.x*c.x + c.y*c.y + c.z*c.z))
        )
        super.init()
    }
    
    func handleScroll(deltaY: CGFloat) {
        let zoomSpeed: CGFloat = 0.2
        let proposed = distance - deltaY * zoomSpeed
        
        let clamped = max(minDistance, min(maxDistance, proposed))
        if abs(clamped - distance) < 0.001 { return }
        distance = clamped
        
        let c = cameraNode.position
        let t = centerNode.position
        
        let dx = CGFloat(c.x - t.x)
        let dy = CGFloat(c.y - t.y)
        let dz = CGFloat(c.z - t.z)
        
        let L = sqrt(dx*dx + dy*dy + dz*dz)
        if L == 0 { return }
        
        let nx = dx / L
        let ny = dy / L
        let nz = dz / L
        
        cameraNode.position = SCNVector3(
            Float(CGFloat(t.x) + nx * distance),
            Float(CGFloat(t.y) + ny * distance),
            Float(CGFloat(t.z) + nz * distance)
        )
        
        cameraNode.look(at: centerNode.position)
    }
    
    func handlePan(location: NSPoint) {
        if !isDragging {
            isDragging = true
            last = location
            velX = 0
            velY = 0
            return
        }
        
        let dx = location.x - last.x
        let dy = location.y - last.y
        
        let speed: CGFloat = 0.008
        
        let yaw = -dx * speed
        let pitch = dy * speed
        
        rotY += Float(yaw)
        rotX += Float(pitch)
        
        velY = Float(yaw)
        velX = Float(pitch)
        
        updateTransform()
        last = location
    }
    
    func endPan() {
        isDragging = false
    }
    
    private func updateTransform() {
        orbitNode.eulerAngles.x = CGFloat(rotX)
        orbitNode.eulerAngles.y = CGFloat(rotY)
    }
    
    func renderer(_ r: SCNSceneRenderer, updateAtTime t: TimeInterval) {
        if !isDragging {
            if abs(velX) >= 0.0001 || abs(velY) >= 0.0001 {
                rotX += velX
                rotY += velY
                velX *= damping
                velY *= damping
                DispatchQueue.main.async { self.updateTransform() }
            }
        }
        
        // Only drive LOD based on camera distance, NOT tiles around cursor
        if let globe = globe {
            DispatchQueue.main.async {
                globe.updateForCameraDistance(self.distance)
            }
        }
    }
}

//////////////////////////////////////////////////////////
// MARK: - SCNView WRAPPER
//////////////////////////////////////////////////////////

class CustomSCNView: SCNView {
    var camController: CameraController?
    
    override func scrollWheel(with e: NSEvent) {
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.deltaY
        camController?.handleScroll(deltaY: dy)
    }
    
    override func magnify(with e: NSEvent) {
        camController?.handleScroll(deltaY: e.magnification * 20)
    }
    
    override func mouseDown(with e: NSEvent) {
        camController?.handlePan(location: convert(e.locationInWindow, from: nil))
    }
    
    override func mouseDragged(with e: NSEvent) {
        camController?.handlePan(location: convert(e.locationInWindow, from: nil))
    }
    
    override func mouseUp(with e: NSEvent) {
        camController?.endPan()
    }
}

//////////////////////////////////////////////////////////
// MARK: - SCENE + STARFIELD
//////////////////////////////////////////////////////////

struct SceneKitView: NSViewRepresentable {
    
    func makeNSView(context: Context) -> CustomSCNView {
        let view = CustomSCNView()
        
        let (scene, controller, cameraNode) = buildScene()
        
        view.scene = scene
        view.allowsCameraControl = false
        view.backgroundColor = .black
        view.pointOfView = cameraNode
        view.isPlaying = true
        view.camController = controller
        view.delegate = controller
        
        return view
    }
    
    func updateNSView(_ nsView: CustomSCNView, context: Context) {}
    
    // Helper: load a static Earth texture from assets if present
    func loadStaticEarthTexture() -> NSImage? {
        return NSImage(named: "earth_base")
    }

    func buildScene() -> (SCNScene, CameraController, SCNNode) {
        let scene = SCNScene()

        // Base Earth sphere: use a static Earth texture if available so there is always a globe visible
        let baseSphere = SCNSphere(radius: 1.0)
        let baseMat = SCNMaterial()
        if let earthImg = loadStaticEarthTexture() {
            baseMat.diffuse.contents = earthImg
        } else {
            baseMat.diffuse.contents = NSColor(calibratedRed: 0.02, green: 0.04, blue: 0.10, alpha: 1.0)
        }
        baseMat.isDoubleSided = false
        baseMat.lightingModel = .constant
        baseSphere.firstMaterial = baseMat

        let earthNode = SCNNode(geometry: baseSphere)
        scene.rootNode.addChildNode(earthNode)

        // Dynamic tiled globe
        let globe = DynamicTiledGlobeNode(radius: 1.0)
        globe.position = SCNVector3(0, 0, 0)
        scene.rootNode.addChildNode(globe)

        addStars(to: scene)

        let orbit = SCNNode()
        orbit.position = SCNVector3(0, 0, 0)
        scene.rootNode.addChildNode(orbit)

        let cameraNode = SCNNode()
        let camera = SCNCamera()
        camera.zNear = 0.01
        camera.zFar  = 200
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0, 3)
        orbit.addChildNode(cameraNode)

        let controller = CameraController(
            cameraNode: cameraNode,
            orbitNode: orbit,
            centerNode: earthNode,
            globe: globe
        )

        let amb = SCNLight()
        amb.type = .ambient
        amb.color = NSColor(white: 0.7, alpha: 1)
        let ambNode = SCNNode()
        ambNode.light = amb
        scene.rootNode.addChildNode(ambNode)

        let sun = SCNLight()
        sun.type = .directional
        sun.color = NSColor.white
        sun.intensity = 800
        let sunNode = SCNNode()
        sunNode.light = sun
        sunNode.position = SCNVector3(5, 3, 5)
        sunNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(sunNode)

        // Prime tiles once at initial distance
        DispatchQueue.main.async {
            globe.updateForCameraDistance(controller.distance)
        }

        return (scene, controller, cameraNode)
    }
    
    private func addStars(to scene: SCNScene) {
        let count = 800
        let radius: Double = 25.0
        
        for _ in 0..<count {
            let u = Double.random(in: -1.0...1.0)
            let theta = Double.random(in: 0...(2 * Double.pi))
            let s = sqrt(max(0.0, 1.0 - u*u))
            
            let x = Float(radius * s * cos(theta))
            let y = Float(radius * u)
            let z = Float(radius * s * sin(theta))
            
            let sphere = SCNSphere(radius: 0.02)
            let mat = SCNMaterial()
            mat.diffuse.contents = NSColor.white
            mat.lightingModel = .constant
            sphere.firstMaterial = mat
            
            let node = SCNNode(geometry: sphere)
            node.position = SCNVector3(x, y, z)
            scene.rootNode.addChildNode(node)
        }
    }
}

#Preview {
    ContentView()
}
