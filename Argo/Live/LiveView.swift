import AVFoundation
import CoreMedia
import Darwin
import os
import Speech
import StoreKit
import SwiftUI

/// Laboratorio: funzioni di prova visibili solo nelle build Debug (Xcode) e TestFlight, mai sull'App Store.
enum Laboratorio {
    static func attivo() async -> Bool {
#if DEBUG
        return true
#else
        guard let esito = try? await AppTransaction.shared else { return false }
        switch esito {
        case .verified(let transazione), .unverified(let transazione, _):
            return transazione.environment != .production
        }
#endif
    }
}

/// Memoria dell'app (phys_footprint, come le misure di LiteRT-LM su iOS) e memoria ancora disponibile.
enum MemoriaLive {
    static var usataMB: Int {
        var info = task_vm_info_data_t()
        var conteggio = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let esito = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(conteggio)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &conteggio)
            }
        }
        return esito == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
    }

    static var disponibileMB: Int { Int(os_proc_available_memory() / 1_048_576) }
}

struct ScambioLive: Identifiable {
    let id = UUID()
    let domanda: String
    var risposta: String
}

struct MisureLive {
    var caricamento: Double?
    var primaParola: Double?
    var primaVoce: Double?
    var prefill: Double?
    var decode: Double?
    var tokenRisposta: Int?
    var memoriaUsata = 0
    var memoriaDisponibile = 0
}

/// Conversazione continua: Argo ascolta sempre, capisce che hai finito da una pausa, risponde a voce e,
/// se parli mentre risponde, si zittisce e ti ascolta.
@MainActor
@Observable
final class SessioneLive {
    enum StatoModello: Equatable { case assente, scarico(Double), verifico, pronto, errore(String) }
    enum Fase: Equatable { case spenta, carico, inAscolto, sentendo, penso, parlo }

    /// Pausa che chiude il turno.
    static let pausaFineTurno: TimeInterval = 0.9
    /// Con Peppino si detta in più frasi: la pausa che chiude il turno è più lunga, così non parla sopra.
    static let pausaFineTurnoPeppino: TimeInterval = 1.8
    /// Parole che servono per interrompere Argo mentre parla.
    static let paroleInterruzione = 2

    var statoModello: StatoModello = ModelloLive.presente ? .pronto : .assente
    /// Taccuino Plus: la conversazione la guida Tacc (azioni per il CRM) invece che Argo libero.
    var modoTacc = false
    private(set) var regia: RegiaTacc?
    private var chiudiDopoSalvataggio = false
    var fase: Fase = .spenta
    var scambi: [ScambioLive] = []
    var misure = MisureLive()
    var errore: String?
    var ascoltato = ""

    /// Conversazione in cloud (Realtime sulla risorsa Azure OpenAI dell'azienda), scelta in automatico.
    private(set) var inCloud = false
    private var cloud: RealtimeCloud?

    private let motore = MotoreLive()
    private var canale: CanaleAudioLive?
    private var analizzatore: SpeechAnalyzer?
    private var continuazione: AsyncStream<AnalyzerInput>.Continuation?
    private var raccolta: Task<Void, Never>?
    private var sorveglianza: Task<Void, Never>?
    private var rispostaInCorso: Task<Void, Never>?
    private var scaricatore: ScaricatoreLive?

    private var lingua = "it-IT"
    private var testoFinale = ""
    private var testoVolatile = ""
    private var ultimoCambio = Date.distantPast
    private var fineAudioTurno = CMTime.zero
    private var taglio = CMTime.zero
    private var fineTurno = Date()
    private var generazioneFinita = true

