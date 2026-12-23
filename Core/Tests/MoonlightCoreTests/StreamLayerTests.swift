import AVFoundation
import CoreVideo
import Metal
import QuartzCore
import Testing
@testable import MoonlightCore

/// Renders ``StreamLayer/exact`` offscreen and reads back what Core Animation
/// made of known PQ levels. The offscreen numbers matched captures of the same
/// buffer from an Apple and a third-party HDR display.
@Suite @MainActor struct StreamLayerTests {
    private static let size = 64

    /// One 10-bit 4:4:4 Rec.2020 PQ frame of a single grey.
    private func frame(nits: Double) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, Self.size, Self.size, kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &created)
        let buffer = try #require(created)
        let y = pow(nits / 10_000, 0.1593017578125)
        let pq = pow((0.8359375 + 18.8515625 * y) / (1 + 18.6875 * y), 78.84375)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for (plane, code) in [(0, 64 + 876 * pq), (1, 512)] {
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            let count = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * Self.size / 2
            base.assumingMemoryBound(to: UInt16.self)
                .update(repeating: UInt16(code.rounded()) << 6, count: count)
        }
        let pqShape = Colorimetry.rec2020PQ
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, pqShape.colorPrimaries, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, pqShape.transferFunction, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, pqShape.yCbCrMatrix, .shouldPropagate)
        let space = try #require(CGColorSpace(name: pqShape.cgColorSpaceName))
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        return buffer
    }

    /// The green channel of the middle pixel, where 1.0 is SDR white.
    private func rendered(_ layer: CALayer, on device: any MTLDevice) throws -> Double {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: Self.size, height: Self.size, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let queue = try #require(device.makeCommandQueue())
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace: space,
                                                                 kCARendererMetalCommandQueue: queue])
        renderer.layer = layer
        renderer.bounds = layer.bounds
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        let fence = try #require(queue.makeCommandBuffer())
        fence.commit()
        fence.waitUntilCompleted()
        var pixel = [Float16](repeating: 0, count: 4)
        texture.getBytes(&pixel, bytesPerRow: Self.size * 8,
                         from: MTLRegionMake2D(Self.size / 2, Self.size / 2, 1, 1), mipmapLevel: 0)
        return Double(pixel[1])
    }

    /// Ten bits of PQ step by about 1% of the level, which sets the tolerance.
    @Test(arguments: [5.0, 25, 100, 203, 400, 1000])
    func pqKeepsItsRatioToReferenceWhite(nits: Double) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let layer = StreamLayer.make()
        layer.exact.isHidden = false
        layer.exact.frame = CGRect(x: 0, y: 0, width: Self.size, height: Self.size)
        #expect(ExactPresenter(layer: layer.exact).present(try frame(nits: nits)))
        layer.exact.removeFromSuperlayer()
        let expected = nits / Double(StreamLayer.pqReferenceWhiteNits)
        #expect(abs(try rendered(layer.exact, on: device) / expected - 1) < 0.02)
    }

    @Test func theExactLayerFollowsTheVideoLayersShape() {
        let layer = StreamLayer.make()
        layer.videoGravity = .resizeAspect
        for size in [CGSize(width: 300, height: 200), CGSize(width: 1720.5, height: 720),
                     .zero, CGSize(width: 1000, height: 563)] {
            layer.frame = CGRect(origin: CGPoint(x: 10, y: 20), size: size)
            layer.layoutIfNeeded()
            #expect(layer.exact.frame == CGRect(origin: .zero, size: size))
        }
        #expect(layer.exact.contentsGravity == .resizeAspect)
        layer.videoGravity = .resizeAspectFill
        #expect(layer.exact.contentsGravity == .resize)
    }

    /// Offscreen rendering has no display to raise, so this checks the request:
    /// without it, everything above 1.2x white was cut off on a real one.
    @Test func theExactLayerAsksForAllOfPQ() {
        let layer = StreamLayer.make()
        #expect(layer.exact.preferredDynamicRange == .high)
        #expect(layer.exact.contentsHeadroom * CGFloat(StreamLayer.pqReferenceWhiteNits) >= 9_999)
    }

    @Test func aBufferWithoutASurfaceIsRefused() throws {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &created)
        #expect(!ExactPresenter(layer: CALayer()).present(try #require(created)))
    }
}
