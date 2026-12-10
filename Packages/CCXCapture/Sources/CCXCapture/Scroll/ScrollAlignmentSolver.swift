import CoreGraphics
import Foundation

extension ScrollImageStitcher {
    enum PairEvaluationResult {
        case matched(sticky: ScrollStickyBounds, match: ScrollMatchResult, currentProfile: ColumnProfiles)
        case identical
        case misaligned
    }

    static func evaluateFramePair(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer,
        cachedPrevProfile: ColumnProfiles?,
        stickyLeft: Int,
        stickyRight: Int,
        lockedTop: Int,
        lockedBottom: Int,
        fallbackBottomCap: Int,
        maxAllowedMAD: Double,
        hasLockedSidebars: Bool = true,
        shouldProbeDynamicRange: Bool = false,
        onDynamicRangeProbe: (() -> Void)? = nil,
        onColumnProfileRebuild: (() -> Void)? = nil
    ) -> PairEvaluationResult {
        func runMatch(in range: (minX: Int, maxX: Int)) -> PairEvaluationResult {
            let defaultPrevRange = (previous.marginLeft, previous.width - previous.marginRight)
            let defaultCurrRange = (current.marginLeft, current.width - current.marginRight)

            let prevProf: ColumnProfiles
            if let cached = cachedPrevProfile, cached.minX == range.minX, cached.maxX == range.maxX {
                prevProf = cached
            } else {
                if range.minX != defaultPrevRange.0 || range.maxX != defaultPrevRange.1 {
                    onColumnProfileRebuild?()
                }
                prevProf = columnProfiles(for: previous, activeMinX: range.minX, activeMaxX: range.maxX)
            }
            if range.minX != defaultCurrRange.0 || range.maxX != defaultCurrRange.1 {
                onColumnProfileRebuild?()
            }
            let currProf = columnProfiles(for: current, activeMinX: range.minX, activeMaxX: range.maxX)

            let sticky = detectStickyBounds(
                prevProf: prevProf,
                currProf: currProf,
                height: previous.height
            )
            guard !sticky.isIdenticalFrame else { return .identical }

            let matchTop = max(lockedTop, sticky.stickyTop)
            let effectiveBottomCap = lockedBottom > 0
                ? max(lockedBottom, sticky.stickyBottom)
                : max(sticky.stickyBottom, fallbackBottomCap)
            let matchBottom = current.height - effectiveBottomCap
            guard let match = estimateVerticalShift(
                previous: previous,
                current: current,
                prevProf: prevProf,
                currProf: currProf,
                dynamicTop: matchTop,
                dynamicBottom: matchBottom,
                activeMinX: range.minX,
                activeMaxX: range.maxX,
                maxAllowedMAD: maxAllowedMAD
            ) else {
                return .misaligned
            }
            return .matched(sticky: sticky, match: match, currentProfile: currProf)
        }

        let baseRange = activeColumnRange(
            width: current.width,
            stickyLeft: stickyLeft,
            stickyRight: stickyRight
        )
        let baseResult = runMatch(in: baseRange)
        guard stickyLeft == 0 && stickyRight == 0 else {
            return baseResult
        }

        // Fast path: when no static sidebars are locked, reuse the precomputed default-margin
        // column profiles on `baseRange` and skip `dynamicMatchingColumnRange` + profile rebuilds
        // unless alignment confidence drops, alignment fails, or a periodic probe is due.
        let confidentMAD = hasLockedSidebars
            ? min(2.5, maxAllowedMAD * 0.35)
            : min(1.0, maxAllowedMAD * 0.15)
        switch baseResult {
        case let .matched(_, baseMatch, _):
            let confidenceDropped = baseMatch.mad > confidentMAD
            let needsPeriodicProbe = shouldProbeDynamicRange && baseMatch.mad > 0.25
            guard confidenceDropped || needsPeriodicProbe else {
                return baseResult
            }
            onDynamicRangeProbe?()
            let dynamicRange = dynamicMatchingColumnRange(
                previous: previous,
                current: current,
                minX: baseRange.minX,
                maxX: baseRange.maxX
            )
            guard dynamicRange.minX != baseRange.minX || dynamicRange.maxX != baseRange.maxX else {
                return baseResult
            }
            let dynamicResult = runMatch(in: dynamicRange)
            if case let .matched(_, dynamicMatch, _) = dynamicResult, dynamicMatch.mad < baseMatch.mad {
                return dynamicResult
            }
            return baseResult

        case .misaligned:
            onDynamicRangeProbe?()
            let dynamicRange = dynamicMatchingColumnRange(
                previous: previous,
                current: current,
                minX: baseRange.minX,
                maxX: baseRange.maxX
            )
            guard dynamicRange.minX != baseRange.minX || dynamicRange.maxX != baseRange.maxX else {
                return .misaligned
            }
            let dynamicResult = runMatch(in: dynamicRange)
            if case .matched = dynamicResult {
                return dynamicResult
            }
            return .misaligned

        case .identical:
            guard !hasLockedSidebars || shouldProbeDynamicRange else {
                return .identical
            }
            onDynamicRangeProbe?()
            let dynamicRange = dynamicMatchingColumnRange(
                previous: previous,
                current: current,
                minX: baseRange.minX,
                maxX: baseRange.maxX
            )
            guard dynamicRange.minX != baseRange.minX || dynamicRange.maxX != baseRange.maxX else {
                return .identical
            }
            let dynamicResult = runMatch(in: dynamicRange)
            if case .matched = dynamicResult {
                return dynamicResult
            }
            return .identical
        }
    }