    private var testoTurno: String {
        [testoFinale, testoVolatile].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Una sola conversazione per tutta l'app: la stessa sul telefono e in CarPlay.
    static let condivisa = SessioneLive()

    init() { aggiornaMemoria() }

    func aggiornaMemoria() {
        misure.memoriaUsata = MemoriaLive.usataMB
        misure.memoriaDisponibile = MemoriaLive.disponibileMB
    }

    // MARK: Modello

    func scaricaModello() {
        guard ModelloLive.spazioSufficiente else {
            errore = "Spazio insufficiente: servono circa \(ModelloLive.megabyte + 1000) MB liberi."
            return
        }
        errore = nil
        statoModello = .scarico(0)
        let scaricatore = ScaricatoreLive(
            avanzamento: { [weak self] frazione in self?.statoModello = .scarico(frazione) },
            fine: { [weak self] esito in self?.concludiScarico(esito) }
        )
        self.scaricatore = scaricatore
        scaricatore.avvia()
    }

    func annullaScarico() {
        scaricatore?.annulla()
        scaricatore = nil
        statoModello = .assente
    }

    private func concludiScarico(_ esito: Result<URL, Error>) {
        scaricatore = nil
        switch esito {
        case .failure(let errore):
            if (errore as NSError).code == NSURLErrorCancelled { return }
            statoModello = .errore(errore.localizedDescription)
        case .success(let temporaneo):
            statoModello = .verifico
            Task.detached(priority: .userInitiated) {
                let valido = (try? ModelloLive.verifica(temporaneo)) ?? false
                await MainActor.run {
                    if valido {
                        do {
                            try ModelloLive.installa(da: temporaneo)
                            self.statoModello = .pronto
                        } catch {
                            self.statoModello = .errore(error.localizedDescription)
                        }
                    } else {
                        try? FileManager.default.removeItem(at: temporaneo)
                        self.statoModello = .errore(ErroreLive.hashErrato.localizedDescription)
                    }
                }
            }
        }
    }

    func eliminaModello() async {
        await chiudi()
        motore.scarica()
        ModelloLive.elimina()
        statoModello = .assente
        misure = MisureLive()
        aggiornaMemoria()
    }

    func cambiaMotore() async {
        await chiudi()
        motore.scarica()
        misure.caricamento = nil
        aggiornaMemoria()
    }

    // MARK: Conversazione

    func inizia(lingua: String, gpu: Bool) async {
        errore = nil
        self.lingua = lingua
        // Telefono lento o Gemma assente, cloud configurato e account già collegato: si parla con il cloud
        if await SceltaCloud.usaCloud() {
            do {
                try await avviaCloud()
                return
            } catch {
                await chiudi()
                errore = "Cloud non disponibile (\(error.localizedDescription)): uso il telefono."
                guard ModelloLive.presente else { return }
            }
        }
        do {
            if !motore.caricato || motore.gpu != gpu {
                fase = .carico
                misure.caricamento = try await motore.carica(gpu: gpu)
                aggiornaMemoria()
            }
            try await motore.nuovaConversazione(lingua: lingua)
            try await avviaAscolto()
            fase = .inAscolto
            if modoTacc { avviaTacc() }
        } catch {
            await chiudi()
            self.errore = error.localizedDescription
        }
    }

    func chiudi() async {
        regia?.salvaSeCiSonoSchede()
        cloud?.chiudi()
        cloud = nil
        inCloud = false
        sorveglianza?.cancel()
        sorveglianza = nil
        interrompiRisposta()
        canale?.ferma()
        canale = nil
        continuazione?.finish()
        continuazione = nil
        await analizzatore?.cancelAndFinishNow()
        analizzatore = nil
        raccolta?.cancel()
        raccolta = nil
        testoFinale = ""
        testoVolatile = ""
        ascoltato = ""
        regia = nil
        chiudiDopoSalvataggio = false
        fase = .spenta
        aggiornaMemoria()
    }

    func nuovaConversazione() async {
        if inCloud {
            let gpu = motore.gpu
            await chiudi()
            scambi = []
            await inizia(lingua: lingua, gpu: gpu)
            return
        }
        let attiva = fase != .spenta
        interrompiRisposta()
        scambi = []
        try? await motore.nuovaConversazione(lingua: lingua)
        if attiva {
            fase = .inAscolto
            if modoTacc { avviaTacc() }
        }
    }

    /// Zittisce Argo senza chiudere la conversazione.
    func zitto() {
        cloud?.zitto()
        interrompiRisposta()
        if fase == .parlo || fase == .penso { fase = .inAscolto }
    }

    private func avviaAscolto() async throws {
        guard await CanaleAudioLive.autorizzato() else { throw ErroreLive.nonAutorizzato }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: lingua)) else {
            throw ErroreLive.linguaNonSupportata(lingua)
        }
        let trascrittore = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                             reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
        if let richiesta = try await AssetInventory.assetInstallationRequest(supporting: [trascrittore]) {
            try await richiesta.downloadAndInstall()
        }
        guard let formato = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [trascrittore]) else {
            throw ErroreLive.formatoAudio
        }
        let analizzatore = SpeechAnalyzer(modules: [trascrittore])
        let (sequenza, continuazione) = AsyncStream<AnalyzerInput>.makeStream()
        self.analizzatore = analizzatore
        self.continuazione = continuazione
        taglio = .zero
        fineAudioTurno = .zero

        raccolta = Task { [weak self] in
            do {
                for try await risultato in trascrittore.results {
                    self?.ricevi(risultato)
                }
            } catch {}
        }
        try await analizzatore.start(inputSequence: sequenza)

        let canale = CanaleAudioLive()
        canale.allaPrimaVoce = { [weak self] in
            guard let self, self.misure.primaVoce == nil else { return }
            self.misure.primaVoce = Date().timeIntervalSince(self.fineTurno)
        }
        canale.allaFineVoce = { [weak self] in
            guard let self, self.generazioneFinita, self.fase == .parlo else { return }
            self.fase = .inAscolto
        }
        try canale.avvia(formatoAnalisi: formato, continuazione: continuazione)
        canale.voce = CanaleAudioLive.scegliVoce(lingua: lingua,
                                                 identificativo: UserDefaults.standard.string(forKey: "liveVoce") ?? "",
                                                 maschile: modoTacc)
        self.canale = canale

        sorveglianza = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                self?.controllaFineTurno()
            }
        }
    }

    private func ricevi(_ risultato: SpeechTranscriber.Result) {
        // Pezzi di audio già usati in un turno precedente (arrivano dopo, come risultato definitivo): li ignoro.
        if CMTimeCompare(risultato.range.end, taglio) <= 0 { return }
        let testo = String(risultato.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        if risultato.isFinal {
            if !testo.isEmpty { testoFinale += (testoFinale.isEmpty ? "" : " ") + testo }
            testoVolatile = ""
        } else {
            testoVolatile = testo
        }
        guard !testo.isEmpty else { return }
        ultimoCambio = Date()
        if risultato.range.end.isValid { fineAudioTurno = CMTimeMaximum(fineAudioTurno, risultato.range.end) }
        ascoltato = testoTurno

        switch fase {
        case .inAscolto:
            fase = .sentendo
        case .penso, .parlo:
            let parole = testoTurno.split(whereSeparator: \.isWhitespace).count
            if parole >= Self.paroleInterruzione {
                interrompiRisposta()
                fase = .sentendo
            }
        default:
            break
        }
    }

    private func controllaFineTurno() {
        guard fase == .sentendo, !testoTurno.isEmpty,
              Date().timeIntervalSince(ultimoCambio) >= (regia != nil ? Self.pausaFineTurnoPeppino : Self.pausaFineTurno) else { return }
        let domanda = testoTurno
        taglio = fineAudioTurno
        testoFinale = ""
        testoVolatile = ""
        ascoltato = ""
        fineTurno = Date()
        if Self.comandoChiusura(domanda) {
            // Con Tacc, prima di chiudere si mette in coda quello che è stato dettato
            if let regia, regia.passo == .dialogo, regia.dialogoAperto {
                chiudiDopoSalvataggio = true
                esegui(regia.ascolta(domanda), domanda: domanda)
                return
            }
            Task { await chiudi() }
            return
        }
        if let regia {
            esegui(regia.ascolta(domanda), domanda: domanda)
            return
        }
        rispondi(domanda)
    }

    // MARK: Tacc (Taccuino Plus)

    private func avviaTacc() {
        let regia = RegiaTacc(lingua: lingua)
        self.regia = regia
        let saluto = regia.benvenuto()
        if regia.partenzaLibera, case .nuovoDialogo(let istruzioni, _, _) = regia.avviaDialogoLibero() {
            esegui(.nuovoDialogo(istruzioni: istruzioni, poi: saluto, domanda: nil), domanda: "")
        } else {
            dici(saluto)
        }
    }

    /// Una frase fissa di Tacc, detta a voce e scritta nella conversazione.
    private func dici(_ testo: String, domanda: String = "") {
        guard !testo.isEmpty else {
            if fase == .penso || fase == .sentendo { fase = .inAscolto }
            return
        }
        scambi.append(ScambioLive(domanda: domanda, risposta: testo))
        generazioneFinita = true
        canale?.pronuncia(testo, lingua: lingua)
        fase = .parlo
    }

    private func esegui(_ mossa: RegiaTacc.Mossa, domanda: String) {
        guard let regia else { return }
        switch mossa {
        case .di(let testo):
            dici(testo, domanda: domanda)
        case .modello(let testo):
            rispondi(testo, massimo: 80, istruzioni: regia.istruzioniConMemoria(escludiUltimo: true)) { regia.risposta($0) }
        case .nuovoDialogo(let istruzioni, let poi, let domandaModello):
            fase = .penso
            let precedente = rispostaInCorso
            rispostaInCorso = Task { [weak self] in
                await precedente?.value
                guard let self else { return }
                do {
                    try await self.motore.nuovaConversazione(lingua: self.lingua, istruzioni: istruzioni)
                } catch {
                    self.errore = error.localizedDescription
                }
                if let domandaModello {
                    self.rispondi(domandaModello, massimo: 80) { regia.risposta($0) }
                } else {
                    self.dici(poi, domanda: domanda)
                }
            }
        case .suggerisci(let istruzioni):
            dici(regia.frase(.guardo), domanda: domanda)
            generazioneFinita = false
            let precedente = rispostaInCorso
            rispostaInCorso = Task { [weak self] in
                await precedente?.value
                guard let self else { return }
                var frase: String
                do {
                    let risposta = try await self.motore.completa(regia.richiestaSuggerimenti(), istruzioni: istruzioni, massimo: 500)
                    if Task.isCancelled { return }
                    frase = regia.leggiSuggerimenti(risposta)
                } catch {
                    if Task.isCancelled { return }
                    self.errore = error.localizedDescription
                    frase = regia.leggiSuggerimenti("[]")
                }
                try? await self.motore.nuovaConversazione(lingua: self.lingua, istruzioni: regia.istruzioniConMemoria())
                while self.canale?.parla == true { try? await Task.sleep(for: .milliseconds(150)) }
                self.dici(frase)
            }
        case .estrai:
            dici(regia.frase(.estraggo), domanda: domanda)
            generazioneFinita = false
            let precedente = rispostaInCorso
            rispostaInCorso = Task { [weak self] in
                await precedente?.value
                guard let self else { return }
                do {
                    // Solo azioni suggerite e accettate, niente dettato: non serve il modello
                    let risposta = regia.dettatoVuoto ? "[]" : try await self.motore.completa(regia.richiestaEstrazione(),
                                                                  istruzioni: RegiaTacc.istruzioniEstrazione, massimo: 600)
                    if Task.isCancelled { return }
                    let riepilogo = regia.leggiEstrazione(risposta)
                    try? await self.motore.nuovaConversazione(lingua: self.lingua,
                                                              istruzioni: regia.istruzioniConMemoria())
                    self.dici(riepilogo)
                } catch {
                    if !Task.isCancelled { self.errore = error.localizedDescription }
                    self.generazioneFinita = true
                    if self.fase == .penso { self.fase = .inAscolto }
                }
            }
        case .salva(let testo):
            regia.salva()
            dici(testo, domanda: domanda)
            if chiudiDopoSalvataggio {
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    while self?.canale?.parla == true { try? await Task.sleep(for: .milliseconds(200)) }
                    await self?.chiudi()
                }
            }
        }
    }

    /// Frasi brevi che chiudono la conversazione a voce (anche in auto, senza toccare niente).
    static let frasiChiusura: Set<String> = [
        "chiudi", "chiudi argo", "chiudi la conversazione", "fine", "fine conversazione", "basta", "basta così",
        "basta grazie", "stop", "stop argo", "ciao argo", "arrivederci", "a posto così", "abbiamo finito",
        "close", "goodbye", "bye", "bye argo", "goodbye argo", "end conversation", "stop conversation", "that's all",
        "adiós", "adiós argo", "termina", "terminar", "para", "cierra", "fin",
        "tschüss", "tschüss argo", "beenden", "schluss", "stopp", "auf wiedersehen", "das war's",
    ]

    static func comandoChiusura(_ testo: String) -> Bool {
        let pulito = testo.lowercased()
            .components(separatedBy: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "'")))
            .joined()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard pulito.split(separator: " ").count <= 4 else { return false }
        return frasiChiusura.contains(pulito)
    }

    private func rispondi(_ domanda: String, massimo: Int = 300, istruzioni: String? = nil, alTermine: ((String) -> Void)? = nil) {
        scambi.append(ScambioLive(domanda: domanda, risposta: ""))
        let indice = scambi.count - 1
        misure.primaParola = nil
        misure.primaVoce = nil
        generazioneFinita = false
        fase = .penso
        let precedente = rispostaInCorso
        rispostaInCorso = Task { [weak self] in
            await precedente?.value
            guard let self else { return }
            var divisore = DivisoreFrasi()
            do {
                // Peppino: conversazione nuova con la memoria del dialogo, così non sfora il contesto e non perde il filo
                if let istruzioni { try await self.motore.nuovaConversazione(lingua: self.lingua, istruzioni: istruzioni) }
                for try await pezzo in try await self.motore.rispondi(domanda, lingua: self.lingua, massimo: massimo) {
                    if Task.isCancelled { break }
                    if self.misure.primaParola == nil {
                        self.misure.primaParola = Date().timeIntervalSince(self.fineTurno)
                    }
                    self.scambi[indice].risposta += pezzo
                    for frase in divisore.aggiungi(pezzo) {
                        self.canale?.pronuncia(frase, lingua: self.lingua)
                        if self.fase == .penso { self.fase = .parlo }
                    }
                }
                if !Task.isCancelled {
                    let ultima = divisore.svuota()
                    if !ultima.isEmpty {
                        self.canale?.pronuncia(ultima, lingua: self.lingua)
                        if self.fase == .penso { self.fase = .parlo }
                    }
                    alTermine?(self.scambi[indice].risposta)
                    if let info = self.motore.misure() {
                        self.misure.prefill = info.lastPrefillTokensPerSecond
                        self.misure.decode = info.lastDecodeTokensPerSecond
                        self.misure.tokenRisposta = info.lastDecodeTokenCount
                    }
                }
            } catch {
                if !Task.isCancelled { self.errore = error.localizedDescription }
            }
            self.generazioneFinita = true
            if self.fase == .penso || (self.fase == .parlo && !(self.canale?.parla ?? false)) {
                self.fase = .inAscolto
            }
            self.aggiornaMemoria()
        }
    }

    // MARK: Cloud (Realtime)

    private func avviaCloud() async throws {
        guard await CanaleAudioLive.autorizzato() else { throw ErroreLive.nonAutorizzato }
        fase = .carico
        let rt = RealtimeCloud()
        cloud = rt
        inCloud = true
        let regia: RegiaTacc? = modoTacc ? RegiaTacc(lingua: lingua) : nil
        self.regia = regia
        rt.alCambioStato = { [weak self] stato in
            guard let self, self.fase != .spenta else { return }
            switch stato {
            case .ascolto: self.fase = .inAscolto
            case .sente: self.fase = .sentendo
            case .pensa: self.fase = .penso
            case .parla: self.fase = .parlo
            }
        }
        rt.allaFraseUtente = { [weak self] testo in
            guard let self else { return }
            self.scambi.append(ScambioLive(domanda: testo, risposta: ""))
            regia?.aggiungiTurnoCloud(daUtente: true, testo: testo)
        }
        rt.allaRisposta = { [weak self] testo in
            guard let self, !testo.isEmpty else { return }
            self.scambi.append(ScambioLive(domanda: "", risposta: testo))
            regia?.aggiungiTurnoCloud(daUtente: false, testo: testo)
        }
        rt.alErrore = { [weak self] messaggio in self?.errore = messaggio }
        rt.alChiudi = { [weak self] in Task { await self?.chiudi() } }
        rt.alAttrezzo = { [weak self] nome, argomenti in
            await self?.attrezzoCloud(nome, argomenti, regia: regia) ?? ""
        }
        let istruzioni = regia.map { PeppinoCloud.istruzioni(lingua: lingua, regia: $0) }
            ?? MotoreLive.istruzioni(lingua) + PeppinoCloud.chiusura(lingua: lingua)
        let voce = UserDefaults.standard.string(forKey: "cloudVoce").flatMap { $0.isEmpty ? nil : $0 } ?? (regia != nil ? "cedar" : "marin")
        if regia != nil { rt.primaIstruzione = "Greet the user as Peppino and ask whether they want to talk about one of their recordings." }
        try await rt.avvia(config: .attuale, istruzioni: istruzioni, voce: voce,
                           attrezzi: regia != nil ? PeppinoCloud.attrezzi : [PeppinoCloud.attrezzoChiudi], lingua: lingua)
    }

    /// Gli attrezzi del modello cloud: dati dal telefono, coda delle azioni, chiusura.
    private func attrezzoCloud(_ nome: String, _ a: [String: Any], regia: RegiaTacc?) async -> String {
        let incontriInCloud = UserDefaults.standard.bool(forKey: "cloudIncontri")
        switch nome {
        case "chiudi_conversazione":
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                await self?.chiudi()
            }
            return "ok"
        case "elenca_registrazioni":
            return regia?.elencoPerCloud() ?? "—"
        case "scegli_registrazione":
            let rif = (a["riferimento"] as? String) ?? (a["riferimento"] as? NSNumber)?.stringValue ?? ""
            guard let r = regia?.scegliPerCloud(rif) else { return "Not found: ask again which recording." }
            guard incontriInCloud else {
                return "Chosen: \(r.titolo). Its content is NOT available in the cloud (the user did not enable «Registrazioni al cloud»): do not suggest actions from it, ask the user what to record."
            }
            return "Chosen: \(r.titolo).\n\(r.contesto)"
        case "cerca_nella_registrazione":
            guard incontriInCloud else { return "Not available: the user did not enable «Registrazioni al cloud»." }
            let trovati = regia?.passaggi((a["domanda"] as? String) ?? "", massimo: 900) ?? ""
            return trovati.isEmpty ? "Nothing found in the recording about this." : trovati
        case "cerca_nel_crm":
            return await DatiAziendali.cercaNelCRM((a["testo"] as? String) ?? "")
        case "scheda_cliente_crm":
            return await DatiAziendali.schedaCRM((a["azienda"] as? String) ?? "")
        case "situazione_erp":
            return await DatiAziendali.situazioneERP((a["cliente"] as? String) ?? "")
        case "scheda_pubblica":
            let azienda = (a["azienda"] as? String) ?? ""
            switch await SchedaPubblica.ricerca(azienda: azienda, extra: (a["elemento_distintivo"] as? String) ?? "") {
            case .scheda(let nome, let markdown):
                regia?.aggiungiScheda(azienda: nome, testo: markdown)
                return DatiAziendali.dati("Client Intel Scout (public company profile, kept on the phone)", String(markdown.prefix(9_000)))
                    + "\n\nDo NOT read this profile aloud. Say one short sentence that the profile of \(nome) is ready and ask what they want to know. "
                    + "Then answer each question in one or two sentences from it only; [DATO NON DISPONIBILE] means you did not find it; "
                    + "say the source site only if asked or if the data is marked [DATO POTENZIALMENTE SUPERATO]."
            case .ambiguo(let candidati):
                return "Several different companies match «\(azienda)»:\n\(candidati)\nAsk the user which one (city, website or VAT number), then call scheda_pubblica again with elemento_distintivo."
            case .errore(let testo):
                return testo
            }
        case "cerca_sul_web":
            return await DatiAziendali.cercaSulWeb((a["domanda"] as? String) ?? "")
        case "leggi_pagina_web":
            return await DatiAziendali.leggiPagina((a["indirizzo"] as? String) ?? "")
        case "proponi_azioni":
            guard let regia else { return "—" }
            let dati = (try? JSONSerialization.data(withJSONObject: a["azioni"] ?? [])) ?? Data("[]".utf8)
            let n = regia.impostaProposte(json: String(decoding: dati, as: UTF8.self))
            return n == 0 ? "No valid action: ask the user to rephrase." : "\(n) actions ready: " + regia.proposte.map(\.riepilogo).joined(separator: "; ")
        case "metti_in_coda":
            guard let regia else { return "—" }
            let n = regia.salvaDaCloud(allegaRelazione: (a["allega_relazione"] as? Bool) ?? false)
            return n == 0 ? "Nothing to queue." : "\(n) actions queued, to be confirmed on the computer."
        default:
            return "Unknown tool."
        }
    }

    private func interrompiRisposta() {
        rispostaInCorso?.cancel()
        motore.interrompi()
        canale?.zittisci()
        generazioneFinita = true
    }
}

