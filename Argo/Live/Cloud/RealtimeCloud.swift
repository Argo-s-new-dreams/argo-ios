import AVFoundation
import Foundation
import WebRTC

/// Un attrezzo (function calling) del modello Realtime.
struct AttrezzoCloud {
    let nome: String
    let descrizione: String
    let parametri: [String: Any]
}

/// Argo Live in cloud (laboratorio): conversazione voce a voce con un modello **GPT Realtime** sulla risorsa Azure
/// OpenAI dell'azienda, via **WebRTC** (indicato da Microsoft per le app). Nessun server di Argo:
/// 1. con il token Entra dell'utente l'app chiede `POST /openai/v1/realtime/client_secrets` → chiave temporanea;
/// 2. offerta SDP a `POST /openai/v1/realtime/calls` con la chiave temporanea → risposta SDP;
/// 3. audio sulla traccia WebRTC (eco cancellata da iOS), eventi JSON sul canale dati «oai-events».
/// Il modello capisce da solo quando hai finito (semantic VAD) e si zittisce se parli. Con Peppino usa gli attrezzi
/// (function calling) per le registrazioni e la coda delle azioni: le risposte le dà `alAttrezzo`.
@MainActor
final class RealtimeCloud: NSObject {
    enum Stato { case ascolto, sente, pensa, parla }

    typealias Attrezzo = AttrezzoCloud

    var alCambioStato: ((Stato) -> Void)?
    var allaFraseUtente: ((String) -> Void)?
    var allaRisposta: ((String) -> Void)?
    var alTestoRisposta: ((String) -> Void)?
    var alErrore: ((String) -> Void)?
    var alChiudi: (() -> Void)?
    /// Esegue un attrezzo e ritorna il testo per il modello.
    var alAttrezzo: ((String, [String: Any]) async -> String)?

    private static let fabbrica: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    private var connessione: RTCPeerConnection?
    private var canaleDati: RTCDataChannel?
    private var configurazioneSessione: [String: Any] = [:]
    private var testoInCorso = ""
    /// Istruzione per far parlare il modello per primo, appena il canale è aperto (saluto di Peppino).
    var primaIstruzione: String?

    /// Apre la sessione. `voce`: una delle voci del modello (alloy, ash, ballad, coral, cedar, echo, marin, sage, shimmer, verse).
    func avvia(config c: ConfigurazioneCloud, istruzioni: String, voce: String, attrezzi: [Attrezzo], lingua: String) async throws {
        let token = try await AccessoMicrosoft.condiviso.tokenSilenzioso(c)
        let chiave = try await chiaveTemporanea(c, token: token, istruzioni: istruzioni, voce: voce)

        configuraAudio()
        let vincoli = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        guard let pc = Self.fabbrica.peerConnection(with: config, constraints: vincoli, delegate: self) else {
            throw ErroreCloud.connessione("RTCPeerConnection")
        }
        connessione = pc
        let sorgente = Self.fabbrica.audioSource(with: RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: ["googEchoCancellation": "true", "googNoiseSuppression": "true", "googAutoGainControl": "true"]))
        let traccia = Self.fabbrica.audioTrack(with: sorgente, trackId: "argo-microfono")
        pc.add(traccia, streamIds: ["argo"])
        let canale = pc.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
        canale?.delegate = self
        canaleDati = canale

        // Dopo l'apertura del canale: attrezzi, trascrizione e riconoscimento della fine del turno
        var sessione: [String: Any] = [
            "type": "realtime",
            "instructions": istruzioni,
            "audio": [
                "input": [
                    "turn_detection": ["type": "semantic_vad", "eagerness": "low", "create_response": true, "interrupt_response": true],
                ] as [String: Any],
                "output": ["voice": voce],
            ],
        ]
        if !c.trascrizione.isEmpty {
            var input = (sessione["audio"] as! [String: Any])["input"] as! [String: Any]
            input["transcription"] = ["model": c.trascrizione, "language": String(lingua.prefix(2))]
            sessione["audio"] = ["input": input, "output": ["voice": voce]]
        }
        if !attrezzi.isEmpty {
            sessione["tools"] = attrezzi.map { a in
                ["type": "function", "name": a.nome, "description": a.descrizione, "parameters": a.parametri] as [String: Any]
            }
            sessione["tool_choice"] = "auto"
        }
        configurazioneSessione = sessione

