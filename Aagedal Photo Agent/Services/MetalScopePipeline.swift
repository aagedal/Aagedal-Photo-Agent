import Metal
import os
import QuartzCore

nonisolated private let scopePipelineLog = Logger(
    subsystem: "com.aagedal.photo-agent", category: "MetalScopePipeline"
)

/// Swift-side mirror of the Metal `ScopeParams` struct.
struct ScopeParams {
    var outputWidth: UInt32 = 0
    var outputHeight: UInt32 = 0
    var dataWidth: UInt32 = 0
    var levels: UInt32 = 0
    var labelMargin: UInt32 = 0
    var verticalMargin: UInt32 = 0
    var sampleWidth: UInt32 = 0
    var sampleHeight: UInt32 = 0
    var scaleMode: UInt32 = 0
    var channelCount: UInt32 = 0
    var channelWidth: UInt32 = 0
    var channelGap: UInt32 = 0
    var cropLeft: Float = 0
    var cropTop: Float = 0
    var cropRight: Float = 1
    var cropBottom: Float = 1
    var clipMode: UInt32 = 0      // 0=unclipped, 1=clipped
    var targetGamut: UInt32 = 0   // 0=sRGB, 1=displayP3, 2=rec2020, 3=adobeRGB
    var displayGamut: UInt32 = 0  // gamut index for display capability indicator (same encoding)
}

/// Manages Metal compute pipelines for real-time scope rendering (waveform, parade, vectorscope).
///
/// Reads from MetalEditPipeline's shared source texture and edit params to avoid
/// GPU→CPU readback. Renders scope at 720×720 to an intermediate texture, then
/// blits to the drawable at whatever size the MTKView provides.
final class MetalScopePipeline: @unchecked Sendable {

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue

    // Compute pipeline states
    private let waveformAccumulateState: MTLComputePipelineState
    private let paradeAccumulateState: MTLComputePipelineState
    private let vectorscopeAccumulateState: MTLComputePipelineState
    private let chromaticityAccumulateState: MTLComputePipelineState
    private let waveformRenderState: MTLComputePipelineState
    private let paradeRenderState: MTLComputePipelineState
    private let vectorscopeRenderState: MTLComputePipelineState
    private let chromaticityBackgroundState: MTLComputePipelineState
    private let chromaticityRenderState: MTLComputePipelineState
    private let findMaxCountState: MTLComputePipelineState

    // Render pipeline for blit
    private let blitPipelineState: MTLRenderPipelineState

    // Buffers
    nonisolated(unsafe) private let binBuffer: MTLBuffer
    nonisolated(unsafe) private let maxCountBuffer: MTLBuffer
    /// Zero-filled mask params buffer used when the edit pipeline passes no mask buffer,
    /// so compute buffer index 3 is always bound.
    nonisolated(unsafe) private let emptyMaskBuffer: MTLBuffer
    /// Zero-filled HSL params buffer used when the edit pipeline has no HSL buffer.
    nonisolated(unsafe) private let emptyHSLBuffer: MTLBuffer
    /// Fallback layer-order buffer (all global-sentinel) bound when the edit pipeline passes
    /// none, so index 5 is never unbound. Real ordering comes from the edit pipeline's buffer.
    nonisolated(unsafe) private let emptyOrderBuffer: MTLBuffer
    /// Half-degree radial lookup for constant-time spectral-locus limiting in the Gamut scope.
    nonisolated(unsafe) private let spectralBoundaryBuffer: MTLBuffer

    // Output texture (720×720, reused)
    nonisolated(unsafe) let outputTexture: MTLTexture
    /// Cached static CIE chromaticity diagram background (regenerated only when target/display gamut changes).
    nonisolated(unsafe) private let chromaticityBackgroundTexture: MTLTexture
    private let encodeLock = NSLock()
    nonisolated(unsafe) private var cachedChromaticityKey: (targetGamut: UInt32, displayGamut: UInt32)?
    /// 1×1×1 zeroed R16Float texture array bound when no Brush/AI mask alpha array exists.
    nonisolated(unsafe) private let emptyBrushAlphaTexture: MTLTexture

    private let outputSize: Int = 720

    /// Reference size the layout constants were designed for.
    private static nonisolated let refSize: Float = 720
    /// Upper bound on vertical sample rows per frame (matching CPU `ScopeRenderService.maxSampleRows`)
    /// so ultra-tall stitched panoramas cannot dispatch millions of threads at 120 Hz.
    private static nonisolated let maxSampleRows: UInt32 = 2048

