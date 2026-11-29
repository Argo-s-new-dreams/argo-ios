import CarPlay
import UIKit

/// Argo Live in CarPlay (categoria «voice-based conversational», iOS 26.4): appena apri Argo sullo schermo
/// dell'auto parte la conversazione a voce. Una sola schermata, quella vocale di Apple, che dice cosa sta facendo
/// Argo; niente testo delle risposte sullo schermo, come chiedono le regole di CarPlay. La conversazione è la
/// stessa del telefono (SessioneLive.condivisa). Si chiude con il pulsante «Chiudi» sotto l'indicatore, a voce («Chiudi Argo»,
/// «Basta così»…), passando a un'altra app di CarPlay o scollegando l'auto: così il microfono si libera e l'auto
/// esce dalla modalità telefono. Tornando su Argo riparte da sola; «Riprendi» la riapre.
/// Solo nelle build di prova (Laboratorio) e con il modello già scaricato sul telefono.
@MainActor
final class CarPlayLive: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaccia: CPInterfaceController?
    private var voce: CPVoiceControlTemplate?
    private var osservazione: Task<Void, Never>?
    private var sessione: SessioneLive { SessioneLive.condivisa }

    private static let stati: [(String, String, String)] = [
        ("spenta", "Conversazione chiusa", "pause.circle"),
        ("carico", "Preparo Argo…", "hourglass"),
        ("ascolto", "Ti ascolto", "waveform"),
        ("sento", "Ti sento", "waveform.badge.mic"),
        ("penso", "Ci penso…", "ellipsis"),
        ("parlo", "Argo risponde", "speaker.wave.2"),
        ("errore", "Qualcosa non va: riprova dal telefono", "exclamationmark.triangle"),
    ]

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        interfaccia = interfaceController
        Task { await avvia() }
    }

    /// Passi a un'altra app di CarPlay (Mappe, Musica…): chiudo, così l'auto torna all'audio normale.
    func sceneDidEnterBackground(_ scene: UIScene) {
        guard interfaccia != nil else { return }
        Task { await SessioneLive.condivisa.chiudi() }
    }

    /// Torni su Argo in CarPlay: la conversazione riparte da sola, come all'apertura.
    func sceneWillEnterForeground(_ scene: UIScene) {
        guard voce != nil, sessione.fase == .spenta else { return }
        Task { await riprendi() }
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        osservazione?.cancel()
        osservazione = nil
        voce = nil
        interfaccia = nil
        Task { await SessioneLive.condivisa.chiudi() }
    }

    private func avvia() async {
        guard await Laboratorio.attivo() else {
            mostra("Argo Live non è disponibile in questa versione di Argo.")
            return
        }
        guard ModelloLive.presente || ConfigurazioneCloud.attuale.completa else {
            mostra("Prima scarica il modello sul telefono: Parla con Argo › Scarica.")
            return
        }
        let stati = Self.stati.map { id, titolo, simbolo in
            let stato = CPVoiceControlState(identifier: id, titleVariants: [titolo], image: UIImage(systemName: simbolo),
                                            repeats: id == "ascolto" || id == "penso")
            if #available(iOS 26.4, *) {
                stato.actionButtons = [pulsante(aperta: !(id == "spenta" || id == "errore"))]
            }
            return stato
        }
        let modello = CPVoiceControlTemplate(voiceControlStates: stati)
        voce = modello
        interfaccia?.setRootTemplate(modello, animated: false, completion: nil)
        osserva()
        if sessione.fase == .spenta { await riprendi() }
    }

    private func riprendi() async {
        let preferenze = UserDefaults.standard
        let lingua = preferenze.string(forKey: "liveLingua") ?? LiveView.linguaPredefinita
        let gpu = preferenze.object(forKey: "liveGPU") as? Bool ?? true
        sessione.modoTacc = preferenze.bool(forKey: "liveTacc")
        await sessione.inizia(lingua: lingua, gpu: gpu)
    }

    /// Pulsante sotto l'indicatore vocale (iOS 26.4): «Chiudi» mentre la conversazione è aperta, «Riprendi» quando
    /// è chiusa. Ogni stato ha il suo pulsante fin dall'inizio: CarPlay non aggiorna bene i pulsanti cambiati dopo
    /// che la schermata è già mostrata (la 1.2.1 li metteva nella barra in alto e in auto non comparivano).
    @available(iOS 26.4, *)
    private func pulsante(aperta: Bool) -> CPButton {
        if aperta {
            let b = CPButton(image: UIImage(systemName: "xmark.circle.fill")!) { _ in
                Task { await SessioneLive.condivisa.chiudi() }
            }
            b.title = String(localized: "Chiudi")
            return b
        }
        let b = CPButton(image: UIImage(systemName: "play.circle.fill")!) { [weak self] _ in
            Task { await self?.riprendi() }
        }
        b.title = String(localized: "Riprendi")
        return b
    }

    /// Un messaggio fisso sulla schermata vocale (quando Live non può partire).
    private func mostra(_ testo: String) {
        let stato = CPVoiceControlState(identifier: "messaggio", titleVariants: [testo],
                                        image: UIImage(systemName: "info.circle"), repeats: false)
        let modello = CPVoiceControlTemplate(voiceControlStates: [stato])
        voce = modello
        interfaccia?.setRootTemplate(modello, animated: false, completion: nil)
    }

    private func osserva() {
        osservazione?.cancel()
        let sessione = self.sessione
        osservazione = Task { [weak self] in
            while !Task.isCancelled {
                self?.aggiornaStato()
                await withCheckedContinuation { (fatto: CheckedContinuation<Void, Never>) in
                    withObservationTracking {
                        _ = sessione.fase
                        _ = sessione.errore
                    } onChange: {
                        fatto.resume()
                    }
                }
            }
        }
    }

    private func aggiornaStato() {
        let id: String
        if sessione.errore != nil && sessione.fase == .spenta {
            id = "errore"
        } else {
            switch sessione.fase {
            case .spenta: id = "spenta"
            case .carico: id = "carico"
            case .inAscolto: id = "ascolto"
            case .sentendo: id = "sento"
            case .penso: id = "penso"
            case .parlo: id = "parlo"
            }
        }
        voce?.activateVoiceControlState(withIdentifier: id)
    }
}