        let offerta = try await offertaLocale(pc)
        let risposta = try await negozia(c, chiave: chiave, sdp: offerta.sdp)
        try await impostaRemota(pc, RTCSessionDescription(type: .answer, sdp: risposta))
    }

    func chiudi() {
        canaleDati?.close()
        canaleDati = nil
        connessione?.close()
        connessione = nil
        let audio = RTCAudioSession.sharedInstance()
        audio.lockForConfiguration()
        try? audio.setActive(false)
        audio.unlockForConfiguration()
    }

    /// Ferma la risposta in corso (pulsante «Zitto»).
    func zitto() {
        invia(["type": "response.cancel"])
        invia(["type": "output_audio_buffer.clear"])
    }

    // MARK: Rete

    private func chiaveTemporanea(_ c: ConfigurazioneCloud, token: String, istruzioni: String, voce: String) async throws -> String {
        guard let url = URL(string: c.base + "/openai/v1/realtime/client_secrets") else { throw ErroreCloud.nonConfigurato }
        var richiesta = URLRequest(url: url)
        richiesta.httpMethod = "POST"
        richiesta.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        richiesta.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let corpo: [String: Any] = ["session": [
            "type": "realtime", "model": c.deployment, "instructions": istruzioni,
            "audio": ["output": ["voice": voce]],
        ]]
        richiesta.httpBody = try JSONSerialization.data(withJSONObject: corpo)
        let (dati, risposta) = try await URLSession.shared.data(for: richiesta)
        let codice = (risposta as? HTTPURLResponse)?.statusCode ?? 0
        guard codice == 200 else { throw ErroreCloud.servizio(codice, String(decoding: dati, as: UTF8.self)) }
        guard let json = try JSONSerialization.jsonObject(with: dati) as? [String: Any] else { throw ErroreCloud.risposta }
        if let valore = json["value"] as? String { return valore }
        if let segreto = json["client_secret"] as? [String: Any], let valore = segreto["value"] as? String { return valore }
        throw ErroreCloud.risposta
    }

    private func negozia(_ c: ConfigurazioneCloud, chiave: String, sdp: String) async throws -> String {
        guard let url = URL(string: c.base + "/openai/v1/realtime/calls") else { throw ErroreCloud.nonConfigurato }
        var richiesta = URLRequest(url: url)
        richiesta.httpMethod = "POST"
        richiesta.setValue("Bearer \(chiave)", forHTTPHeaderField: "Authorization")
        richiesta.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
        richiesta.httpBody = Data(sdp.utf8)
        let (dati, risposta) = try await URLSession.shared.data(for: richiesta)
        let codice = (risposta as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(codice) else { throw ErroreCloud.servizio(codice, String(decoding: dati, as: UTF8.self)) }
        return String(decoding: dati, as: UTF8.self)
    }

    private func offertaLocale(_ pc: RTCPeerConnection) async throws -> RTCSessionDescription {
        let vincoli = RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true"], optionalConstraints: nil)
        let offerta: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.offer(for: vincoli) { sdp, errore in
                if let sdp { cont.resume(returning: sdp) } else { cont.resume(throwing: errore ?? ErroreCloud.connessione("SDP")) }
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(offerta) { errore in
                if let errore { cont.resume(throwing: errore) } else { cont.resume() }
            }
        }
        return offerta
    }

    private func impostaRemota(_ pc: RTCPeerConnection, _ sdp: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(sdp) { errore in
                if let errore { cont.resume(throwing: errore) } else { cont.resume() }
            }
        }
    }

    /// Audio come una telefonata (cancellazione dell'eco), anche in CarPlay e con il Bluetooth dell'auto.
    private func configuraAudio() {
        let audio = RTCAudioSession.sharedInstance()
        audio.lockForConfiguration()
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        config.categoryOptions = [AVAudioSession.CategoryOptions(rawValue: 0x4), .defaultToSpeaker]  // 0x4 = Bluetooth HFP (microfono dell'auto)
        try? audio.setConfiguration(config, active: true)
        audio.unlockForConfiguration()
    }

    // MARK: Eventi

    private func invia(_ evento: [String: Any]) {
        guard let canaleDati, canaleDati.readyState == .open,
              let dati = try? JSONSerialization.data(withJSONObject: evento) else { return }
        canaleDati.sendData(RTCDataBuffer(data: dati, isBinary: false))
    }

    private func ricevi(_ evento: [String: Any]) {
        guard let tipo = evento["type"] as? String else { return }
        switch tipo {
        case "input_audio_buffer.speech_started":
            alCambioStato?(.sente)
        case "input_audio_buffer.speech_stopped":
            alCambioStato?(.pensa)
        case "output_audio_buffer.started":
            alCambioStato?(.parla)
        case "output_audio_buffer.stopped", "output_audio_buffer.cleared":
            alCambioStato?(.ascolto)
        case "conversation.item.input_audio_transcription.completed":
            if let testo = evento["transcript"] as? String { allaFraseUtente?(testo) }
        case "response.output_audio_transcript.delta", "response.output_text.delta":
            if let delta = evento["delta"] as? String {
                testoInCorso += delta
                alTestoRisposta?(testoInCorso)
            }
        case "response.output_audio_transcript.done", "response.output_text.done":
            let testo = (evento["transcript"] as? String) ?? (evento["text"] as? String) ?? testoInCorso
            testoInCorso = ""
            allaRisposta?(testo)
        case "response.function_call_arguments.done":
            guard let nome = evento["name"] as? String, let id = evento["call_id"] as? String else { return }
            let argomenti = (evento["arguments"] as? String).flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            Task { @MainActor in
                let esito = await self.alAttrezzo?(nome, argomenti) ?? "ok"
                self.invia(["type": "conversation.item.create",
                            "item": ["type": "function_call_output", "call_id": id, "output": esito]])
                if nome != "chiudi_conversazione" { self.invia(["type": "response.create"]) }
            }
        case "error":
            let messaggio = ((evento["error"] as? [String: Any])?["message"] as? String) ?? "errore"
            alErrore?(messaggio)
        default:
            break
        }
    }
}

extension RealtimeCloud: RTCDataChannelDelegate {
    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        guard dataChannel.readyState == .open else { return }
        Task { @MainActor in
            self.invia(["type": "session.update", "session": self.configurazioneSessione])
            if let prima = self.primaIstruzione {
                self.invia(["type": "response.create", "response": ["instructions": prima]])
            }
            self.alCambioStato?(.ascolto)
        }
    }

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard let json = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any] else { return }
        Task { @MainActor in self.ricevi(json) }
    }
}

extension RealtimeCloud: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        guard newState == .failed || newState == .disconnected || newState == .closed else { return }
        Task { @MainActor in
            if newState == .failed { self.alErrore?("Connessione cloud persa.") }
            if newState != .closed { self.alChiudi?() }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
