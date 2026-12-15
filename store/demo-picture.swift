// Renders the demo camera picture for the store screenshots: a teddy bear asleep in a crib,
// in a dim room, with the grain of a phone camera. No photo of a real child anywhere.
//
//   swift store/demo-picture.swift store/demo-picture.jpg
import AppKit
import CoreImage
import Metal
import SceneKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "demo-picture.jpg"
let size = CGSize(width: 1280, height: 960)
var rng = SystemRandomNumberGenerator()

// MARK: textures

func image(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CGImage {
	let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
	                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
	                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
	draw(ctx)
	return ctx.makeImage()!
}

/// Normal map from a height function over the unit square, tiling.
func normalMap(_ n: Int, strength: Double, _ height: (Double, Double) -> Double) -> CGImage {
	var h = [Double](repeating: 0, count: n * n)
	for y in 0..<n { for x in 0..<n { h[y * n + x] = height(Double(x) / Double(n), Double(y) / Double(n)) } }
	var px = [UInt8](repeating: 255, count: n * n * 4)
	for y in 0..<n {
		for x in 0..<n {
			let dx = h[y * n + (x + 1) % n] - h[y * n + (x + n - 1) % n]
			let dy = h[((y + 1) % n) * n + x] - h[((y + n - 1) % n) * n + x]
			var v = SIMD3(-dx * strength, -dy * strength, 1.0)
			v /= (v * v).sum().squareRoot()
			let i = (y * n + x) * 4
			px[i] = UInt8((v.x * 0.5 + 0.5) * 255)
			px[i + 1] = UInt8((v.y * 0.5 + 0.5) * 255)
			px[i + 2] = UInt8((v.z * 0.5 + 0.5) * 255)
		}
	}
	let provider = CGDataProvider(data: Data(px) as CFData)!
	return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
	               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
	               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
}

/// Sheet: pale blue cotton with small stars and moons.
let sheetTexture = image(1024, 1024) { c in
	c.setFillColor(CGColor(red: 0.80, green: 0.85, blue: 0.91, alpha: 1))
	c.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
	c.setFillColor(CGColor(red: 0.96, green: 0.92, blue: 0.74, alpha: 1))
	for row in 0..<8 {
		for col in 0..<8 {
			let x = CGFloat(col) * 128 + (row % 2 == 0 ? 32 : 96)
			let y = CGFloat(row) * 128 + 64
			if (row + col) % 3 == 0 {
				// crescent moon
				c.saveGState()
				c.addEllipse(in: CGRect(x: x - 14, y: y - 14, width: 28, height: 28))
				c.addEllipse(in: CGRect(x: x - 6, y: y - 10, width: 26, height: 26))
				c.clip(using: .evenOdd)
				c.fill(CGRect(x: x - 14, y: y - 14, width: 28, height: 28))
				c.restoreGState()
			} else {
				let path = CGMutablePath()
				for i in 0..<10 {
					let r: CGFloat = i % 2 == 0 ? 11 : 4.5
					let a = CGFloat(i) * .pi / 5 - .pi / 2
					let p = CGPoint(x: x + r * cos(a), y: y + r * sin(a))
					i == 0 ? path.move(to: p) : path.addLine(to: p)
				}
				path.closeSubpath()
				c.addPath(path)
				c.fillPath()
			}
		}
	}
}

/// Blanket: dusty sage knit. Ribs run along v, with a small V stitch.
let knitTexture = image(512, 512) { c in
	c.setFillColor(CGColor(red: 0.56, green: 0.64, blue: 0.55, alpha: 1))
	c.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
	for col in 0..<32 {
		for row in 0..<32 {
			let x = CGFloat(col) * 16, y = CGFloat(row) * 16
			let shade = 0.9 + Double.random(in: 0...0.12, using: &rng)
			c.setFillColor(CGColor(red: 0.56 * shade, green: 0.64 * shade, blue: 0.55 * shade, alpha: 1))
			c.fillEllipse(in: CGRect(x: x + 1, y: y + 1, width: 7, height: 14))
			c.fillEllipse(in: CGRect(x: x + 8, y: y + 1, width: 7, height: 14))
		}
	}
}
let knitNormal = normalMap(256, strength: 6) { u, v in
	let stitch = abs(sin(u * 32 * .pi)) * (0.6 + 0.4 * abs(sin(v * 32 * .pi)))
	return stitch * 0.15
}

/// Fur: short streaks of slightly different browns.
func furTexture(_ base: (Double, Double, Double)) -> CGImage {
	image(512, 512) { c in
		c.setFillColor(CGColor(red: base.0, green: base.1, blue: base.2, alpha: 1))
		c.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
		c.setLineWidth(1.6)
		c.setLineCap(.round)
		for _ in 0..<9000 {
			let s = Double.random(in: 0.78...1.18, using: &rng)
			c.setStrokeColor(CGColor(red: min(1, base.0 * s), green: min(1, base.1 * s), blue: min(1, base.2 * s), alpha: 0.7))
			let x = CGFloat.random(in: 0...512, using: &rng), y = CGFloat.random(in: 0...512, using: &rng)
			let a = CGFloat.random(in: 1.2...1.9, using: &rng)
			c.move(to: CGPoint(x: x, y: y))
			c.addLine(to: CGPoint(x: x + 7 * cos(a), y: y + 7 * sin(a)))
			c.strokePath()
		}
	}
}
var furNoise = [Double](repeating: 0, count: 64 * 64)
for i in furNoise.indices { furNoise[i] = Double.random(in: 0...1, using: &rng) }
let furNormal = normalMap(256, strength: 1.2) { u, v in
	furNoise[(Int(v * 64) % 64) * 64 + Int(u * 64) % 64]
}

// MARK: materials

func material(_ diffuse: Any, roughness: Double = 0.9, normal: Any? = nil, scale: Float = 1) -> SCNMaterial {
	let m = SCNMaterial()
	m.lightingModel = .physicallyBased
	m.diffuse.contents = diffuse
	m.roughness.contents = roughness
	m.metalness.contents = 0.0
	if let normal = normal { m.normal.contents = normal; m.normal.intensity = 0.7 }
	for p in [m.diffuse, m.normal] {
		p.wrapS = .repeat
		p.wrapT = .repeat
		p.contentsTransform = SCNMatrix4MakeScale(CGFloat(scale), CGFloat(scale), 1)
		p.mipFilter = .linear
	}
	return m
}

let fur = material(furTexture((0.60, 0.42, 0.26)), roughness: 1, normal: furNormal, scale: 3)
let lightFur = material(furTexture((0.86, 0.74, 0.58)), roughness: 1, normal: furNormal, scale: 3)
let darkGloss = material(NSColor(calibratedRed: 0.05, green: 0.035, blue: 0.03, alpha: 1), roughness: 0.25)
let paintedWood = material(NSColor(calibratedWhite: 0.93, alpha: 1), roughness: 0.55)

// MARK: scene

let scene = SCNScene()
let root = scene.rootNode
let top: Float = 0.12   // mattress surface

func add(_ geometry: SCNGeometry, _ m: SCNMaterial, at p: SCNVector3, scale: SCNVector3 = SCNVector3(1, 1, 1),
         euler: SCNVector3 = SCNVector3(0, 0, 0), parent: SCNNode = root) {
	geometry.materials = [m]
	let n = SCNNode(geometry: geometry)
	n.position = p
	n.scale = scale
	n.eulerAngles = euler
	parent.addChildNode(n)
}

// mattress with the sheet
let mattress = SCNBox(width: 0.70, height: 0.14, length: 1.24, chamferRadius: 0.035)
add(mattress, material(sheetTexture, roughness: 0.95, scale: 2.2), at: SCNVector3(0, top - 0.07, 0))

// crib: slats along both long sides, rails on top, a floor and a wall behind
let railTop: Float = 0.55
for side: Float in [-1, 1] {
	let x = side * 0.39
	for i in 0..<15 {
		let z = Float(i) * 0.09 - 0.63
		add(SCNCylinder(radius: 0.014, height: CGFloat(railTop + 0.25)), paintedWood,
		    at: SCNVector3(x, (railTop - 0.25) / 2, z))
	}
	add(SCNBox(width: 0.045, height: 0.035, length: 1.36, chamferRadius: 0.012), paintedWood,
	    at: SCNVector3(x, railTop, 0))
}
for end: Float in [-1, 1] {
	add(SCNBox(width: 0.82, height: 0.75, length: 0.03, chamferRadius: 0.01), paintedWood,
	    at: SCNVector3(0, 0.15, end * 0.68))
}
add(SCNPlane(width: 6, height: 6), material(NSColor(calibratedRed: 0.42, green: 0.33, blue: 0.25, alpha: 1), roughness: 0.6),
    at: SCNVector3(0, -0.25, 0), euler: SCNVector3(-Float.pi / 2, 0, 0))
add(SCNPlane(width: 6, height: 4), material(NSColor(calibratedRed: 0.78, green: 0.74, blue: 0.70, alpha: 1)),
    at: SCNVector3(0.75, 1, 0), euler: SCNVector3(0, -Float.pi / 2, 0))

// blanket: a draped grid over the bear's body and legs
struct Bump { var x, z, rx, rz, h: Float }
let bumps = [Bump(x: 0.0, z: -0.10, rx: 0.10, rz: 0.13, h: 0.085),   // body
             Bump(x: -0.045, z: 0.10, rx: 0.05, rz: 0.08, h: 0.055),  // legs
             Bump(x: 0.05, z: 0.11, rx: 0.05, rz: 0.08, h: 0.05)]
let bx0: Float = -0.30, bx1: Float = 0.31, bz0: Float = -0.15, bz1: Float = 0.42
func blanketHeight(_ x: Float, _ z: Float) -> Float {
	var h: Float = 0.016
	for b in bumps {
		let d = (x - b.x) * (x - b.x) / (b.rx * b.rx) + (z - b.z) * (z - b.z) / (b.rz * b.rz)
		h = max(h, 0.016 + b.h * exp(-d * 0.9))
	}
	h += 0.007 * sin(z * 38 + x * 9) * sin(x * 21 + 1.3) + 0.004 * sin(x * 55 - z * 17)
	h += 0.02 * exp(-pow((z - bz0 - 0.035) / 0.02, 2))   // folded-over cuff
	let edge = min(x - bx0, bx1 - x, z - bz0, bz1 - z)
	if edge < 0.025 { h = 0.004 + (h - 0.004) * sqrt(max(0, edge / 0.025)) }
	return top + h
}
do {
	let nx = 120, nz = 110
	var pos: [SCNVector3] = [], uv: [CGPoint] = [], nor: [SCNVector3] = [], idx: [UInt32] = []
	for j in 0...nz {
		for i in 0...nx {
			let x = bx0 + (bx1 - bx0) * Float(i) / Float(nx)
			let z = bz0 + (bz1 - bz0) * Float(j) / Float(nz)
			pos.append(SCNVector3(x, blanketHeight(x, z), z))
			uv.append(CGPoint(x: Double(i) / Double(nx) * 2.2, y: Double(j) / Double(nz) * 2))
			let e: Float = 0.002
			let dx = (blanketHeight(x + e, z) - blanketHeight(x - e, z)) / (2 * e)
			let dz = (blanketHeight(x, z + e) - blanketHeight(x, z - e)) / (2 * e)
			let l = (dx * dx + 1 + dz * dz).squareRoot()
			nor.append(SCNVector3(-dx / l, 1 / l, -dz / l))
		}
	}
	for j in 0..<nz {
		for i in 0..<nx {
			let a = UInt32(j * (nx + 1) + i), b = a + 1, c = a + UInt32(nx + 1), d = c + 1
			idx += [a, c, b, b, c, d]
		}
	}
	let g = SCNGeometry(sources: [SCNGeometrySource(vertices: pos), SCNGeometrySource(normals: nor),
	                              SCNGeometrySource(textureCoordinates: uv)],
	                    elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
	add(g, material(knitTexture, roughness: 1, normal: knitNormal, scale: 1), at: SCNVector3(0, 0, 0))
}

// the bear, on its back, head toward -z, face turned a little toward the camera
let bear = SCNNode()
bear.eulerAngles = SCNVector3(0, 0.12, 0)
root.addChildNode(bear)
let head = SCNNode()
head.position = SCNVector3(0, top + 0.083, -0.30)
head.eulerAngles = SCNVector3(0, 0, 0.42)
bear.addChildNode(head)
add(SCNSphere(radius: 0.085), fur, at: SCNVector3(0, 0, 0), scale: SCNVector3(1, 0.9, 0.96), parent: head)
add(SCNSphere(radius: 0.04), lightFur, at: SCNVector3(0, 0.062, 0.028), scale: SCNVector3(1.15, 0.75, 0.95), parent: head)
add(SCNSphere(radius: 0.011), darkGloss, at: SCNVector3(0, 0.09, 0.034), scale: SCNVector3(1.4, 0.7, 1), parent: head)
for s: Float in [-1, 1] {
	add(SCNSphere(radius: 0.0085), darkGloss, at: SCNVector3(s * 0.033, 0.07, -0.018), parent: head)
	add(SCNSphere(radius: 0.034), fur, at: SCNVector3(s * 0.062, 0.018, -0.062), scale: SCNVector3(1, 0.55, 1), parent: head)
	add(SCNSphere(radius: 0.02), lightFur, at: SCNVector3(s * 0.062, 0.034, -0.062), scale: SCNVector3(1, 0.4, 1), parent: head)
}

/// A capsule from a to b, lying on top of the blanket.
func limb(_ ax: Float, _ az: Float, _ bx: Float, _ bz: Float, radius: Float) {
	let a = SCNVector3(ax, blanketHeight(ax, az) + radius * 0.8, az)
	let b = SCNVector3(bx, blanketHeight(bx, bz) + radius * 0.8, bz)
	let length = Float(((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y) + (b.z - a.z) * (b.z - a.z)).squareRoot())
	let node = SCNNode()
	node.position = SCNVector3((a.x + b.x) / 2, (a.y + b.y) / 2, (a.z + b.z) / 2)
	bear.addChildNode(node)
	node.look(at: b)
	add(SCNCapsule(capRadius: CGFloat(radius), height: CGFloat(length + 2 * radius)), fur, at: SCNVector3(0, 0, 0),
	    euler: SCNVector3(Float.pi / 2, 0, 0), parent: node)
	add(SCNSphere(radius: CGFloat(radius * 0.72)), lightFur, at: SCNVector3(bx, blanketHeight(bx, bz) + radius * 1.15, bz),
	    scale: SCNVector3(1, 0.55, 1), parent: bear)
}
// arms resting on the blanket, paws on the belly
limb(-0.075, -0.165, -0.03, -0.075, radius: 0.029)
limb(0.075, -0.165, 0.035, -0.07, radius: 0.029)
// chest showing above the cuff
add(SCNSphere(radius: 0.08), fur, at: SCNVector3(0, top + 0.05, -0.17), scale: SCNVector3(1.1, 0.75, 0.6), parent: bear)

// MARK: light and camera

let window = SCNLight()
window.type = .directional
window.intensity = 650
window.color = NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.74, alpha: 1)
window.castsShadow = true
window.shadowRadius = 14
window.shadowSampleCount = 24
window.shadowMapSize = CGSize(width: 4096, height: 4096)
window.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.55)
window.orthographicScale = 1.2
let windowNode = SCNNode()
windowNode.light = window
windowNode.position = SCNVector3(1.5, 2.2, -1.0)
windowNode.look(at: SCNVector3(0, 0, 0))
root.addChildNode(windowNode)

