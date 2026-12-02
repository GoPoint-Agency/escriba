import Foundation

/// Sala de equipo: las apps de Intérprete de una misma reunión se avisan entre sí.
///
/// Cuando un compañero habla con Intérprete, a la llamada sale su voz y la traducción. Sin sala, el Intérprete de los
/// demás compañeros toma esa traducción por alguien que habla otro idioma y la traduce de vuelta. Con sala, cada app
/// avisa «esto lo estoy emitiendo yo» (y las palabras de lo que emite) y las otras no lo traducen. Por el servidor
/// viajan solo esos avisos; el audio no.
///
/// Es el mismo protocolo, el mismo servidor y el mismo formato de código que la versión Windows (sala.py): un Mac y un
/// Windows pueden estar en la misma sala.
enum SalaCodigo {
    static let servidor = ProcessInfo.processInfo.environment["INTERPRETE_SALA_URL"] ?? "wss://sala.31-97-248-157.sslip.io"
    /// Sin 0, O, 1 ni I: se dictan por teléfono sin confundirse.
    static let letras = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    static func nuevo() -> String {
        var g = SystemRandomNumberGenerator()
        return String((0..<8).map { _ in letras.randomElement(using: &g)! })
    }

    /// Lo que la persona pega o escribe -> código válido, o cadena vacía. El servidor acepta [A-Z0-9]{6,12}.
    static func limpiar(_ texto: String?) -> String {
        let c = String((texto ?? "").uppercased().unicodeScalars.filter { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }.map(Character.init))
        return (6...12).contains(c.count) ? c : ""
    }

    static func bonito(_ c: String) -> String {
        c.count == 8 ? "\(c.prefix(4))-\(c.suffix(4))" : c
    }
}

/// Lo que se sabe de los compañeros de la sala. Sin red: se prueba sola y la usa EchoGuard.
final class Compas {
    static let cola = 1.2          // segundos que se sigue contando la voz de un compañero después de que avisa que calló
    static let vigencia = 4.0      // un «estoy hablando» sin renovar caduca (por si se pierde el aviso de que calló)
    static let memoria = 14.0      // cuánto se recuerdan las palabras que emitió un compañero

    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private var on: [Int: TimeInterval] = [:]      // compañero -> último «estoy hablando»
    private var off: TimeInterval = -1e9           // último «callé»
    private var words: [(TimeInterval, String)] = []
    private var _conectados = 0
    var conectados: Int {
        get { lock.lock(); defer { lock.unlock() }; return _conectados }
        set { lock.lock(); _conectados = newValue; lock.unlock() }
    }

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.clock = clock }

    func voz(_ quien: Int, _ habla: Bool) {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if habla { on[quien] = now } else if on.removeValue(forKey: quien) != nil { off = now }
    }

    func texto(_ palabras: [String]) {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        words += palabras.prefix(40).map { (now, $0) }
        words = Array(words.filter { now - $0.0 < Compas.memoria }.suffix(200))
    }

    func vaciar() {
        lock.lock(); defer { lock.unlock() }
        on = [:]; words = []; off = -1e9
    }

    /// Un compañero está emitiendo su traducción ahora (o recién terminó).
    func hablando() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        return on.values.contains { now - $0 < Compas.vigencia } || now - off < Compas.cola
    }

    func palabras() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        return Set(words.filter { now - $0.0 < Compas.memoria }.map(\.1))
    }
}