    @inline(__always)
    static func rowSignatureDiffSum(
        prev: UnsafePointer<UInt8>,
        curr: UnsafePointer<UInt8>,
        sigW: Int
    ) -> Int {
        var diffSum = 0
        var i = 0
        while i + 16 <= sigW {
            let a = SIMD16<UInt8>(
                prev[i], prev[i + 1], prev[i + 2], prev[i + 3],
                prev[i + 4], prev[i + 5], prev[i + 6], prev[i + 7],
                prev[i + 8], prev[i + 9], prev[i + 10], prev[i + 11],
                prev[i + 12], prev[i + 13], prev[i + 14], prev[i + 15]
            )
            let b = SIMD16<UInt8>(
                curr[i], curr[i + 1], curr[i + 2], curr[i + 3],
                curr[i + 4], curr[i + 5], curr[i + 6], curr[i + 7],
                curr[i + 8], curr[i + 9], curr[i + 10], curr[i + 11],
                curr[i + 12], curr[i + 13], curr[i + 14], curr[i + 15]
            )
            let diff = pointwiseMax(a, b) &- pointwiseMin(a, b)
            diffSum += Int(SIMD16<UInt16>(truncatingIfNeeded: diff).wrappedSum())
            i += 16
        }
        while i < sigW {
            diffSum += abs(Int(prev[i]) - Int(curr[i]))
            i += 1
        }
        return diffSum
    }