/// Prova di Argo Live (laboratorio): conversazione continua a voce, tutta sull'iPhone.
/// SpeechAnalyzer ascolta, Gemma 4 E2B risponde, la voce di iOS legge. Mostra i tempi di ogni risposta.
struct LiveView: View {
    @State private var sessione = SessioneLive.condivisa
    @AppStorage("liveLingua") private var lingua = LiveView.linguaPredefinita
    @AppStorage("liveGPU") private var gpu = true
    @AppStorage("liveTacc") private var tacc = false
    @AppStorage("liveVoce") private var voce = ""
    @AppStorage("cloudEndpoint") private var cloudEndpoint = ""
    @AppStorage("cloudDeployment") private var cloudDeployment = ""
    @AppStorage("cloudTrascrizione") private var cloudTrascrizione = ""
    @AppStorage("cloudClientId") private var cloudClientId = ""
    @AppStorage("cloudTenantId") private var cloudTenantId = ""
    @AppStorage("cloudModo") private var cloudModo = "automatico"
    @AppStorage("cloudIncontri") private var cloudIncontri = false
    @AppStorage("cloudVoce") private var cloudVoce = ""
    @State private var accountCloud: String?
    @State private var esitoCloud: String?
    @AppStorage("cloudDynamics") private var cloudDynamics = ""
    @AppStorage("cloudBCAmbiente") private var cloudBCAmbiente = ""
    @AppStorage("cloudBCSocieta") private var cloudBCSocieta = ""
    @AppStorage("cloudTesto") private var cloudTesto = ""
    @State private var chiaveWeb = ""
    @State private var esitoDati: String?
    @State private var provaInCorso = false