    nonisolated init?(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue

        let cache = MetalPipelineStateCache.shared
        guard let wfAccum = cache.computePipelineState(device: device, functionName: "waveformAccumulate"),
              let parAccum = cache.computePipelineState(device: device, functionName: "paradeAccumulate"),
              let vsAccum = cache.computePipelineState(device: device, functionName: "vectorscopeAccumulate"),
              let chromAccum = cache.computePipelineState(device: device, functionName: "chromaticityAccumulate"),
              let wfRender = cache.computePipelineState(device: device, functionName: "waveformRender"),
              let parRender = cache.computePipelineState(device: device, functionName: "paradeRender"),
              let vsRender = cache.computePipelineState(device: device, functionName: "vectorscopeRender"),
              let chromBg = cache.computePipelineState(device: device, functionName: "chromaticityBackground"),
              let chromRender = cache.computePipelineState(device: device, functionName: "chromaticityRender"),
              let findMax = cache.computePipelineState(device: device, functionName: "scopeFindMaxCount"),
              let blitState = cache.renderPipelineState(
                  device: device,
                  vertexName: "scopeBlitVertex",
                  fragmentName: "scopeBlitFragment",
                  pixelFormat: .bgra8Unorm
              )
        else {
            scopePipelineLog.error("MetalScopePipeline: failed to resolve cached pipeline states")
            return nil
        }

        self.waveformAccumulateState = wfAccum
        self.paradeAccumulateState = parAccum
        self.vectorscopeAccumulateState = vsAccum
        self.chromaticityAccumulateState = chromAccum
        self.waveformRenderState = wfRender
        self.paradeRenderState = parRender
        self.vectorscopeRenderState = vsRender
        self.chromaticityBackgroundState = chromBg
        self.chromaticityRenderState = chromRender
        self.findMaxCountState = findMax
        self.blitPipelineState = blitState

        // Allocate buffers — sized for worst case (vectorscope: 720×720 × 4 sections).
        // `binBuffer` and `maxCountBuffer` are only ever touched by GPU encoders.
        let maxBinBytes = outputSize * outputSize * 4 * MemoryLayout<UInt32>.size
        let boundaryRadii = ScopeRenderService.spectralBoundaryRadii
        let boundaryBuffer = boundaryRadii.withUnsafeBufferPointer { values -> MTLBuffer? in
            guard let baseAddress = values.baseAddress else { return nil }
            return device.makeBuffer(
                bytes: baseAddress,
                length: values.count * MemoryLayout<Float>.stride,
                options: .storageModeShared
            )
        }
        let orderCapacity = max(16, MetalEditPipeline.maxOrderEntries)
        guard let binBuf = device.makeBuffer(length: maxBinBytes, options: .storageModePrivate),
              let maxBuf = device.makeBuffer(length: MemoryLayout<UInt32>.size, options: .storageModePrivate),
              let emptyMask = device.makeBuffer(length: MemoryLayout<MaskParams>.stride, options: .storageModeShared),
              let emptyHSL = device.makeBuffer(length: MemoryLayout<HSLParams>.stride, options: .storageModeShared),
              let emptyOrder = device.makeBuffer(length: MemoryLayout<UInt32>.stride * orderCapacity, options: .storageModeShared),
              let boundaryBuffer
        else {
            scopePipelineLog.error("MetalScopePipeline: buffer allocation failed")
            return nil
        }
        memset(emptyMask.contents(), 0, MemoryLayout<MaskParams>.stride)
        memset(emptyHSL.contents(), 0, MemoryLayout<HSLParams>.stride)
        memset(emptyOrder.contents(), 0xFF, MemoryLayout<UInt32>.stride * orderCapacity)  // all global-sentinel
        self.binBuffer = binBuf
        self.maxCountBuffer = maxBuf
        self.emptyMaskBuffer = emptyMask
        self.emptyHSLBuffer = emptyHSL
        self.emptyOrderBuffer = emptyOrder
        self.spectralBoundaryBuffer = boundaryBuffer

        // Output texture (GPU-only: written by compute render pass, sampled by blit fragment pass).
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: outputSize,
            height: outputSize,
            mipmapped: false
        )
        texDesc.usage = [.shaderRead, .shaderWrite]
        texDesc.storageMode = .private
        guard let outTex = device.makeTexture(descriptor: texDesc),
              let bgTex = device.makeTexture(descriptor: texDesc) else {
            scopePipelineLog.error("MetalScopePipeline: output texture creation failed")
            return nil
        }
        let emptyBrushDesc = MTLTextureDescriptor()
        emptyBrushDesc.textureType = .type2DArray
        emptyBrushDesc.pixelFormat = .r16Float
        emptyBrushDesc.width = 1
        emptyBrushDesc.height = 1
        emptyBrushDesc.arrayLength = 1
        emptyBrushDesc.usage = .shaderRead
        emptyBrushDesc.storageMode = .shared
        guard let emptyBrushTex = device.makeTexture(descriptor: emptyBrushDesc) else {
            scopePipelineLog.error("MetalScopePipeline: empty brush alpha texture creation failed")
            return nil
        }
        var zeroHalf: UInt16 = 0
        emptyBrushTex.replace(
            region: MTLRegionMake2D(0, 0, 1, 1),
            mipmapLevel: 0,
            slice: 0,
            withBytes: &zeroHalf,
            bytesPerRow: MemoryLayout<UInt16>.size,
            bytesPerImage: MemoryLayout<UInt16>.size
        )
        self.outputTexture = outTex
        self.chromaticityBackgroundTexture = bgTex
        self.emptyBrushAlphaTexture = emptyBrushTex
    }

    // MARK: - Public Render

    /// Renders scope to drawable. Reads source texture and edit params from the edit pipeline.
    /// All GPU work is encoded in a single command buffer (no CPU waits).
    nonisolated func renderToDrawable(
        sourceTexture: MTLTexture,
        editParamsBuffer: MTLBuffer,
        lutTexture: MTLTexture,
        colorLUTTexture: MTLTexture,
        brushAlphaTexture: MTLTexture? = nil,
        maskBuffer: MTLBuffer?,
        hslBuffer: MTLBuffer?,
        orderBuffer: MTLBuffer?,
        mode: ScopeViewModel.ScopeMode,
        scale: WaveformScale,
        clipMode: Bool = false,
        targetGamut: UInt32 = 0,
        displayGamut: UInt32 = 0,
        cropLeft: Float = 0, cropTop: Float = 0,
        cropRight: Float = 1, cropBottom: Float = 1,
        drawable: CAMetalDrawable,
        drawableSize: CGSize
    ) -> Bool {
        encodeLock.withLock {
            guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
            var pendingChromaticityKey: (targetGamut: UInt32, displayGamut: UInt32)?
            let ok = encodeScopeCompute(
                commandBuffer: commandBuffer,
                sourceTexture: sourceTexture,
                editParamsBuffer: editParamsBuffer,
                lutTexture: lutTexture,
                colorLUTTexture: colorLUTTexture,
                brushAlphaTexture: brushAlphaTexture,
                maskBuffer: maskBuffer,
                hslBuffer: hslBuffer,
                orderBuffer: orderBuffer,
                mode: mode,
                scale: scale,
                clipMode: clipMode,
                targetGamut: targetGamut,
                displayGamut: displayGamut,
                cropLeft: cropLeft, cropTop: cropTop,
                cropRight: cropRight, cropBottom: cropBottom,
                pendingChromaticityKey: &pendingChromaticityKey
            )
            guard ok else { return false }
            let committed = encodeBlitToDrawable(
                commandBuffer: commandBuffer,
                drawable: drawable,
                drawableSize: drawableSize
            )
            if committed, let pendingChromaticityKey {
                cachedChromaticityKey = pendingChromaticityKey
            }
            return committed
        }
    }

    /// Offscreen compute-only entry point for deterministic tests and diagnostics.
    /// Copies the rendered 720×720 RGBA8 output texture into a CPU byte array.
    nonisolated func renderToPixels(
        sourceTexture: MTLTexture,
        editParamsBuffer: MTLBuffer,
        lutTexture: MTLTexture,
        colorLUTTexture: MTLTexture,
        brushAlphaTexture: MTLTexture? = nil,
        maskBuffer: MTLBuffer?,
        hslBuffer: MTLBuffer?,
        orderBuffer: MTLBuffer?,
        mode: ScopeViewModel.ScopeMode,
        scale: WaveformScale = .percentage,
        clipMode: Bool = false,
        targetGamut: UInt32 = 0,
        displayGamut: UInt32 = 0
    ) -> [UInt8]? {
        let bytesPerRow = outputSize * 4
        let byteCount = bytesPerRow * outputSize
        guard let readbackBuffer = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
            return nil
        }
        let commandBuffer: MTLCommandBuffer? = encodeLock.withLock {
            guard let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }
            var pendingChromaticityKey: (targetGamut: UInt32, displayGamut: UInt32)?
            let ok = encodeScopeCompute(
                commandBuffer: commandBuffer,
                sourceTexture: sourceTexture,
                editParamsBuffer: editParamsBuffer,
                lutTexture: lutTexture,
                colorLUTTexture: colorLUTTexture,
                brushAlphaTexture: brushAlphaTexture,
                maskBuffer: maskBuffer,
                hslBuffer: hslBuffer,
                orderBuffer: orderBuffer,
                mode: mode,
                scale: scale,
                clipMode: clipMode,
                targetGamut: targetGamut,
                displayGamut: displayGamut,
                cropLeft: 0, cropTop: 0, cropRight: 1, cropBottom: 1,
                pendingChromaticityKey: &pendingChromaticityKey
            )
            guard ok, let blit = commandBuffer.makeBlitCommandEncoder() else { return nil }
            blit.copy(
                from: outputTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: outputSize, height: outputSize, depth: 1),
                to: readbackBuffer,
                destinationOffset: 0,
                destinationBytesPerRow: bytesPerRow,
                destinationBytesPerImage: byteCount
            )
            blit.endEncoding()
            commandBuffer.commit()
            if let pendingChromaticityKey {
                cachedChromaticityKey = pendingChromaticityKey
            }
            return commandBuffer
        }
        guard let commandBuffer else { return nil }
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return nil }
        let ptr = readbackBuffer.contents().assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: ptr, count: byteCount))
    }

    private nonisolated func encodeScopeCompute(
        commandBuffer: MTLCommandBuffer,
        sourceTexture: MTLTexture,
        editParamsBuffer: MTLBuffer,
        lutTexture: MTLTexture,
        colorLUTTexture: MTLTexture,
        brushAlphaTexture: MTLTexture?,
        maskBuffer: MTLBuffer?,
        hslBuffer: MTLBuffer?,
        orderBuffer: MTLBuffer?,
        mode: ScopeViewModel.ScopeMode,
        scale: WaveformScale,
        clipMode: Bool,
        targetGamut: UInt32,
        displayGamut: UInt32,
        cropLeft: Float, cropTop: Float,
        cropRight: Float, cropBottom: Float,
        pendingChromaticityKey: inout (targetGamut: UInt32, displayGamut: UInt32)?
    ) -> Bool {
        let outW = UInt32(outputSize)
        let outH = UInt32(outputSize)
        let srcAspect = Float(sourceTexture.height) / Float(sourceTexture.width)

        // Layout metrics (matches CPU ScopeRenderService)
        let scaleF = Float(outW) / Self.refSize
        let labelMargin = UInt32(max(68 * scaleF, 24))
        let verticalMargin = UInt32(max(16 * scaleF, 4))
        let dataWidth = outW - labelMargin

        var params = ScopeParams()
        params.outputWidth = outW
        params.outputHeight = outH
        params.labelMargin = labelMargin
        params.verticalMargin = verticalMargin
        params.levels = outH
        params.scaleMode = scale == .nits ? 1 : 0
        params.cropLeft = cropLeft
        params.cropTop = cropTop
        params.cropRight = cropRight
        params.cropBottom = cropBottom

        let resolvedBrushAlpha = brushAlphaTexture ?? emptyBrushAlphaTexture

        switch mode {
        case .waveform:
            params.dataWidth = dataWidth
            params.sampleWidth = dataWidth
            params.sampleHeight = min(UInt32(max(Float(dataWidth) * srcAspect, 1)), Self.maxSampleRows)
            return encodeWaveform(commandBuffer: commandBuffer, params: params,
                                 sourceTexture: sourceTexture, editParamsBuffer: editParamsBuffer,
                                 lutTexture: lutTexture, colorLUTTexture: colorLUTTexture,
                                 brushAlphaTexture: resolvedBrushAlpha,
                                 maskBuffer: maskBuffer,
                                 hslBuffer: hslBuffer, orderBuffer: orderBuffer)

        case .parade:
            let channelCount: UInt32 = 4
            let gap: UInt32 = 2
            let totalGaps = gap * (channelCount - 1)
            let channelW = (dataWidth - totalGaps) / channelCount
            params.dataWidth = dataWidth
            params.channelWidth = channelW
            params.channelGap = gap
            params.channelCount = channelCount
            params.sampleWidth = channelW
            params.sampleHeight = min(UInt32(max(Float(channelW) * srcAspect, 1)), Self.maxSampleRows)
            return encodeParade(commandBuffer: commandBuffer, params: params,
                               sourceTexture: sourceTexture, editParamsBuffer: editParamsBuffer,
                               lutTexture: lutTexture, colorLUTTexture: colorLUTTexture,
                               brushAlphaTexture: resolvedBrushAlpha,
                               maskBuffer: maskBuffer,
                               hslBuffer: hslBuffer, orderBuffer: orderBuffer)

        case .vectorscope:
            let workSize = UInt32(min(min(outW, outH), 360))
            params.sampleWidth = workSize
            params.sampleHeight = min(UInt32(max(Float(workSize) * srcAspect, 1)), Self.maxSampleRows)
            return encodeVectorscope(commandBuffer: commandBuffer, params: params,
                                    sourceTexture: sourceTexture, editParamsBuffer: editParamsBuffer,
                                    lutTexture: lutTexture, colorLUTTexture: colorLUTTexture,
                                    brushAlphaTexture: resolvedBrushAlpha,
                                    maskBuffer: maskBuffer,
                                    hslBuffer: hslBuffer, orderBuffer: orderBuffer)

        case .chromaticity:
            let workSize = UInt32(min(min(outW, outH), 360))
            params.sampleWidth = workSize
            params.sampleHeight = min(UInt32(max(Float(workSize) * srcAspect, 1)), Self.maxSampleRows)
            params.clipMode = clipMode ? 1 : 0
            params.targetGamut = targetGamut
            params.displayGamut = displayGamut
            return encodeChromaticity(commandBuffer: commandBuffer, params: params,
                                     sourceTexture: sourceTexture, editParamsBuffer: editParamsBuffer,
                                     lutTexture: lutTexture, colorLUTTexture: colorLUTTexture,
                                     brushAlphaTexture: resolvedBrushAlpha,
                                     maskBuffer: maskBuffer,
                                     hslBuffer: hslBuffer, orderBuffer: orderBuffer,
                                     pendingChromaticityKey: &pendingChromaticityKey)
        }
    }

    /// Snapshots small shared uniform buffers inline (`setBytes`, <= 4096 B) so 120 Hz Develop
    /// slider writes never race an in-flight scope compute pass.
    private nonisolated static func bindUniformBuffer(
        _ buffer: MTLBuffer,
        index: Int,
        on encoder: MTLComputeCommandEncoder
    ) {
        if buffer.storageMode == .shared, buffer.length <= 4096 {
            encoder.setBytes(buffer.contents(), length: buffer.length, index: index)
        } else {
            encoder.setBuffer(buffer, offset: 0, index: index)
        }
    }

    // MARK: - Waveform

    private nonisolated func encodeWaveform(
        commandBuffer: MTLCommandBuffer,
        params: ScopeParams,
        sourceTexture: MTLTexture,
        editParamsBuffer: MTLBuffer,
        lutTexture: MTLTexture,
        colorLUTTexture: MTLTexture,
        brushAlphaTexture: MTLTexture,
        maskBuffer: MTLBuffer?,
        hslBuffer: MTLBuffer?,
        orderBuffer: MTLBuffer?
    ) -> Bool {
        let binCount = Int(params.dataWidth * params.levels)
        let binBufferSize = binCount * 4 * MemoryLayout<UInt32>.size  // counts + 3 color channels

        // Small per-frame constants go inline with the command (`setBytes`): the scope view draws at
        // up to 120 Hz with frames in flight, so rewriting one shared buffer could race the GPU.
        var scopeParams = params

        // Step 1: Clear bins + maxCount
        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
        blit.fill(buffer: binBuffer, range: 0..<binBufferSize, value: 0)
        blit.fill(buffer: maxCountBuffer, range: 0..<MemoryLayout<UInt32>.size, value: 0)
        blit.endEncoding()

        // Step 2: Accumulate
        guard let accum = commandBuffer.makeComputeCommandEncoder() else { return false }
        accum.setComputePipelineState(waveformAccumulateState)
        accum.setTexture(sourceTexture, index: 0)
        accum.setTexture(lutTexture, index: 1)
        accum.setTexture(colorLUTTexture, index: 2)
        accum.setTexture(brushAlphaTexture, index: 3)
        accum.setBuffer(binBuffer, offset: 0, index: 0)
        Self.bindUniformBuffer(editParamsBuffer, index: 1, on: accum)
        accum.setBytes(&scopeParams, length: MemoryLayout<ScopeParams>.stride, index: 2)
        Self.bindUniformBuffer(maskBuffer ?? emptyMaskBuffer, index: 3, on: accum)
        Self.bindUniformBuffer(hslBuffer ?? emptyHSLBuffer, index: 4, on: accum)
        Self.bindUniformBuffer(orderBuffer ?? emptyOrderBuffer, index: 5, on: accum)
        let accumGrid = MTLSize(width: Int(params.sampleWidth), height: Int(params.sampleHeight), depth: 1)
        let accumTG = MTLSize(width: 16, height: 16, depth: 1)
        accum.dispatchThreads(accumGrid, threadsPerThreadgroup: accumTG)
        accum.endEncoding()

        // Step 3: Find max count
        encodeFindMax(commandBuffer: commandBuffer, binCount: binCount)

        // Step 4: Render to output texture
        guard let render = commandBuffer.makeComputeCommandEncoder() else { return false }
        render.setComputePipelineState(waveformRenderState)
        render.setTexture(outputTexture, index: 0)
        render.setBuffer(binBuffer, offset: 0, index: 0)
        render.setBytes(&scopeParams, length: MemoryLayout<ScopeParams>.stride, index: 1)
        render.setBuffer(maxCountBuffer, offset: 0, index: 2)
        let renderGrid = MTLSize(width: Int(params.outputWidth), height: Int(params.outputHeight), depth: 1)
        render.dispatchThreads(renderGrid, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        render.endEncoding()

        return true
    }

    // MARK: - Parade

    private nonisolated func encodeParade(
        commandBuffer: MTLCommandBuffer,
        params: ScopeParams,
        sourceTexture: MTLTexture,
        editParamsBuffer: MTLBuffer,
        lutTexture: MTLTexture,
        colorLUTTexture: MTLTexture,
        brushAlphaTexture: MTLTexture,
        maskBuffer: MTLBuffer?,
        hslBuffer: MTLBuffer?,
        orderBuffer: MTLBuffer?
    ) -> Bool {
        let channelBinCount = Int(params.channelWidth * params.levels)
        let binBufferSize = channelBinCount * 4 * MemoryLayout<UInt32>.size  // 4 channels

        var scopeParams = params

        // Step 1: Clear
        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
        blit.fill(buffer: binBuffer, range: 0..<binBufferSize, value: 0)
        blit.fill(buffer: maxCountBuffer, range: 0..<MemoryLayout<UInt32>.size, value: 0)
        blit.endEncoding()

        // Step 2: Accumulate
        guard let accum = commandBuffer.makeComputeCommandEncoder() else { return false }
        accum.setComputePipelineState(paradeAccumulateState)
        accum.setTexture(sourceTexture, index: 0)
        accum.setTexture(lutTexture, index: 1)
        accum.setTexture(colorLUTTexture, index: 2)
        accum.setTexture(brushAlphaTexture, index: 3)
        accum.setBuffer(binBuffer, offset: 0, index: 0)
        Self.bindUniformBuffer(editParamsBuffer, index: 1, on: accum)
        accum.setBytes(&scopeParams, length: MemoryLayout<ScopeParams>.stride, index: 2)
        Self.bindUniformBuffer(maskBuffer ?? emptyMaskBuffer, index: 3, on: accum)
        Self.bindUniformBuffer(hslBuffer ?? emptyHSLBuffer, index: 4, on: accum)
        Self.bindUniformBuffer(orderBuffer ?? emptyOrderBuffer, index: 5, on: accum)
        let accumGrid = MTLSize(width: Int(params.channelWidth), height: Int(params.sampleHeight), depth: 1)
        accum.dispatchThreads(accumGrid, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        accum.endEncoding()

        // Step 3: Find max (across all 4 channel bins)
        encodeFindMax(commandBuffer: commandBuffer, binCount: channelBinCount * 4)

        // Step 4: Render
        guard let render = commandBuffer.makeComputeCommandEncoder() else { return false }
        render.setComputePipelineState(paradeRenderState)
        render.setTexture(outputTexture, index: 0)
        render.setBuffer(binBuffer, offset: 0, index: 0)
        render.setBytes(&scopeParams, length: MemoryLayout<ScopeParams>.stride, index: 1)
        render.setBuffer(maxCountBuffer, offset: 0, index: 2)
        let renderGrid = MTLSize(width: Int(params.outputWidth), height: Int(params.outputHeight), depth: 1)
        render.dispatchThreads(renderGrid, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        render.endEncoding()

        return true
    }

    // MARK: - Vectorscope

    private nonisolated func encodeVectorscope(
        commandBuffer: MTLCommandBuffer,
        params: ScopeParams,
        sourceTexture: MTLTexture,
        editParamsBuffer: MTLBuffer,
        lutTexture: MTLTexture,
        colorLUTTexture: MTLTexture,
        brushAlphaTexture: MTLTexture,
        maskBuffer: MTLBuffer?,
        hslBuffer: MTLBuffer?,
        orderBuffer: MTLBuffer?
    ) -> Bool {
        let pixelCount = Int(params.outputWidth * params.outputHeight)
        let binBufferSize = pixelCount * 4 * MemoryLayout<UInt32>.size

        var scopeParams = params

        // Step 1: Clear
        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
        blit.fill(buffer: binBuffer, range: 0..<binBufferSize, value: 0)
        blit.fill(buffer: maxCountBuffer, range: 0..<MemoryLayout<UInt32>.size, value: 0)
        blit.endEncoding()

        // Step 2: Accumulate
        guard let accum = commandBuffer.makeComputeCommandEncoder() else { return false }
        accum.setComputePipelineState(vectorscopeAccumulateState)
        accum.setTexture(sourceTexture, index: 0)
        accum.setTexture(lutTexture, index: 1)
        accum.setTexture(colorLUTTexture, index: 2)
        accum.setTexture(brushAlphaTexture, index: 3)
        accum.setBuffer(binBuffer, offset: 0, index: 0)
        Self.bindUniformBuffer(editParamsBuffer, index: 1, on: accum)
        accum.setBytes(&scopeParams, length: MemoryLayout<ScopeParams>.stride, index: 2)
        Self.bindUniformBuffer(maskBuffer ?? emptyMaskBuffer, index: 3, on: accum)
        Self.bindUniformBuffer(hslBuffer ?? emptyHSLBuffer, index: 4, on: accum)
        Self.bindUniformBuffer(orderBuffer ?? emptyOrderBuffer, index: 5, on: accum)
        let accumGrid = MTLSize(width: Int(params.sampleWidth), height: Int(params.sampleHeight), depth: 1)
        accum.dispatchThreads(accumGrid, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        accum.endEncoding()

        // Step 3: Find max
        encodeFindMax(commandBuffer: commandBuffer, binCount: pixelCount)

        // Step 4: Render
        guard let render = commandBuffer.makeComputeCommandEncoder() else { return false }
        render.setComputePipelineState(vectorscopeRenderState)
        render.setTexture(outputTexture, index: 0)
        render.setBuffer(binBuffer, offset: 0, index: 0)
        render.setBytes(&scopeParams, length: MemoryLayout<ScopeParams>.stride, index: 1)
        render.setBuffer(maxCountBuffer, offset: 0, index: 2)
        let renderGrid = MTLSize(width: Int(params.outputWidth), height: Int(params.outputHeight), depth: 1)
        render.dispatchThreads(renderGrid, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        render.endEncoding()

        return true
    }

    // MARK: - Chromaticity

    private nonisolated func encodeChromaticity(
        commandBuffer: MTLCommandBuffer,
        params: ScopeParams,
        sourceTexture: MTLTexture,
        editParamsBuffer: MTLBuffer,
        lutTexture: MTLTexture,
        colorLUTTexture: MTLTexture,
        brushAlphaTexture: MTLTexture,
        maskBuffer: MTLBuffer?,
        hslBuffer: MTLBuffer?,
        orderBuffer: MTLBuffer?,
        pendingChromaticityKey: inout (targetGamut: UInt32, displayGamut: UInt32)?
    ) -> Bool {
        let pixelCount = Int(params.outputWidth * params.outputHeight)
        let binBufferSize = pixelCount * 4 * MemoryLayout<UInt32>.size

        var scopeParams = params
        let renderGrid = MTLSize(width: Int(params.outputWidth), height: Int(params.outputHeight), depth: 1)
        let renderTG = MTLSize(width: 16, height: 16, depth: 1)

        // Step 0: Regenerate static CIE locus + gamut triangle background only when gamut toggles.
        // `encodeLock` is already held by the caller; commit the cache key only after `commandBuffer.commit()`.
        let needsBackgroundRebuild: Bool
        if let cached = cachedChromaticityKey,
           cached.targetGamut == params.targetGamut,
           cached.displayGamut == params.displayGamut {
            needsBackgroundRebuild = false
        } else {
            needsBackgroundRebuild = true
        }
        if needsBackgroundRebuild {
            guard let bgEncoder = commandBuffer.makeComputeCommandEncoder() else { return false }
            bgEncoder.setComputePipelineState(chromaticityBackgroundState)
            bgEncoder.setTexture(chromaticityBackgroundTexture, index: 0)
            bgEncoder.setBytes(&scopeParams, length: MemoryLayout<ScopeParams>.stride, index: 0)
            bgEncoder.dispatchThreads(renderGrid, threadsPerThreadgroup: renderTG)
            bgEncoder.endEncoding()
            pendingChromaticityKey = (params.targetGamut, params.displayGamut)
        }

        // Step 1: Clear
        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
        blit.fill(buffer: binBuffer, range: 0..<binBufferSize, value: 0)
        blit.fill(buffer: maxCountBuffer, range: 0..<MemoryLayout<UInt32>.size, value: 0)
        blit.endEncoding()

        // Step 2: Accumulate
        guard let accum = commandBuffer.makeComputeCommandEncoder() else { return false }
        accum.setComputePipelineState(chromaticityAccumulateState)
        accum.setTexture(sourceTexture, index: 0)
        accum.setTexture(lutTexture, index: 1)
        accum.setTexture(colorLUTTexture, index: 2)
        accum.setTexture(brushAlphaTexture, index: 3)
        accum.setBuffer(binBuffer, offset: 0, index: 0)
        Self.bindUniformBuffer(editParamsBuffer, index: 1, on: accum)
        accum.setBytes(&scopeParams, length: MemoryLayout<ScopeParams>.stride, index: 2)
        Self.bindUniformBuffer(maskBuffer ?? emptyMaskBuffer, index: 3, on: accum)
        Self.bindUniformBuffer(hslBuffer ?? emptyHSLBuffer, index: 4, on: accum)
        Self.bindUniformBuffer(orderBuffer ?? emptyOrderBuffer, index: 5, on: accum)
        accum.setBuffer(spectralBoundaryBuffer, offset: 0, index: 6)
        let accumGrid = MTLSize(width: Int(params.sampleWidth), height: Int(params.sampleHeight), depth: 1)
        accum.dispatchThreads(accumGrid, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        accum.endEncoding()

        // Step 3: Find max
        encodeFindMax(commandBuffer: commandBuffer, binCount: pixelCount)

        // Step 4: Render (compositing onto cached static CIE background texture)
        guard let render = commandBuffer.makeComputeCommandEncoder() else { return false }
        render.setComputePipelineState(chromaticityRenderState)
        render.setTexture(outputTexture, index: 0)
        render.setTexture(chromaticityBackgroundTexture, index: 1)
        render.setBuffer(binBuffer, offset: 0, index: 0)
        render.setBytes(&scopeParams, length: MemoryLayout<ScopeParams>.stride, index: 1)
        render.setBuffer(maxCountBuffer, offset: 0, index: 2)
        render.dispatchThreads(renderGrid, threadsPerThreadgroup: renderTG)
        render.endEncoding()

        return true
    }

    // MARK: - Shared Encode Helpers

    private nonisolated func encodeFindMax(commandBuffer: MTLCommandBuffer, binCount: Int) {
        var totalCount = UInt32(binCount)

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        encoder.setComputePipelineState(findMaxCountState)
        encoder.setBuffer(binBuffer, offset: 0, index: 0)
        encoder.setBuffer(maxCountBuffer, offset: 0, index: 1)
        encoder.setBytes(&totalCount, length: MemoryLayout<UInt32>.size, index: 2)
        let tgSize = MTLSize(width: 256, height: 1, depth: 1)
        let gridSize = MTLSize(width: ((binCount + 255) / 256) * 256, height: 1, depth: 1)
        encoder.dispatchThreads(gridSize, threadsPerThreadgroup: tgSize)
        encoder.endEncoding()
    }

    private nonisolated func encodeBlitToDrawable(
        commandBuffer: MTLCommandBuffer,
        drawable: CAMetalDrawable,
        drawableSize: CGSize
    ) -> Bool {
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        passDesc.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else { return false }
        encoder.setRenderPipelineState(blitPipelineState)
        encoder.setFragmentTexture(outputTexture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
        return true
    }
}