    @inline(__always)
    static func rowSignatureDiffAndChanged(
        prev: UnsafePointer<UInt8>,
        curr: UnsafePointer<UInt8>,
        sigW: Int,
        changeThreshold: UInt8
    ) -> (diffSum: Int, changedSamples: Int) {
        var diffSum = 0
        var changedSamples = 0
        let thresholdVec = SIMD16<UInt8>(repeating: changeThreshold)
        let zeros = SIMD16<UInt8>(repeating: 0)
        let ones = SIMD16<UInt8>(repeating: 1)
        var i = 0
        while i + 16 <= sigW {
            let a = SIMD16<UInt8>(
                prev[i], prev[i + 1], prev[i + 2], prev[i + 3],
                prev[i + 4], prev[i + 5], prev[i + 6], prev[i + 7],
                prev[i + 8], prev[i + 9], prev[i + 10], prev[i + 11],
                prev[i + 12], prev[i + 13], prev[i + 14], prev[i + 15]
            )
            let b = SIMD16<UInt8>(
                curr[i], curr[i + 1], curr[i + 2], curr[i + 3],
                curr[i + 4], curr[i + 5], curr[i + 6], curr[i + 7],
                curr[i + 8], curr[i + 9], curr[i + 10], curr[i + 11],
                curr[i + 12], curr[i + 13], curr[i + 14], curr[i + 15]
            )
            let diff = pointwiseMax(a, b) &- pointwiseMin(a, b)
            diffSum += Int(SIMD16<UInt16>(truncatingIfNeeded: diff).wrappedSum())
            changedSamples += Int(zeros.replacing(with: ones, where: diff .>= thresholdVec).wrappedSum())
            i += 16
        }
        while i < sigW {
            let d = abs(Int(prev[i]) - Int(curr[i]))
            diffSum += d
            if d >= Int(changeThreshold) { changedSamples += 1 }
            i += 1
        }
        return (diffSum, changedSamples)
    }

    /// A coarse scan can skip the exact displacement of thin text, especially over a footer
    /// gradient. Match distinctive adjacent rows across the viewport before RGB verification.
    private static func corroboratedRowShift(
        previous: ColumnProfiles, current: ColumnProfiles, rows: Range<Int>, maxShift: Int
    ) -> Int? {
        let bands = 6
        let width = previous.sigW
        var votes = [Int: Int]()
        previous.rowSignatures.withUnsafeBufferPointer { old in
            current.rowSignatures.withUnsafeBufferPointer { new in
                guard let oldBytes = old.baseAddress, let newBytes = new.baseAddress else { return }
                for band in 0..<bands {
                    let start = rows.lowerBound + rows.count * band / bands
                    let end = min(rows.upperBound - 1, rows.lowerBound + rows.count * (band + 1) / bands)
                    guard start < end,
                          let anchor = (start..<end).max(by: { previous.rowContrast[$0] < previous.rowContrast[$1] }),
                          previous.rowContrast[anchor] > 0, anchor > rows.lowerBound else { continue }
                    let signature = oldBytes.advanced(by: anchor * width)
                    var uniqueShift: Int?
                    for shift in 1...min(maxShift, anchor - rows.lowerBound) {
                        let candidate = anchor - shift
                        guard current.rowEnergy[candidate] == previous.rowEnergy[anchor],
                              memcmp(signature, newBytes.advanced(by: candidate * width), 2 * width) == 0
                        else { continue }
                        if uniqueShift != nil {
                            uniqueShift = nil
                            break
                        }
                        uniqueShift = shift
                    }
                    if let uniqueShift { votes[uniqueShift, default: 0] += 1 }
                }
            }
        }
        let best = votes.values.max() ?? 0
        guard best >= 2 else { return nil }
        let winners = votes.filter { $0.value == best }
        return winners.count == 1 ? winners.first?.key : nil
    }

    /// Estimates the downward scroll distance `dy > 0` between `previous` and `current`
    /// inside `[dynamicTop, dynamicBottom)` using a coarse luma scan + full-RGB overlap refinement.
    public static func estimateVerticalShift(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer,
        dynamicTop: Int,
        dynamicBottom: Int,
        activeMinX: Int? = nil,
        activeMaxX: Int? = nil,
        maxAllowedMAD: Double = 8.5
    ) -> ScrollMatchResult? {
        let height = previous.height
        guard height == current.height, previous.width == current.width else { return nil }

        let prevProf = columnProfiles(for: previous, activeMinX: activeMinX, activeMaxX: activeMaxX)
        let currProf = columnProfiles(for: current, activeMinX: activeMinX, activeMaxX: activeMaxX)
        return estimateVerticalShift(
            previous: previous,
            current: current,
            prevProf: prevProf,
            currProf: currProf,
            dynamicTop: dynamicTop,
            dynamicBottom: dynamicBottom,
            activeMinX: activeMinX,
            activeMaxX: activeMaxX,
            maxAllowedMAD: maxAllowedMAD
        )
    }