    static func genere(_ v: AVSpeechSynthesisVoice) -> String {
        switch v.gender {
        case .male: "maschile"
        case .female: "femminile"
        default: "neutra"
        }
    }

    static func qualita(_ v: AVSpeechSynthesisVoice) -> String {
        switch v.quality {
        case .premium: "Premium"
        case .enhanced: "Migliorata"
        default: "Standard"
        }
    }
    @State private var confermaScarico = false
    @State private var confermaElimina = false

    static let lingue = [("it-IT", "Italiano"), ("en-US", "English"), ("es-ES", "Español"), ("de-DE", "Deutsch")]

    static var linguaPredefinita: String {
        let codice = Locale.current.language.languageCode?.identifier ?? "it"
        return lingue.first { $0.0.hasPrefix(codice) }?.0 ?? "it-IT"
    }

    var body: some View {
        Form {
            Section {
                Text(verbatim: "Prova di laboratorio, tutta sull'iPhone. Premi «Inizia conversazione» e parla normalmente: quando fai una pausa Argo risponde a voce. Se parli mentre risponde, si zittisce e ti ascolta.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            sezioneModello

            if sessione.statoModello == .pronto || ConfigurazioneCloud.attuale.completa {
                sezioneConversazione
                sezioneMisure
                sezioneImpostazioni
            }

            sezioneCloud
            sezioneDati

            if let errore = sessione.errore {
                Section {
                    Text(errore).foregroundStyle(StileArgo.avviso)
                }
            }
        }
        .navigationTitle(Text(verbatim: "Argo Live · prova"))
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { Task { await sessione.chiudi() } }
        .alert(Text(verbatim: "Scaricare il modello?"), isPresented: $confermaScarico) {
            Button { sessione.scaricaModello() } label: { Text(verbatim: "Scarica") }
            Button(role: .cancel) {} label: { Text(verbatim: "Annulla") }
        } message: {
            Text(verbatim: "Gemma 4 E2B (Google, Apache 2.0) da Hugging Face: circa \(ModelloLive.megabyte) MB. Meglio con il Wi-Fi e l'app aperta. Viene scaricato una volta e resta sul telefono.")
        }
        .alert(Text(verbatim: "Eliminare il modello?"), isPresented: $confermaElimina) {
            Button(role: .destructive) { Task { await sessione.eliminaModello() } } label: { Text(verbatim: "Elimina") }
            Button(role: .cancel) {} label: { Text(verbatim: "Annulla") }
        } message: {
            Text(verbatim: "Libera circa \(ModelloLive.megabyte) MB. Per usare di nuovo Live andrà riscaricato.")
        }
    }

    // MARK: Sezioni

    private var sezioneModello: some View {
        Section {
            switch sessione.statoModello {
            case .assente:
                Button { confermaScarico = true } label: {
                    Label { Text(verbatim: "Scarica Gemma 4 E2B (\(ModelloLive.megabyte) MB)") } icon: {
                        Image(systemName: "arrow.down.circle")
                    }
                }
            case .scarico(let frazione):
                VStack(alignment: .leading) {
                    ProgressView(value: frazione)
                    Text(verbatim: "Scarico… \(Int(frazione * 100))%").font(.footnote)
                }
                Button(role: .cancel) { sessione.annullaScarico() } label: { Text(verbatim: "Annulla") }
            case .verifico:
                HStack {
                    ProgressView()
                    Text(verbatim: "Controllo il file (SHA-256)…")
                }
            case .pronto:
                Label { Text(verbatim: "Gemma 4 E2B pronto sul telefono") } icon: {
                    Image(systemName: "checkmark.circle").foregroundStyle(StileArgo.ok)
                }
            case .errore(let messaggio):
                Text(messaggio).foregroundStyle(StileArgo.avviso)
                Button { confermaScarico = true } label: { Text(verbatim: "Riprova a scaricare") }
            }
        } header: {
            Text(verbatim: "Modello")
        }
    }

    private var sezioneConversazione: some View {
        Section {
            VStack(spacing: 10) {
                indicatore
                Text(verbatim: descrizioneFase)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if !sessione.ascoltato.isEmpty {
                    Text(sessione.ascoltato)
                        .font(.subheadline.italic())
                        .multilineTextAlignment(.center)
                }
                pulsanti
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)

            ForEach(sessione.scambi.reversed()) { scambio in
                VStack(alignment: .leading, spacing: 6) {
                    Text(scambio.domanda).font(.subheadline.weight(.semibold))
                    Text(scambio.risposta.isEmpty ? "…" : scambio.risposta).font(.subheadline)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(verbatim: "Conversazione")
        }
    }

    private var indicatore: some View {
        let (simbolo, colore): (String, Color) = switch sessione.fase {
        case .spenta: ("waveform.slash", .secondary)
        case .carico: ("hourglass", .secondary)
        case .inAscolto: ("ear", StileArgo.ok)
        case .sentendo: ("waveform", StileArgo.ok)
        case .penso: ("ellipsis.bubble", StileArgo.avviso)
        case .parlo: ("speaker.wave.2.fill", StileArgo.parlanti[0])
        }
        return Image(systemName: simbolo)
            .font(.system(size: 44))
            .foregroundStyle(colore)
            .symbolEffect(.pulse, isActive: sessione.fase == .sentendo || sessione.fase == .parlo)
            .frame(height: 56)
    }

    @ViewBuilder
    private var pulsanti: some View {
        switch sessione.fase {
        case .spenta:
            Button {
                sessione.modoTacc = tacc
                Task { await sessione.inizia(lingua: lingua, gpu: gpu) }
            } label: {
                Label { Text(verbatim: tacc ? "Parla con Peppino" : "Inizia conversazione") } icon: { Image(systemName: "mic.fill") }
                    .font(.headline)
                    .padding(.horizontal, 18).padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
        case .carico:
            ProgressView()
        default:
            HStack(spacing: 12) {
                if sessione.fase == .parlo || sessione.fase == .penso {
                    Button { sessione.zitto() } label: {
                        Label { Text(verbatim: "Zitto") } icon: { Image(systemName: "hand.raised.fill") }
                    }
                    .buttonStyle(.bordered)
                }
                Button(role: .destructive) { Task { await sessione.chiudi() } } label: {
                    Label { Text(verbatim: "Chiudi") } icon: { Image(systemName: "xmark") }
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var descrizioneFase: String {
        switch sessione.fase {
        case .spenta: sessione.scambi.isEmpty ? "Premi «Inizia conversazione» e parla." : "Conversazione chiusa."
        case .carico: "Carico il modello in memoria (la prima volta ci vuole di più)…"
        case .inAscolto: "Ti ascolto."
        case .sentendo: "Ti sento… quando fai una pausa rispondo."
        case .penso: "Penso…"
        case .parlo: "Rispondo… parla pure per interrompermi."
        }
    }

    private var sezioneMisure: some View {
        Section {
            riga("Caricamento del modello", sessione.misure.caricamento.map { secondi($0) })
            riga("Prima parola scritta", sessione.misure.primaParola.map { secondi($0) })
            riga("Prima parola detta", sessione.misure.primaVoce.map { secondi($0) })
            riga("Prefill", sessione.misure.prefill.map { String(format: "%.0f token/s", $0) })
            riga("Generazione", sessione.misure.decode.map { String(format: "%.1f token/s", $0) })
            riga("Token della risposta", sessione.misure.tokenRisposta.map { "\($0)" })
            riga("Memoria di Argo", "\(sessione.misure.memoriaUsata) MB")
            riga("Memoria ancora disponibile", "\(sessione.misure.memoriaDisponibile) MB")
        } header: {
            Text(verbatim: "Misure dell'ultima risposta")
        } footer: {
            Text(verbatim: "Tempi misurati dalla fine della pausa (\(String(format: "%.1f", SessioneLive.pausaFineTurno)) s dopo l'ultima parola). Motore: \(gpu ? "GPU" : "CPU, 4 thread") · Gemma 4 E2B · contesto 2048 token")
        }
    }

    private var sezioneImpostazioni: some View {
        Section {
            Picker(selection: $lingua) {
                ForEach(Self.lingue, id: \.0) { voce in Text(verbatim: voce.1).tag(voce.0) }
            } label: { Text(verbatim: "Lingua della conversazione") }
            .disabled(sessione.fase != .spenta)

            Toggle(isOn: $tacc) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Peppino · Taccuino Plus")
                    Text(verbatim: "Detti cosa mettere nel CRM, anche in auto; le azioni vanno in coda e le confermi sul computer.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(sessione.fase != .spenta)

            Picker(selection: $voce) {
                Text(verbatim: tacc ? "Automatica (maschile per Peppino)" : "Automatica (quella di iOS)").tag("")
                ForEach(CanaleAudioLive.voci(lingua: lingua), id: \.identifier) { v in
                    Text(verbatim: "\(v.name) · \(Self.genere(v)) · \(Self.qualita(v))").tag(v.identifier)
                }
            } label: { Text(verbatim: "Voce") }
            .disabled(sessione.fase != .spenta)

            Toggle(isOn: $gpu) { Text(verbatim: "Usa la GPU") }
                .disabled(sessione.fase != .spenta)
                .onChange(of: gpu) { _, _ in Task { await sessione.cambiaMotore() } }

            Button { Task { await sessione.nuovaConversazione() } } label: {
                Text(verbatim: "Nuova conversazione (dimentica le domande)")
            }
            Button(role: .destructive) { confermaElimina = true } label: {
                Text(verbatim: "Elimina il modello (\(ModelloLive.megabyte) MB)")
            }
        } header: {
            Text(verbatim: "Prova")
        } footer: {
            Text(verbatim: "Lingua, voce e motore si cambiano a conversazione chiusa. GPU: più veloce, usa più memoria. CPU: più lenta, più leggera. Altre voci (anche maschili, come Luca): Impostazioni di iOS › Accessibilità › Contenuto letto › Voci.")
        }
    }

    /// Modalità cloud (laboratorio): GPT Realtime sulla risorsa Azure OpenAI dell'azienda, accesso con l'account Microsoft.
    private var sezioneCloud: some View {
        Section {
            if sessione.inCloud {
                Label { Text(verbatim: "Questa conversazione è in cloud") } icon: { Image(systemName: "cloud.fill") }
                    .foregroundStyle(StileArgo.ok)
            }
            Picker(selection: $cloudModo) {
                Text(verbatim: "Automatico (telefono lento o senza Gemma)").tag("automatico")
                Text(verbatim: "Sempre in cloud").tag("sempre")
                Text(verbatim: "Mai (solo sul telefono)").tag("mai")
            } label: { Text(verbatim: "Quando usare il cloud") }
            LabeledContent { TextField(text: $cloudEndpoint, prompt: Text(verbatim: "https://nome.openai.azure.com")) { Text(verbatim: "Endpoint") }.multilineTextAlignment(.trailing) } label: { Text(verbatim: "Endpoint") }
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            LabeledContent { TextField(text: $cloudDeployment, prompt: Text(verbatim: "deployment Realtime")) { Text(verbatim: "Deployment") }.multilineTextAlignment(.trailing) } label: { Text(verbatim: "Deployment") }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            LabeledContent { TextField(text: $cloudTrascrizione, prompt: Text(verbatim: "facoltativo, per il testo di quello che dici")) { Text(verbatim: "Trascrizione") }.multilineTextAlignment(.trailing) } label: { Text(verbatim: "Trascrizione") }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            LabeledContent { TextField(text: $cloudClientId, prompt: Text(verbatim: "Application (client) ID")) { Text(verbatim: "Client ID") }.multilineTextAlignment(.trailing) } label: { Text(verbatim: "Client ID") }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            LabeledContent { TextField(text: $cloudTenantId, prompt: Text(verbatim: "Directory (tenant) ID")) { Text(verbatim: "Tenant ID") }.multilineTextAlignment(.trailing) } label: { Text(verbatim: "Tenant ID") }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Picker(selection: $cloudVoce) {
                Text(verbatim: "Automatica (cedar per Peppino, marin per Argo)").tag("")
                ForEach(["alloy", "ash", "ballad", "cedar", "coral", "echo", "marin", "sage", "shimmer", "verse"], id: \.self) { v in
                    Text(verbatim: v).tag(v)
                }
            } label: { Text(verbatim: "Voce in cloud") }
            Toggle(isOn: $cloudIncontri) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Registrazioni al cloud")
                    Text(verbatim: "Peppino può mandare al modello il riassunto e i passaggi della registrazione scelta (parole anche di altre persone). Spento: solo quello che detti tu.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let accountCloud {
                LabeledContent { Text(verbatim: accountCloud) } label: { Text(verbatim: "Account") }
                Button(role: .destructive) {
                    AccessoMicrosoft.condiviso.esci()
                    self.accountCloud = nil
                } label: { Text(verbatim: "Esci dall'account Microsoft") }
            } else {
                Button {
                    Task {
                        do { accountCloud = try await AccessoMicrosoft.condiviso.entra(); esitoCloud = nil }
                        catch { esitoCloud = error.localizedDescription }
                    }
                } label: {
                    Label { Text(verbatim: "Entra con l'account Microsoft") } icon: { Image(systemName: "person.crop.circle.badge.checkmark") }
                }
                .disabled(!ConfigurazioneCloud.attuale.completa)
                let mancanti = ConfigurazioneCloud.attuale.mancanti
                if !mancanti.isEmpty {
                    Text(verbatim: "Per entrare compila: " + mancanti.joined(separator: ", ") + ".")
                        .font(.caption).foregroundStyle(StileArgo.avviso)
                }
            }
            if let esitoCloud { Text(verbatim: esitoCloud).font(.caption).foregroundStyle(StileArgo.avviso) }
        } header: {
            Text(verbatim: "Cloud · Azure OpenAI della tua azienda")
        } footer: {
            Text(verbatim: "Laboratorio. Voce a voce con GPT Realtime sulla risorsa della tua azienda (nessun server di Argo): la voce, il testo della conversazione e, solo con l'interruttore, i contenuti delle registrazioni vanno lì. Questo telefono: \(SceltaCloud.telefonoLento ? "lento per Gemma, in automatico usa il cloud" : "abbastanza memoria per Gemma, in automatico resta sul telefono").")
        }
        .disabled(sessione.fase != .spenta)
        .onAppear { accountCloud = AccessoMicrosoft.condiviso.account() }
    }

    /// Peppino in cloud legge (solo lettura) Dynamics, Business Central e il web; le scritture restano in coda.
    private var sezioneDati: some View {
        Section {
            LabeledContent { TextField(text: $cloudDynamics, prompt: Text(verbatim: "https://nome.crm4.dynamics.com")) { Text(verbatim: "Dynamics") }.multilineTextAlignment(.trailing) } label: { Text(verbatim: "Dynamics 365") }
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            LabeledContent { TextField(text: $cloudBCAmbiente, prompt: Text(verbatim: "production")) { Text(verbatim: "Ambiente BC") }.multilineTextAlignment(.trailing) } label: { Text(verbatim: "Business Central") }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            LabeledContent { TextField(text: $cloudBCSocieta, prompt: Text(verbatim: "vuoto se è una sola")) { Text(verbatim: "Società") }.multilineTextAlignment(.trailing) } label: { Text(verbatim: "Società BC") }
                .autocorrectionDisabled()
            LabeledContent { TextField(text: $cloudTesto, prompt: Text(verbatim: "deployment di testo (facoltativo)")) { Text(verbatim: "Testo") }.multilineTextAlignment(.trailing) } label: { Text(verbatim: "Modello per le schede") }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            LabeledContent {
                SecureField(text: $chiaveWeb, prompt: Text(verbatim: ChiaveWeb.leggi() == nil ? "chiave Ollama Web Search" : "salvata · scrivi per cambiarla")) { Text(verbatim: "Chiave web") }
                    .multilineTextAlignment(.trailing)
                    .onSubmit { ChiaveWeb.salva(chiaveWeb); chiaveWeb = ""; esitoDati = "Chiave del web salvata nel Portachiavi." }
            } label: { Text(verbatim: "Ricerca web") }
            Button {
                Task { await collegaDati() }
            } label: {
                Label { Text(verbatim: provaInCorso ? "Collego…" : "Collega e prova") } icon: { Image(systemName: "link") }
            }
            .disabled(accountCloud == nil || provaInCorso)
            if accountCloud == nil {
                Text(verbatim: "Prima entra con l'account Microsoft nella sezione Cloud qui sopra.").font(.caption).foregroundStyle(.secondary)
            }
            if let esitoDati { Text(verbatim: esitoDati).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text(verbatim: "Peppino · CRM, ERP e web (in cloud)")
        } footer: {
            Text(verbatim: "Solo con Peppino in cloud. Peppino LEGGE con il tuo account: clienti, opportunità e attività in Dynamics; saldo, scaduto, fatturato, fatture e ordini in Business Central; informazioni pubbliche sul web (esce solo la domanda) e, con il modello per le schede, la scheda pubblica completa di un'azienda con le regole di Client Intel Scout, come Argo sul computer. Quello che legge va al modello della tua risorsa Azure. Non scrive niente: appuntamenti, note, contatti e ordini vanno in coda e li confermi su Argo nel computer. Nell'app Entra servono i permessi delegati Dynamics CRM · user_impersonation e Dynamics 365 Business Central · Financials.ReadWrite.All.")
        }
        .disabled(sessione.fase != .spenta)
    }

    /// Consenso ai permessi (una volta) e una lettura di prova per ogni servizio configurato.
    private func collegaDati() async {
        provaInCorso = true
        defer { provaInCorso = false }
        if !chiaveWeb.isEmpty { ChiaveWeb.salva(chiaveWeb); chiaveWeb = "" }
        var esiti: [String] = []
        do {
            if DatiAziendali.dynamicsConfigurato {
                if (try? await AccessoMicrosoft.condiviso.token(ambiti: DatiAziendali.ambitoDynamics)) == nil {
                    try await AccessoMicrosoft.condiviso.consenti(ambiti: DatiAziendali.ambitoDynamics)
                }
                let r = await DatiAziendali.cercaNelCRM("a")
                esiti.append(r.hasPrefix("DATA") ? "Dynamics: collegato." : "Dynamics: \(r)")
            }
            if DatiAziendali.bcConfigurato {
                if (try? await AccessoMicrosoft.condiviso.token(ambiti: DatiAziendali.ambitoBC)) == nil {
                    try await AccessoMicrosoft.condiviso.consenti(ambiti: DatiAziendali.ambitoBC)
                }
                let r = await DatiAziendali.situazioneERP("a")
                esiti.append(r.hasPrefix("DATA") ? "Business Central: collegato." : "Business Central: \(r)")
            }
            if DatiAziendali.webConfigurato {
                let r = await DatiAziendali.cercaSulWeb("Argo")
                esiti.append(r.hasPrefix("DATA") ? "Web: la chiave funziona." : "Web: \(r)")
            }
        } catch {
            esiti.append(error.localizedDescription)
        }
        esitoDati = esiti.isEmpty ? "Compila almeno un servizio." : esiti.joined(separator: "\n")
    }

    private func riga(_ titolo: String, _ valore: String?) -> some View {
        LabeledContent {
            Text(valore ?? "—").monospacedDigit()
        } label: {
            Text(titolo)
        }
    }

    private func secondi(_ valore: Double) -> String { String(format: "%.2f s", valore) }
}
