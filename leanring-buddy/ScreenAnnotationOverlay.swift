//
//  ScreenAnnotationOverlay.swift
//  leanring-buddy
//
//  Hand-drawn style marks Clicky draws on top of the user's screen:
//  circles, arrows, highlight boxes, underlines and the pulsing target ring
//  used during walkthroughs — plus the red strokes the user sketches while
//  holding push-to-talk to point at something.
//
//  Shapes are stored in global AppKit coordinates (bottom-left origin) so
//  every per-screen overlay can decide whether a shape belongs to it.
//

import AppKit
import SwiftUI

enum GlobalAnnotationShape: Equatable {
    case circle(center: CGPoint, radius: CGFloat)
    case arrow(from: CGPoint, to: CGPoint)
    case box(rect: CGRect)
    case underline(from: CGPoint, to: CGPoint)
    /// Pulsing ring around the spot a walkthrough step wants clicked.
    case targetRing(center: CGPoint)

    /// The point used to decide which screen the shape lives on.
    var anchorPoint: CGPoint {
        switch self {
        case .circle(let center, _): return center
        case .arrow(_, let to): return to
        case .box(let rect): return CGPoint(x: rect.midX, y: rect.midY)
        case .underline(let from, let to): return CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
        case .targetRing(let center): return center
        }
    }
}

struct ActiveScreenAnnotation: Identifiable, Equatable {
    let id = UUID()
    let shape: GlobalAnnotationShape
    let label: String?
}

// MARK: - Per-Screen Layer

/// Renders all annotations and sketch strokes that fall on one screen.
struct ScreenAnnotationLayerView: View {
    let screenFrame: CGRect
    let annotations: [ActiveScreenAnnotation]
    let userSketchStrokes: [[CGPoint]]

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(annotations.filter { screenFrame.contains($0.shape.anchorPoint) }) { annotation in
                SingleAnnotationView(annotation: annotation, screenFrame: screenFrame)
            }