    static func estimateVerticalShift(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer,
        prevProf: ColumnProfiles,
        currProf: ColumnProfiles,
        dynamicTop: Int,
        dynamicBottom: Int,
        activeMinX: Int?,
        activeMaxX: Int?,
        maxAllowedMAD: Double
    ) -> ScrollMatchResult? {
        let height = previous.height
        let sigW = prevProf.sigW
        guard height == current.height,
              previous.width == current.width,
              sigW > 0,
              sigW == currProf.sigW,
              maxAllowedMAD.isFinite,
              maxAllowedMAD > 0
        else {
            return nil
        }

        let topBound = max(0, dynamicTop)
        let bottomBound = min(height, dynamicBottom)
        let dynamicHeight = bottomBound - topBound
        guard dynamicHeight >= 48 else { return nil }

        let bandHeight = min(96, max(24, dynamicHeight / 4))
        let searchMinY = topBound + 8
        let searchMaxStart = bottomBound - bandHeight
        guard searchMaxStart >= searchMinY else { return nil }

        // Select the lowest richly textured anchor band in the dynamic viewport so large downward
        // jumps remain visible higher up in `current`. Require meaningful texture relative to the
        // best band contrast so sparse 1px card borders do not shadow rich text right above them.
        let requiredTexture = Int64(bandHeight) * 80
        let fallbackFloorY = topBound + dynamicHeight / 4
        var bandContrasts = [Int64](repeating: 0, count: searchMaxStart - searchMinY + 1)
        var runningContrast: Int64 = 0
        for y in searchMinY..<(searchMinY + bandHeight) {
            runningContrast += Int64(prevProf.rowContrast[y])
        }
        bandContrasts[0] = runningContrast
        var maxRangeContrast = runningContrast
        var bestContrastY = (searchMinY >= fallbackFloorY && runningContrast > 0) ? searchMinY : nil
        var bestContrastScore = (bestContrastY != nil) ? runningContrast : 0

        if searchMaxStart > searchMinY {
            for y in (searchMinY + 1)...searchMaxStart {
                runningContrast += Int64(prevProf.rowContrast[y + bandHeight - 1])
                runningContrast -= Int64(prevProf.rowContrast[y - 1])
                bandContrasts[y - searchMinY] = runningContrast
                if runningContrast > maxRangeContrast {
                    maxRangeContrast = runningContrast
                }
                if y >= fallbackFloorY && runningContrast > bestContrastScore {
                    bestContrastScore = runningContrast
                    bestContrastY = y
                }
            }
        }

        let effectiveTextureThreshold = max(requiredTexture, maxRangeContrast / 3)
        var anchorY: Int?
        for idx in bandContrasts.indices.reversed() {
            if bandContrasts[idx] >= effectiveTextureThreshold {
                anchorY = searchMinY + idx
                break
            }
        }
        if anchorY == nil && bestContrastY == nil {
            var fullSum: Int64 = 0
            for y in topBound..<(topBound + bandHeight) {
                fullSum += Int64(prevProf.rowContrast[y])
            }
            if fullSum > bestContrastScore {
                bestContrastScore = fullSum
                bestContrastY = topBound
            }
            if searchMaxStart > topBound {
                for y in (topBound + 1)...searchMaxStart {
                    fullSum += Int64(prevProf.rowContrast[y + bandHeight - 1])
                    fullSum -= Int64(prevProf.rowContrast[y - 1])
                    if fullSum > bestContrastScore {
                        bestContrastScore = fullSum
                        bestContrastY = y
                    }
                }
            }
        }

        // A rich paragraph near the top can scroll completely out of view. Prefer a textured
        // band farther down when that paragraph would rule out ordinary scroll distances.
        let lowerAnchor = anchorY.flatMap { $0 >= fallbackFloorY ? $0 : nil }
        guard let chosenAnchorY = lowerAnchor ?? bestContrastY ?? anchorY,
              (anchorY != nil || bestContrastScore > 0) else {
            return nil
        }

        let minOverlap = min(32, max(16, dynamicHeight / 6))
        let maxShift = min(chosenAnchorY - topBound, dynamicHeight - minOverlap)
        guard maxShift >= 1 else { return nil }

        let coarseStep = maxShift > 320 ? 4 : 2
        let rowStep = bandHeight >= 32 ? 2 : 1
        let sampledBandRows = (bandHeight + rowStep - 1) / rowStep
        let rawEarlyExit = Double(sampledBandRows * sigW) * (maxAllowedMAD * 2.5 + 4.0)
        let earlyExitTotal = rawEarlyExit.isFinite ? Int(min(rawEarlyExit, Double(Int.max / 2))) : (Int.max / 2)

        struct Candidate {
            let dy: Int
            let score: Int
        }
        var coarseScores: [Candidate] = []
        coarseScores.reserveCapacity(maxShift / coarseStep + 36)

        prevProf.rowSignatures.withUnsafeBufferPointer { prevSig in
            currProf.rowSignatures.withUnsafeBufferPointer { currSig in
                guard let prevBase = prevSig.baseAddress, let currBase = currSig.baseAddress else { return }
                var dy = 1
                while dy <= maxShift {
                    let prevStart = chosenAnchorY
                    let currStart = chosenAnchorY - dy
                    var diffSum = 0
                    var row = 0
                    while row < bandHeight {
                        let pBase = (prevStart + row) * sigW
                        let cBase = (currStart + row) * sigW
                        diffSum += rowSignatureDiffSum(
                            prev: prevBase.advanced(by: pBase),
                            curr: currBase.advanced(by: cBase),
                            sigW: sigW
                        )
                        if diffSum > earlyExitTotal { break }
                        row += rowStep
                    }
                    coarseScores.append(Candidate(dy: dy, score: diffSum))
                    dy += (dy < 32 ? 1 : coarseStep)
                }
            }
        }

        let sortedCoarse = coarseScores.sorted {
            if $0.score != $1.score { return $0.score < $1.score }
            return $0.dy < $1.dy
        }
        var topCandidates: [Int] = []
        let minPeakSeparation = max(6, coarseStep * 2)
        for cand in sortedCoarse {
            if topCandidates.allSatisfy({ abs($0 - cand.dy) >= minPeakSeparation }) {
                topCandidates.append(cand.dy)
                if topCandidates.count >= 8 { break }
            }
        }
        let smallLimit = min(48, maxShift)
        if let bestSmall = coarseScores.filter({ $0.dy <= smallLimit }).min(by: { $0.score < $1.score }),
           topCandidates.allSatisfy({ abs($0 - bestSmall.dy) >= 4 }) {
            topCandidates.append(bestSmall.dy)
        }
        if topCandidates.isEmpty {
            topCandidates.append(1)
        }

        // Evaluate fine exact integer shifts across active columns' full RGB over the entire overlap.
        let mLeft = min(max(0, activeMinX ?? previous.marginLeft), max(0, previous.width - 2))
        let mRightEdge = min(max(mLeft + 1, activeMaxX ?? (previous.width - previous.marginRight)), previous.width)
        let interiorWidth = max(1, mRightEdge - mLeft)
        let fineCols = min(96, interiorWidth)
        var colOffsets = [Int](repeating: 0, count: fineCols)
        for i in 0..<fineCols {
            let c = min(max(mLeft + (i * interiorWidth) / fineCols, 0), previous.width - 1)
            colOffsets[i] = c * 4
        }

        var candidateDys = Set<Int>()
        for centerDy in topCandidates {
            let radius = centerDy <= 32 ? 2 : coarseStep
            let lower = max(1, centerDy - radius)
            let upper = min(maxShift, centerDy + radius)
            for dy in lower...upper {
                candidateDys.insert(dy)
            }
        }
        if let independentShift = corroboratedRowShift(previous: prevProf, current: currProf,
                                                      rows: topBound..<bottomBound, maxShift: dynamicHeight - minOverlap) {
            candidateDys.insert(independentShift)
        }
        let orderedDys = candidateDys.sorted()

        var bestDy: Int?
        var bestMAD = Double.greatestFiniteMagnitude
        let prevRowBytes = previous.bytesPerRow
        let currRowBytes = current.bytesPerRow

        previous.bgraData.withUnsafeBytes { prevRaw in
            current.bgraData.withUnsafeBytes { currRaw in
                colOffsets.withUnsafeBufferPointer { colBuf in
                    guard let prevPtr = prevRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let currPtr = currRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let colPtr = colBuf.baseAddress
                    else { return }

                    let channelsPerRow = fineCols * 3
                    for dy in orderedDys {
                        let overlapRows = dynamicHeight - dy
                        guard overlapRows >= minOverlap else { continue }
                        let rowStride = max(1, overlapRows / 200)
                        let sampledRows = (overlapRows + rowStride - 1) / rowStride
                        let expectedChannels = sampledRows * channelsPerRow
                        guard expectedChannels > 0 else { continue }

                        // Exact mathematical early-exit: any candidate whose running diff already exceeds
                        // `min(maxAllowedMAD, bestMAD) * expectedChannels` can never win or pass acceptance.
                        let cutoffMAD = bestDy == nil ? maxAllowedMAD : min(maxAllowedMAD, bestMAD)
                        let rawBudget = (cutoffMAD * Double(expectedChannels)).rounded(.up)
                        let maxDiffBudget = rawBudget.isFinite ? Int(min(rawBudget, Double(Int.max / 2))) + 1 : Int.max

                        var totalAbsDiff = 0
                        var sampleChannels = 0
                        var yOffset = 0
                        var aborted = false
                        while yOffset < overlapRows {
                            let pRow = (topBound + dy + yOffset) * prevRowBytes
                            let cRow = (topBound + yOffset) * currRowBytes
                            for colIdx in 0..<fineCols {
                                let colByteOffset = colPtr[colIdx]
                                let pPx = pRow + colByteOffset
                                let cPx = cRow + colByteOffset
                                totalAbsDiff += abs(Int(prevPtr[pPx]) - Int(currPtr[cPx]))
                                totalAbsDiff += abs(Int(prevPtr[pPx + 1]) - Int(currPtr[cPx + 1]))
                                totalAbsDiff += abs(Int(prevPtr[pPx + 2]) - Int(currPtr[cPx + 2]))
                            }
                            if totalAbsDiff > maxDiffBudget {
                                aborted = true
                                break
                            }
                            sampleChannels += channelsPerRow
                            yOffset += rowStride
                        }
                        guard !aborted, sampleChannels > 0 else { continue }
                        let mad = Double(totalAbsDiff) / Double(sampleChannels)
                        // Keep the conservative bias for distant, near-tied repeats. Within
                        // one coarse step, rank individual rows by their measured RGB error.
                        let refiningPeak = bestDy.map { abs(dy - $0) <= coarseStep } ?? false
                        if bestDy == nil || mad < bestMAD - 0.35
                            || (mad < bestMAD && (refiningPeak || bestMAD > 2.0 || mad == 0)) {
                            bestMAD = mad
                            bestDy = dy
                        }
                    }
                }
            }
        }

        guard let finalDy = bestDy, finalDy >= 1, bestMAD <= maxAllowedMAD else {
            return nil
        }
        return ScrollMatchResult(dy: finalDy, mad: bestMAD)
    }
}