let fill = SCNLight()
fill.type = .ambient
fill.intensity = 260
fill.color = NSColor(calibratedRed: 0.70, green: 0.76, blue: 0.95, alpha: 1)
let fillNode = SCNNode()
fillNode.light = fill
root.addChildNode(fillNode)

let cam = SCNCamera()
cam.fieldOfView = 48
cam.zNear = 0.05
cam.wantsDepthOfField = true
cam.focusDistance = 1.2
cam.fStop = 1.8
cam.wantsHDR = true
cam.exposureOffset = -0.6
cam.vignettingIntensity = 0.6
cam.vignettingPower = 0.6
let camNode = SCNNode()
camNode.camera = cam
camNode.position = SCNVector3(-0.48, 1.22, 0.06)
camNode.look(at: SCNVector3(0.03, top, -0.05))
root.addChildNode(camNode)

// MARK: render, then make it look like a phone camera in a dim room

let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice()!, options: nil)
renderer.scene = scene
renderer.pointOfView = camNode
let rendered = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
var ci = CIImage(cgImage: rendered.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
let extent = ci.extent
ci = ci.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.82, kCIInputContrastKey: 0.94,
                                                       kCIInputBrightnessKey: -0.02])
ci = ci.applyingFilter("CITemperatureAndTint", parameters: ["inputNeutral": CIVector(x: 6500, y: 0),
                                                            "inputTargetNeutral": CIVector(x: 5600, y: 0)])
let grain = CIFilter(name: "CIRandomGenerator")!.outputImage!.cropped(to: extent)
	.applyingFilter("CIColorMatrix", parameters: [
		"inputRVector": CIVector(x: 0.06, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.06, z: 0, w: 0),
		"inputBVector": CIVector(x: 0, y: 0, z: 0.06, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
		"inputBiasVector": CIVector(x: -0.03, y: -0.03, z: -0.03, w: 0)])
ci = grain.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: ci]).cropped(to: extent)
ci = ci.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 0.6]).cropped(to: extent)

let context = CIContext()
let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
let jpeg = context.jpegRepresentation(of: ci, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [quality: 0.82])!
try! jpeg.write(to: URL(fileURLWithPath: out))
print("wrote \(out), \(jpeg.count / 1024) KB")