            ForEach(Array(userSketchStrokes.enumerated()), id: \.offset) { _, sketchStroke in
                UserSketchStrokeShape(globalPoints: sketchStroke, screenFrame: screenFrame)
                    .stroke(
                        Color(hex: "#FF4D4F"),
                        style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: Color(hex: "#FF4D4F").opacity(0.6), radius: 4)
            }
        }
        .frame(width: screenFrame.width, height: screenFrame.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

/// Converts a global AppKit point into this overlay's SwiftUI space (top-left origin).
private func convertGlobalPointToLocalSwiftUIPoint(_ globalPoint: CGPoint, screenFrame: CGRect) -> CGPoint {
    CGPoint(
        x: globalPoint.x - screenFrame.origin.x,
        y: (screenFrame.origin.y + screenFrame.height) - globalPoint.y
    )
}

private struct SingleAnnotationView: View {
    let annotation: ActiveScreenAnnotation
    let screenFrame: CGRect

    @State private var drawingProgress: CGFloat = 0
    @State private var labelOpacity: Double = 0
    @State private var isTargetRingPulsing = false

    private let annotationColor = DS.Colors.overlayCursorBlue

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch annotation.shape {
            case .targetRing(let globalCenter):
                let localCenter = convertGlobalPointToLocalSwiftUIPoint(globalCenter, screenFrame: screenFrame)
                Circle()
                    .stroke(annotationColor, lineWidth: 3)
                    .frame(width: 44, height: 44)
                    .scaleEffect(isTargetRingPulsing ? 1.35 : 0.85)
                    .opacity(isTargetRingPulsing ? 0.25 : 0.95)
                    .shadow(color: annotationColor, radius: 8)
                    .position(localCenter)
                    .onAppear {
                        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                            isTargetRingPulsing = true
                        }
                    }

            case .box(let globalRect):
                let localRect = convertGlobalRectToLocalRect(globalRect)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(annotationColor.opacity(0.10 * Double(drawingProgress)))
                    .frame(width: localRect.width, height: localRect.height)
                    .position(x: localRect.midX, y: localRect.midY)
                HandDrawnAnnotationShape(shape: annotation.shape, screenFrame: screenFrame, randomSeed: seedFromAnnotationIdentifier)
                    .trim(from: 0, to: drawingProgress)
                    .stroke(annotationColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .shadow(color: annotationColor.opacity(0.7), radius: 6)

            default:
                HandDrawnAnnotationShape(shape: annotation.shape, screenFrame: screenFrame, randomSeed: seedFromAnnotationIdentifier)
                    .trim(from: 0, to: drawingProgress)
                    .stroke(annotationColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .shadow(color: annotationColor.opacity(0.7), radius: 6)
            }

            if let annotationLabel = annotation.label, !annotationLabel.isEmpty {
                Text(annotationLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(annotationColor)
                            .shadow(color: annotationColor.opacity(0.5), radius: 6)
                    )
                    .fixedSize()
                    .position(labelPosition)
                    .opacity(labelOpacity)
            }
        }
        .frame(width: screenFrame.width, height: screenFrame.height, alignment: .topLeading)
        .onAppear {
            withAnimation(.easeOut(duration: 0.65)) {
                drawingProgress = 1
            }
            withAnimation(.easeIn(duration: 0.3).delay(0.45)) {
                labelOpacity = 1
            }
        }
    }

    private var seedFromAnnotationIdentifier: UInt64 {
        UInt64(truncatingIfNeeded: annotation.id.hashValue)
    }

    private func convertGlobalRectToLocalRect(_ globalRect: CGRect) -> CGRect {
        let localTopLeft = convertGlobalPointToLocalSwiftUIPoint(
            CGPoint(x: globalRect.minX, y: globalRect.maxY),
            screenFrame: screenFrame
        )
        return CGRect(x: localTopLeft.x, y: localTopLeft.y, width: globalRect.width, height: globalRect.height)
    }

    /// Labels sit just above-right of the shape so they don't cover what's being pointed at.
    private var labelPosition: CGPoint {
        let labelOffset: CGFloat = 18
        switch annotation.shape {
        case .circle(let globalCenter, let radius):
            let localCenter = convertGlobalPointToLocalSwiftUIPoint(globalCenter, screenFrame: screenFrame)
            return CGPoint(x: localCenter.x + radius * 0.8 + 30, y: localCenter.y - radius * 0.8 - labelOffset)
        case .arrow(let globalFrom, _):
            let localFrom = convertGlobalPointToLocalSwiftUIPoint(globalFrom, screenFrame: screenFrame)
            return CGPoint(x: localFrom.x, y: localFrom.y - labelOffset)
        case .box(let globalRect):
            let localRect = convertGlobalRectToLocalRect(globalRect)
            return CGPoint(x: localRect.minX + 40, y: localRect.minY - labelOffset)
        case .underline(let globalFrom, _):
            let localFrom = convertGlobalPointToLocalSwiftUIPoint(globalFrom, screenFrame: screenFrame)
            return CGPoint(x: localFrom.x + 40, y: localFrom.y + labelOffset)
        case .targetRing(let globalCenter):
            let localCenter = convertGlobalPointToLocalSwiftUIPoint(globalCenter, screenFrame: screenFrame)
            return CGPoint(x: localCenter.x + 50, y: localCenter.y - 30)
        }
    }
}

// MARK: - Hand-Drawn Geometry

/// Deterministic pseudo-random numbers so a shape's wobble stays the same
/// on every SwiftUI re-render instead of jittering.
private struct SeededRandomNumberGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        // xorshift64*
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 2_685_821_657_736_338_717
    }
}

private struct HandDrawnAnnotationShape: Shape {
    let shape: GlobalAnnotationShape
    let screenFrame: CGRect
    let randomSeed: UInt64

