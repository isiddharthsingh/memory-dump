import SwiftUI

/// The app icon's double brackets, drawn to fit so the strokes keep their
/// width while the space between them grows.
@Animatable
nonisolated struct Brackets: Shape {
  var stroke: CGFloat = 7
  var gap: CGFloat = 20
  var arm: CGFloat = 17

  func path(in rect: CGRect) -> Path {
    let half = stroke / 2
    var left = Path()
    for x in [rect.minX, rect.minX + gap] {
      left.move(to: CGPoint(x: x + arm + half, y: rect.minY + half))
      left.addLine(to: CGPoint(x: x + half, y: rect.minY + half))
      left.addLine(to: CGPoint(x: x + half, y: rect.maxY - half))
      left.addLine(to: CGPoint(x: x + arm + half, y: rect.maxY - half))
    }
    let mirror = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: rect.minX + rect.maxX, ty: 0)
    var both = left
    both.addPath(left, transform: mirror)
    return both.strokedPath(StrokeStyle(lineWidth: stroke, lineCap: .round, lineJoin: .round))
  }
}

nonisolated struct Spark: Shape {
  func path(in rect: CGRect) -> Path {
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
    }
    var path = Path()
    path.move(to: at(0.5, 0))
    path.addCurve(to: at(1, 0.5), control1: at(0.54, 0.27), control2: at(0.73, 0.46))
    path.addCurve(to: at(0.5, 1), control1: at(0.73, 0.54), control2: at(0.54, 0.73))
    path.addCurve(to: at(0, 0.5), control1: at(0.46, 0.73), control2: at(0.27, 0.54))
    path.addCurve(to: at(0.5, 0), control1: at(0.27, 0.46), control2: at(0.46, 0.27))
    path.closeSubpath()
    return path
  }
}
