import Foundation

/// One Euro filter (Casiez et al. 2012) for a scalar. Time-based (seconds), not frame-based.
public struct OneEuroFilter: Sendable {
    /// Minimum cutoff frequency in Hz (smoothing at rest).
    public var minCutoff: Double
    /// Speed coefficient: how fast the cutoff rises with signal speed.
    public var beta: Double
    /// Cutoff frequency in Hz for the derivative low-pass.
    public var derivativeCutoff: Double

    private var lastX: Double = 0
    private var lastRaw: Double = 0
    private var lastDerivative: Double = 0
    private var lastT: TimeInterval = 0
    private var initialized = false

    /// Creates a filter with the given parameters.
    public init(minCutoff: Double = 1.0, beta: Double = 0.007, derivativeCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    /// Filters sample `x` taken at time `t` (seconds); the first sample passes through unchanged.
    public mutating func filter(_ x: Double, at t: TimeInterval) -> Double {
        guard initialized else {
            initialized = true
            lastX = x
            lastRaw = x
            lastDerivative = 0
            lastT = t
            return x
        }
        let dt = t - lastT
        guard dt > 1e-9 else { return lastX }
        let rawDerivative = (x - lastRaw) / dt
        let aD = OneEuroFilter.alpha(cutoff: derivativeCutoff, dt: dt)
        lastDerivative += aD * (rawDerivative - lastDerivative)
        let cutoff = minCutoff + beta * abs(lastDerivative)
        let a = OneEuroFilter.alpha(cutoff: cutoff, dt: dt)
        lastX += a * (x - lastX)
        lastRaw = x
        lastT = t
        return lastX
    }

    /// Forgets all state; the next sample passes through unchanged.
    public mutating func reset() {
        initialized = false
        lastX = 0
        lastRaw = 0
        lastDerivative = 0
        lastT = 0
    }

    static func alpha(cutoff: Double, dt: Double) -> Double {
        let c = max(cutoff, 1e-6)
        let tau = 1.0 / (2.0 * Double.pi * c)
        return 1.0 / (1.0 + tau / dt)
    }
}

/// 2D One Euro filter (independent axes, shared parameters; speed uses the 2D derivative magnitude).
public struct OneEuroFilter2D: Sendable {
    private var minCutoff: Double
    private var beta: Double
    private var derivativeCutoff: Double
    private var lastP: Vec2 = .zero
    private var lastRaw: Vec2 = .zero
    private var lastDerivative: Vec2 = .zero
    private var lastT: TimeInterval = 0
    private var initialized = false

    /// Creates a filter with the given parameters.
    public init(minCutoff: Double = 1.0, beta: Double = 0.007, derivativeCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    /// Filters point `p` taken at time `t` (seconds); the first sample passes through unchanged.
    public mutating func filter(_ p: Vec2, at t: TimeInterval) -> Vec2 {
        guard initialized else {
            initialized = true
            lastP = p
            lastRaw = p
            lastDerivative = .zero
            lastT = t
            return p
        }
        let dt = t - lastT
        guard dt > 1e-9 else { return lastP }
        let rawDerivative = (p - lastRaw) / dt
        let aD = OneEuroFilter.alpha(cutoff: derivativeCutoff, dt: dt)
        lastDerivative += aD * (rawDerivative - lastDerivative)
        let cutoff = minCutoff + beta * lastDerivative.length
        let a = OneEuroFilter.alpha(cutoff: cutoff, dt: dt)
        lastP += a * (p - lastP)
        lastRaw = p
        lastT = t
        return lastP
    }

    /// Forgets all state; the next sample passes through unchanged.
    public mutating func reset() {
        initialized = false
        lastP = .zero
        lastRaw = .zero
        lastDerivative = .zero
        lastT = 0
    }
}