    func path(in rect: CGRect) -> Path {
        var randomNumberGenerator = SeededRandomNumberGenerator(seed: randomSeed)
        var path = Path()

        func wobble(_ maximumOffset: CGFloat) -> CGFloat {
            CGFloat.random(in: -maximumOffset...maximumOffset, using: &randomNumberGenerator)
        }

        func local(_ globalPoint: CGPoint) -> CGPoint {
            convertGlobalPointToLocalSwiftUIPoint(globalPoint, screenFrame: screenFrame)
        }

        switch shape {
        case .circle(let globalCenter, let radius):
            // A marker circle: slightly elliptical, slightly tilted, and it
            // overshoots its starting point like a real pen stroke.
            let center = local(globalCenter)
            let horizontalRadius = radius * (1.05 + wobble(0.06))
            let verticalRadius = radius * (0.92 + wobble(0.06))
            let startAngle = Double.random(in: 0...(2 * .pi), using: &randomNumberGenerator)
            let totalSweep = 2 * Double.pi * 1.12
            let pointCount = 48
            for pointIndex in 0...pointCount {
                let progress = Double(pointIndex) / Double(pointCount)
                let angle = startAngle + totalSweep * progress
                let radiusJitter = 1 + wobble(0.025)
                let point = CGPoint(
                    x: center.x + CGFloat(cos(angle)) * horizontalRadius * radiusJitter,
                    y: center.y + CGFloat(sin(angle)) * verticalRadius * radiusJitter
                )
                if pointIndex == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }

        case .arrow(let globalFrom, let globalTo):
            let startPoint = local(globalFrom)
            let endPoint = local(globalTo)
            let deltaX = endPoint.x - startPoint.x
            let deltaY = endPoint.y - startPoint.y
            let arrowLength = max(hypot(deltaX, deltaY), 1)
            // Bow the shaft a little to one side.
            let bendAmount = arrowLength * (0.08 + wobble(0.04))
            let controlPoint = CGPoint(
                x: (startPoint.x + endPoint.x) / 2 - deltaY / arrowLength * bendAmount,
                y: (startPoint.y + endPoint.y) / 2 + deltaX / arrowLength * bendAmount
            )
            path.move(to: startPoint)
            path.addQuadCurve(to: endPoint, control: controlPoint)

            let arrivalAngle = atan2(endPoint.y - controlPoint.y, endPoint.x - controlPoint.x)
            let headLength = min(18, arrowLength * 0.35)
            let headSpread = CGFloat.pi / 7
            let leftHeadPoint = CGPoint(
                x: endPoint.x - headLength * cos(arrivalAngle - headSpread),
                y: endPoint.y - headLength * sin(arrivalAngle - headSpread)
            )
            let rightHeadPoint = CGPoint(
                x: endPoint.x - headLength * cos(arrivalAngle + headSpread),
                y: endPoint.y - headLength * sin(arrivalAngle + headSpread)
            )
            path.move(to: leftHeadPoint)
            path.addLine(to: endPoint)
            path.addLine(to: rightHeadPoint)

        case .box(let globalRect):
            let topLeft = local(CGPoint(x: globalRect.minX, y: globalRect.maxY))
            let localRect = CGRect(x: topLeft.x, y: topLeft.y, width: globalRect.width, height: globalRect.height)
            let cornerJitter: CGFloat = 3
            let corners = [
                CGPoint(x: localRect.minX + wobble(cornerJitter), y: localRect.minY + wobble(cornerJitter)),
                CGPoint(x: localRect.maxX + wobble(cornerJitter), y: localRect.minY + wobble(cornerJitter)),
                CGPoint(x: localRect.maxX + wobble(cornerJitter), y: localRect.maxY + wobble(cornerJitter)),
                CGPoint(x: localRect.minX + wobble(cornerJitter), y: localRect.maxY + wobble(cornerJitter))
            ]
            path.move(to: corners[0])
            path.addLine(to: corners[1])
            path.addLine(to: corners[2])
            path.addLine(to: corners[3])
            path.addLine(to: corners[0])
            // Small overshoot past the starting corner.
            path.addLine(to: CGPoint(x: corners[0].x + 10, y: corners[0].y + wobble(2)))

        case .underline(let globalFrom, let globalTo):
            let startPoint = local(globalFrom)
            let endPoint = local(globalTo)
            let segmentCount = 12
            for segmentIndex in 0...segmentCount {
                let progress = CGFloat(segmentIndex) / CGFloat(segmentCount)
                let point = CGPoint(
                    x: startPoint.x + (endPoint.x - startPoint.x) * progress,
                    y: startPoint.y + (endPoint.y - startPoint.y) * progress + sin(progress * .pi * 3) * 2 + wobble(0.8)
                )
                if segmentIndex == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }

        case .targetRing:
            break
        }

        return path
    }
}

private struct UserSketchStrokeShape: Shape {
    let globalPoints: [CGPoint]
    let screenFrame: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let localPoints = globalPoints
            .filter { screenFrame.insetBy(dx: -40, dy: -40).contains($0) }
            .map { convertGlobalPointToLocalSwiftUIPoint($0, screenFrame: screenFrame) }
        guard let firstPoint = localPoints.first else { return path }
        path.move(to: firstPoint)
        for nextPoint in localPoints.dropFirst() {
            path.addLine(to: nextPoint)
        }
        return path
    }
}