/// Conexión con la sala: se reconecta sola. Se puede llamar desde cualquier hilo.
final class Sala {
    let codigo: String
    let compas = Compas()
    private let url: URL
    private let q = DispatchQueue(label: "interprete.sala")
    private var task: URLSessionWebSocketTask?
    private var running = true
    private var generation = 0
    private var wait = 1.0
    private var speaking = false
    private var lastVoz: TimeInterval = 0
    private var tail = ""
    private var pinger: DispatchSourceTimer?
    private let stateLock = NSLock()
    private var connected = false
    /// Solo se cambia desde la cola `q`; se puede leer desde cualquier hilo.
    private var _conectada: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return connected }
        set { stateLock.lock(); connected = newValue; stateLock.unlock() }
    }
    var conectada: Bool { _conectada }

    /// La sala actual (nil: no está en ninguna).
    private(set) static var actual: Sala?
    private static let lock = NSLock()
    /// Se llama (en cualquier hilo) cuando cambia la conexión o la cantidad de conectados.
    static var alCambiar: (() -> Void)?

    /// Deja a la app en esa sala (y sale de la anterior). Código vacío = salir.
    @discardableResult
    static func entrar(_ codigo: String, url: String? = nil) -> Sala? {
        lock.lock(); defer { lock.unlock() }
        if let a = actual, a.codigo == codigo { return a }
        actual?.close()
        actual = codigo.isEmpty ? nil : Sala(codigo: codigo, url: url)
        return actual
    }

    init(codigo: String, url: String? = nil) {
        self.codigo = codigo
        var base = url ?? SalaCodigo.servidor
        while base.hasSuffix("/") { base.removeLast() }
        self.url = URL(string: base + "/s/" + codigo)!
        q.async { self.connect() }
    }

    private static func cambio() { Sala.alCambiar?() }

    // MARK: Lo que esta app emite

    /// Se llama a menudo (cada 50 ms): avisa al cambiar y renueva el aviso mientras dure.
    func emitiendo(_ on: Bool) {
        q.async {
            let now = ProcessInfo.processInfo.systemUptime
            if on != self.speaking || (on && now - self.lastVoz > 1.5) {
                self.speaking = on
                self.lastVoz = now
                self.send(["t": "voz", "on": on])
            }
        }
    }

    /// Texto de la traducción que esta app está emitiendo, a trozos.
    func dije(_ delta: String) {
        q.async {
            let text = Array((self.tail + delta).unicodeScalars)
            var cut = text.count
            while cut > 0 && isAlnum(text[cut - 1]) { cut -= 1 }
            var head = String.UnicodeScalarView(), rest = String.UnicodeScalarView()
            head.append(contentsOf: text[0..<cut]); rest.append(contentsOf: text[cut...].suffix(40))
            self.tail = String(rest)
            var words = Array(normWords(String(head)).filter(isStrongWord).prefix(20))
            guard !words.isEmpty else { return }
            // El servidor descarta mensajes de más de 700 caracteres.
            while words.count > 1, Sala.encode(["t": "txt", "w": words]).count > 650 { words.removeLast() }
            self.send(["t": "txt", "w": words])
        }
    }

    private static func encode(_ obj: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) else { return "" }
        return s
    }

    /// En la cola `q`. Solo con la sala conectada; si no, el aviso se pierde (como en Windows).
    private func send(_ obj: [String: Any]) {
        guard _conectada, let t = task else { return }
        let s = Sala.encode(obj)
        guard !s.isEmpty, s.count <= 700 else { return }
        t.send(.string(s)) { _ in }
    }

    // MARK: Conexión

    private func connect() {
        guard running else { return }
        generation += 1
        let gen = generation
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        let t = URLSession.shared.webSocketTask(with: req)
        t.maximumMessageSize = 4096
        task = t
        t.resume()
        receive(t, gen)
    }

    private func receive(_ t: URLSessionWebSocketTask, _ gen: Int) {
        t.receive { [weak self] result in
            guard let self else { return }
            self.q.async {
                guard gen == self.generation else { return }
                switch result {
                case .failure(let e):
                    self.dropped(e.localizedDescription)
                case .success(let m):
                    if !self._conectada {
                        // El servidor responde primero con la cantidad de conectados: recién ahí se sabe que entró.
                        self._conectada = true
                        self.wait = 1
                        log("Sala \(SalaCodigo.bonito(self.codigo)): conectada")
                        self.startPing(t, gen)
                    }
                    if case .string(let s) = m { self.recv(s) }
                    self.receive(t, gen)
                }
            }
        }
    }

    /// El servidor corta a quien no responde en 40 s; URLSession responde los ping del servidor, y además se manda uno
    /// propio cada 20 s para notar antes un corte de red.
    private func startPing(_ t: URLSessionWebSocketTask, _ gen: Int) {
        pinger?.cancel()
        let p = DispatchSource.makeTimerSource(queue: q)
        p.schedule(deadline: .now() + 20, repeating: 20)
        p.setEventHandler { [weak self] in
            guard let self, gen == self.generation else { return }
            t.sendPing { [weak self] e in
                guard let e else { return }
                self?.q.async { if gen == self?.generation { self?.dropped("sin respuesta al ping: \(e.localizedDescription)") } }
            }
        }
        p.resume()
        pinger = p
    }

    private func dropped(_ why: String) {
        pinger?.cancel(); pinger = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        generation += 1
        let was = _conectada
        _conectada = false
        compas.conectados = 0
        compas.vaciar()
        Sala.cambio()
        guard running else { return }
        if was || wait == 1 { log("Sala: sin conexión (\(why.prefix(120))), reintento en \(Int(wait)) s") }
        let w = wait
        wait = min(wait * 2, 20)
        q.asyncAfter(deadline: .now() + w) { [weak self] in self?.connect() }
    }

    private func recv(_ raw: String) {
        guard let j = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return }
        switch j["t"] as? String {
        case "sala":
            let n = (j["n"] as? NSNumber)?.intValue ?? 0
            if n != compas.conectados { log("Sala \(SalaCodigo.bonito(codigo)): \(n) conectados") }
            compas.conectados = n
            Sala.cambio()
        case "voz":
            compas.voz((j["de"] as? NSNumber)?.intValue ?? 0, (j["on"] as? Bool) ?? false)
        case "txt":
            if let w = j["w"] as? [Any] { compas.texto(w.compactMap { $0 as? String }) }
        default:
            break
        }
    }

    /// Sale de la sala: el servidor lo ve al instante y avisa a los demás.
    func close() {
        q.async {
            self.running = false
            self.generation += 1
            self.pinger?.cancel(); self.pinger = nil
            self.task?.cancel(with: .normalClosure, reason: nil)
            self.task = nil
            self._conectada = false
            self.compas.conectados = 0
            self.compas.vaciar()
            Sala.cambio()
        }
    }
}

extension Config {
    /// Sala de equipo: código compartido con los compañeros que usan Intérprete. Vacío: sin sala.
    static var roomCode: String { SalaCodigo.limpiar(settings["sala_codigo"] as? String) }
}
