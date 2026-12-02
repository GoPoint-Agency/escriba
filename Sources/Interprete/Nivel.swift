import Foundation
import Accelerate

/// Nivelador de volumen (igual al de la versión Windows). Si el audio llega bajo, lo sube hasta un nivel parejo,
/// sin pasarse de `maxGain` ni saturar. Sube al instante cuando algo suena fuerte y vuelve a subir la ganancia de a
/// poco (`release` segundos) cuando el audio se pone bajo. No es seguro entre hilos: cada uno se usa desde una sola cola.
final class Agc {
    let target: Float
    let maxGain: Float
    let release: Double
    private var level: Float
    private(set) var gain: Float = 1

    init(target: Float = 0.12, maxGain: Float = 12, release: Double = 2) {
        self.target = target
        self.maxGain = maxGain
        self.release = release
        level = target
    }

    func apply(_ s: [Float]) -> [Float] {
        guard !s.isEmpty else { return s }
        var p: Float = 0
        vDSP_maxmgv(s, 1, &p, vDSP_Length(s.count))
        if p > 0.004 {                                   // solo se mide cuando hay algo sonando
            let tau = p > level ? 0.05 : release         // sube al instante, baja en un par de segundos
            level += (p - level) * Float(1 - exp(-Double(s.count) / (tau * kTR)))
        }
        gain = min(maxGain, max(1, target / max(level, 1e-4)))
        if gain == 1 { return s.map { max(-1, min(1, $0)) } }
        var g = gain, lo: Float = -1, hi: Float = 1
        var out = [Float](repeating: 0, count: s.count)
        vDSP_vsmul(s, 1, &g, &out, 1, vDSP_Length(s.count))
        vDSP_vclip(out, 1, &lo, &hi, &out, 1, vDSP_Length(s.count))
        return out
    }
}
