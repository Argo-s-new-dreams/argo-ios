import Foundation
import SwiftData

/// Peppino (nel codice «Tacc»), l'assistente a voce di Taccuino Plus (laboratorio): «Peppino, prendi nota!». Vive dentro Argo Live, anche in CarPlay.
///
/// Il dialogo:
/// 1. «Mi parli di una registrazione?» → sì: Tacc elenca le ultime tre (nome, giorno, ora) e l'utente sceglie per
///    numero o per nome, oppure dice «altre». No: dettatura libera.
/// 2. L'utente detta cosa caricare nel CRM; Tacc risponde breve e chiede i dati che mancano.
/// 3. «Metti in coda» (o «è tutto», o una frase di chiusura): Tacc ricava le azioni con il modello, le legge e
///    chiede conferma. Sì → il dialogo diventa un incontro con le azioni (azioni.json nel pacchetto), che il
///    computer fa confermare prima di scrivere in Dynamics. Il telefono non scrive mai nel CRM.
///
/// Tutto locale: Gemma 4 E2B sul telefono, contesto di 2048 token. Per questo della registrazione scelta va al
/// modello solo il riassunto o, se manca, l'ultimo pezzo di trascrizione.
@MainActor
final class RegiaTacc {
    enum Passo: Equatable { case chiedeRegistrazione, sceltaRegistrazione, suggerimenti, dialogo, conferma, allega }

    struct Registrazione {
        let id: UUID
        let titolo: String
        let creata: Date
        let contesto: String
        var trascrizione: String = ""
    }

    private(set) var passo: Passo = .chiedeRegistrazione
    private(set) var scelta: Registrazione?
    private var elenco: [Registrazione] = []
    private var pagina = 0
    private(set) var turni: [(chi: String, testo: String)] = []
    private(set) var proposte: [AzioneCRM] = []
    /// Azioni suggerite da Peppino in base alla registrazione: in attesa di sì, poi accettate.
    private(set) var suggerite: [AzioneCRM] = []
    private(set) var accettate: [AzioneCRM] = []
    /// Schede pubbliche delle aziende preparate in questa conversazione (Client Intel Scout): si salvano con il dialogo.
    private(set) var schede: [(azienda: String, testo: String)] = []
    private let inizio = Date()
    let lingua: String

    init(lingua: String) { self.lingua = lingua }

    /// Ci sono parole dell'utente non ancora messe in coda.
    var dialogoAperto: Bool { (turni.contains { $0.chi == "io" } || !accettate.isEmpty) && passo != .conferma && passo != .allega }

    /// Niente di dettato da far leggere al modello: l'estrazione usa solo le azioni suggerite e accettate.
    var dettatoVuoto: Bool { !turni.contains { $0.chi == "io" } }

    // MARK: Che cosa risponde Tacc

    enum Mossa {
        case di(String)                     // frase fissa da dire
        case modello(String)                // il testo dell'utente va al modello (dialogo)
        case nuovoDialogo(istruzioni: String, poi: String, domanda: String?)  // apre il dialogo; poi dice la frase o passa la domanda al modello
        case estrai                         // ricava le azioni con il modello
        case suggerisci(istruzioni: String) // registrazione scelta: il modello propone azioni (poi leggiSuggerimenti)
        case salva(String)                  // salva in coda, poi dice la frase
    }

    func benvenuto() -> String {
        caricaElenco()
        return elenco.isEmpty ? frase(.benvenutoSenzaRegistrazioni) : frase(.benvenuto)
    }

    /// Prima mossa se la conversazione parte senza registrazioni sul telefono.
    var partenzaLibera: Bool { elenco.isEmpty }

    func avviaDialogoLibero() -> Mossa {
        passo = .dialogo
        return .nuovoDialogo(istruzioni: istruzioniDialogo(contesto: nil), poi: frase(.cosaMettiamo), domanda: nil)
    }

    func ascolta(_ detto: String) -> Mossa {
        let testo = Self.normalizza(detto)
        switch passo {
        case .chiedeRegistrazione:
            if Self.e(testo, in: Self.si) {
                if elenco.isEmpty { return avviaDialogoLibero() }
                passo = .sceltaRegistrazione
                pagina = 0
                return .di(elencoDaDire())
            }
            if Self.e(testo, in: Self.no) { return avviaDialogoLibero() }
            // Non ha detto né sì né no: forse sta già dettando. Si parte in dettatura libera con quello che ha detto.
            passo = .dialogo
            turni.append(("io", detto))
            return .nuovoDialogo(istruzioni: istruzioniDialogo(contesto: nil), poi: "", domanda: detto)
        case .sceltaRegistrazione:
            if Self.contiene(testo, Self.altre) {
                pagina += 1
                if pagina * 3 >= elenco.count { pagina = 0 }
                return .di(elencoDaDire())
            }
            if Self.e(testo, in: Self.no) { return avviaDialogoLibero() }
            guard let scelta = sceglie(testo) else { return .di(frase(.nonHoCapitoQuale)) }
            self.scelta = scelta
            passo = .suggerimenti
            return .suggerisci(istruzioni: Self.istruzioniSuggerimenti)
        case .suggerimenti:
            passo = .dialogo
            let tiene = Self.e(testo, in: Self.si)
            if tiene { accettate += suggerite }
            suggerite = []
            if tiene || Self.e(testo, in: Self.no) {
                return .nuovoDialogo(istruzioni: istruzioniConMemoria(), poi: frase(tiene ? .tenute : .cosaMettiamo), domanda: nil)
            }
            // Né sì né no: sta già dettando (i suggerimenti non li tengo)
            aggiungi(detto)
            return .nuovoDialogo(istruzioni: istruzioniConMemoria(escludiUltimo: true), poi: "", domanda: detto)
        case .dialogo:
            if Self.contiene(testo, Self.inCoda) || (SessioneLive.comandoChiusura(detto) && dialogoAperto) {
                return (!dettatoVuoto || !accettate.isEmpty) ? .estrai : .di(frase(.nienteDaMettere))
            }
            aggiungi(detto)
            return .modello(detto)
        case .conferma:
            if Self.e(testo, in: Self.si) || Self.contiene(testo, Self.inCoda) {
                // Con una registrazione scelta, prima di salvare chiede se allegare la sua relazione
                if scelta != nil {
                    passo = .allega
                    return .di(frase(.allegaRelazione))
                }
                return salvaInCoda()
            }
            passo = .dialogo
            proposte = []
            if Self.e(testo, in: Self.no) { return .di(frase(.cosaCambio)) }
            aggiungi(detto)
            return .modello(detto)
        case .allega:
            if Self.e(testo, in: Self.si) { allegaRelazione() }
            return salvaInCoda()
        }
    }

    private func salvaInCoda() -> Mossa {
        let n = proposte.count
        return .salva(n == 1 ? frase(.messaInCodaUna) : frase(.messeInCoda).replacingOccurrences(of: "%d", with: "\(n)"))
    }

    /// La relazione dell'incontro come nota sul record (la scrive il computer, che ha la relazione).
    private func allegaRelazione() {
        guard let r = scelta else { return }
        let destinatario = proposte.first(where: { !$0.destinatario.isEmpty })?.destinatario
            ?? (proposte.first?.campi ?? [:]).filter { Self.chiaviDestinatario.contains($0.key) }
        proposte.append(AzioneCRM(tipo: "relazione.allega",
                                  riepilogo: frase(.riepilogoRelazione).replacingOccurrences(of: "%@", with: r.titolo),
                                  destinatario: destinatario,
                                  campi: ["titolo": frase(.titoloRelazione).replacingOccurrences(of: "%@", with: r.titolo)]))
    }

    /// Una domanda sull'incontro («cosa gli ho detto sul costo?») resta nel dialogo ma non va all'estrazione.
    private func aggiungi(_ detto: String) {
        turni.append((Self.domanda(detto) ? "domanda" : "io", detto))
    }

    /// Il modello ha risposto nel dialogo.
    func risposta(_ testo: String) {
        let pulito = testo.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pulito.isEmpty { turni.append(("tacc", pulito)) }
    }

    // MARK: Elenco delle registrazioni

    private func caricaElenco() {
        let contesto = Archivio.contenitore.mainContext
        var richiesta = FetchDescriptor<Sessione>(sortBy: [SortDescriptor(\.creata, order: .reverse)])
        richiesta.fetchLimit = 30
        let sessioni = (try? contesto.fetch(richiesta)) ?? []
        elenco = sessioni.filter { $0.riferimentoTacc == nil && $0.azioniCRM.isEmpty && $0.haTrascrizione }.map {
            Registrazione(id: $0.id, titolo: $0.titolo, creata: $0.creata, contesto: Self.contesto(di: $0),
                          trascrizione: $0.segmenti.isEmpty ? $0.trascrizione : $0.segmenti.map(\.testo).joined(separator: " "))
        }
    }

    /// Cosa sa Tacc della registrazione: riassunto, contatti e punti chiave se c'è la relazione, altrimenti
    /// l'ultimo pezzo della trascrizione. Corto, perché il contesto del modello è di 2048 token.
    static func contesto(di s: Sessione) -> String {
        var parti: [String] = []
        if !s.riassunto.isEmpty { parti.append(s.riassunto) }
        if !s.contatti.isEmpty { parti.append(s.contatti.map(\.descrizione).joined(separator: "; ")) }
        if !s.puntiChiave.isEmpty { parti.append(s.puntiChiave.prefix(6).joined(separator: "; ")) }
        if !s.azioni.isEmpty { parti.append(s.azioni.prefix(5).map(\.testoCompleto).joined(separator: "; ")) }
        var testo = parti.joined(separator: "\n")
        if testo.isEmpty { testo = s.segmenti.isEmpty ? s.trascrizione : s.segmenti.map(\.testo).joined(separator: " ") }
        return testo.count > 1600 ? String(testo.suffix(1600)) : testo
    }

    private func elencoDaDire() -> String {
        let blocco = elenco.dropFirst(pagina * 3).prefix(3)
        let voci = blocco.enumerated().map { indice, r in
            "\(Self.numeri(lingua)[indice]), \(r.titolo), \(Self.quando(r.creata, lingua: lingua))"
        }.joined(separator: "; ")
        return frase(.elenco).replacingOccurrences(of: "%@", with: voci)
    }

    private func sceglie(_ testo: String) -> Registrazione? {
        let blocco = Array(elenco.dropFirst(pagina * 3).prefix(3))
        for (indice, parole) in Self.ordinali.enumerated() where indice < blocco.count {
            if parole.contains(where: { Self.parola(testo, $0) }) { return blocco[indice] }
        }
        // Per nome: la registrazione il cui titolo ha più parole in comune con quello che ha detto
        let dette = Set(testo.split(separator: " ").map(String.init).filter { $0.count > 2 })
        let punteggi = elenco.map { r in (r, Set(Self.normalizza(r.titolo).split(separator: " ").map(String.init)).intersection(dette).count) }
        guard let migliore = punteggi.max(by: { $0.1 < $1.1 }), migliore.1 > 0 else { return nil }
        return migliore.0
    }

    // MARK: Peppino in cloud (Realtime): il modello guida il dialogo e usa questi attrezzi

    /// Le ultime registrazioni, numerate, per l'attrezzo «elenca_registrazioni».
    func elencoPerCloud() -> String {
        if elenco.isEmpty { caricaElenco() }
        guard !elenco.isEmpty else { return "Nessuna registrazione sul telefono." }
        return elenco.prefix(9).enumerated().map { i, r in
            "\(i + 1). \(r.titolo) (\(Self.quando(r.creata, lingua: lingua)))"
        }.joined(separator: "\n")
    }

    /// Sceglie per numero (1…9) o per parole del titolo. Ritorna la registrazione scelta.
    func scegliPerCloud(_ richiesta: String) -> Registrazione? {
        if elenco.isEmpty { caricaElenco() }
        let testo = Self.normalizza(richiesta)
        if let n = Int(testo), n >= 1, n <= elenco.count { scelta = elenco[n - 1]; return scelta }
        let dette = Set(testo.split(separator: " ").map(String.init).filter { $0.count > 2 })
        let punteggi = elenco.map { r in (r, Set(Self.normalizza(r.titolo).split(separator: " ").map(String.init)).intersection(dette).count) }
        guard let migliore = punteggi.max(by: { $0.1 < $1.1 }), migliore.1 > 0 else { return nil }
        scelta = migliore.0
        return scelta
    }

    /// Le azioni proposte dal modello cloud (stesso formato e stessi controlli dell'estrazione locale).
    func impostaProposte(json: String) -> Int {
        proposte = Self.azioni(da: json)
        passo = proposte.isEmpty ? .dialogo : .conferma
        return proposte.count
    }

    /// Una frase della conversazione cloud, per salvare il dialogo come incontro.
    func aggiungiTurnoCloud(daUtente: Bool, testo: String) {
        let pulito = testo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pulito.isEmpty else { return }
        turni.append((daUtente ? (Self.domanda(pulito) ? "domanda" : "io") : "tacc", pulito))
    }

    /// «metti_in_coda»: salva le azioni (e, se chiesto, la relazione allegata). Ritorna quante sono.
    func salvaDaCloud(allegaRelazione: Bool) -> Int {
        if allegaRelazione { self.allegaRelazione() }
        let n = proposte.count
        if n > 0 || !schede.isEmpty { salva() }
        return n
    }

    func aggiungiScheda(azienda: String, testo: String) {
        schede.removeAll { $0.azienda.caseInsensitiveCompare(azienda) == .orderedSame }
        schede.append((azienda, testo))
    }

    /// Alla chiusura: le schede preparate e non ancora salvate non si perdono.
    func salvaSeCiSonoSchede() {
        if !schede.isEmpty { salva() }
    }

    // MARK: Suggerimenti e domande sulla registrazione scelta

    func richiestaSuggerimenti() -> String {
        var testo = "OGGI: \(Self.dataISO.string(from: .now))\n"
        guard let r = scelta else { return testo }
        testo += "INCONTRO: \(r.titolo)\n\(String(r.contesto.prefix(900)))\n"
        if !r.trascrizione.isEmpty { testo += "TRASCRIZIONE (ultima parte):\n\(String(r.trascrizione.suffix(900)))" }
        return testo
    }

    /// Legge le azioni suggerite dal modello. Ritorna la frase da dire (suggerimenti o «cosa mettiamo?»).
    func leggiSuggerimenti(_ risposta: String) -> String {
        let titolo = scelta?.titolo ?? ""
        suggerite = Array(Self.azioni(da: risposta).prefix(4))
        guard !suggerite.isEmpty else {
            passo = .dialogo
            return frase(.parliamoDi).replacingOccurrences(of: "%@", with: titolo)
        }
        passo = .suggerimenti
        return frase(.suggerisco).replacingOccurrences(of: "%T", with: titolo)
            .replacingOccurrences(of: "%@", with: suggerite.map(\.riepilogo).joined(separator: "; "))
    }

    /// Passaggi della trascrizione che c'entrano con quello che l'utente ha appena detto (per le domande «cosa gli
    /// ho detto sui costi?»): frasi con più parole in comune, sinonimi semplici per costi e tempi.
    func passaggi(_ detto: String, massimo: Int = 600) -> String {
        guard let testo = scelta?.trascrizione, !testo.isEmpty else { return "" }
        var chiavi = Self.radici(detto)
        if !chiavi.isDisjoint(with: Self.radiciCosto) { chiavi.formUnion(Self.radiciCosto) }
        if !chiavi.isDisjoint(with: Self.radiciTempi) { chiavi.formUnion(Self.radiciTempi) }
        guard !chiavi.isEmpty else { return "" }
        var frasi: [String] = []
        testo.enumerateSubstrings(in: testo.startIndex..., options: .bySentences) { f, _, _, _ in
            if let f = f?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty { frasi.append(f) }
        }
        let punteggi = frasi.indices.map { ($0, Self.radici(frasi[$0]).intersection(chiavi).count) }
            .filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
        var scelte: [Int] = []
        var lunghezza = 0
        for (i, _) in punteggi {
            if lunghezza + frasi[i].count > massimo { break }
            scelte.append(i); lunghezza += frasi[i].count
        }
        return scelte.sorted().map { frasi[$0] }.joined(separator: " … ")
    }

    // MARK: Estrazione delle azioni

    /// Testo da dare al modello per ricavare le azioni: data di oggi, registrazione scelta, parole dell'utente.
    func richiestaEstrazione() -> String {
        let oggi = Self.dataISO.string(from: .now)
        var testo = "OGGI: \(oggi)\n"
        if let scelta { testo += "INCONTRO: \(scelta.titolo)\n\(String(scelta.contesto.prefix(600)))\n" }
        let detto = turni.filter { $0.chi == "io" }.map(\.testo).joined(separator: "\n")
        testo += "DETTATO DALL'UTENTE:\n" + String(detto.suffix(1500))
        return testo
    }

    /// Legge la risposta del modello (un array JSON) e prepara le azioni. Ritorna la frase di riepilogo da dire.
    func leggiEstrazione(_ risposta: String) -> String {
        // Le azioni dettate vincono su quelle suggerite dello stesso tipo e della stessa persona o azienda
        let dettate = Self.azioni(da: risposta)
        let restano = accettate.filter { s in !dettate.contains { $0.tipo == s.tipo && Self.chi($0) == Self.chi(s) } }
        proposte = restano + dettate
        guard !proposte.isEmpty else {
            passo = .dialogo
            return frase(.nessunaAzione)
        }
        passo = .conferma
        let elenco = proposte.map(\.riepilogo).joined(separator: "; ")
        return frase(.riepilogo).replacingOccurrences(of: "%d", with: "\(proposte.count)")
            .replacingOccurrences(of: "%@", with: elenco)
    }

    static func azioni(da risposta: String) -> [AzioneCRM] {
        guard let a = risposta.firstIndex(of: "["), let b = risposta.lastIndex(of: "]"), a < b,
              let dati = String(risposta[a...b]).data(using: .utf8),
              let grezze = try? JSONSerialization.jsonObject(with: dati) as? [[String: Any]] else { return [] }
        let chiaviCampi = ["nome", "cognome", "azienda", "ruolo", "email", "telefono", "cellulare", "argomento",
                           "descrizione", "origine", "valore_stimato", "data_chiusura_stimata", "motivo", "titolo",
                           "testo", "tipo_attivita", "oggetto", "scadenza", "ragione_sociale", "sito", "citta",
                           "inizio", "durata_minuti", "luogo", "partecipanti", "note", "destinatari", "righe",
                           "data_consegna", "riferimento_cliente"]
        return grezze.compactMap { g in
            func valore(_ k: String) -> String {
                if let s = g[k] as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
                if let n = g[k] as? NSNumber { return n.stringValue }
                return ""
            }
            let tipo = valore("tipo")
            guard AzioneCRM.tipi.contains(tipo) else { return nil }
            var riepilogo = valore("riepilogo")
            if riepilogo.isEmpty { riepilogo = tipo }
            var destinatario: [String: String] = [:]
            var campi: [String: String] = [:]
            for k in chiaviDestinatario where !valore(k).isEmpty { destinatario[k] = valore(k) }
            for k in chiaviCampi where !valore(k).isEmpty { campi[k] = valore(k) }
            // Chi crea un lead lo descrive nei campi; chi aggiorna o annota un record lo indica nel destinatario
            if AzioneCRM.senzaDestinatario.contains(tipo) { destinatario = [:] }
            if tipo == "account.crea", campi["ragione_sociale"] == nil, let azienda = campi["azienda"] { campi["ragione_sociale"] = azienda }
            if let i = campi["inizio"], orarioISO.date(from: String(i.replacingOccurrences(of: "T", with: " ").prefix(16))) == nil {
                campi["inizio"] = nil  // ora non valida: si mette sul computer
            } else if let i = campi["inizio"] {
                campi["inizio"] = String(i.replacingOccurrences(of: "T", with: " ").prefix(16))
            }
            if tipo == "ordine.crea", (campi["righe"] ?? "").isEmpty { return nil }
            for k in ["scadenza", "data_chiusura_stimata", "data_consegna"] where campi[k] != nil && dataISO.date(from: campi[k]!) == nil {
                campi[k] = nil  // data non valida: meglio vuota, si mette sul computer
            }
            if let t = campi["tipo_attivita"], t != "telefonata", t != "task" { campi["tipo_attivita"] = "task" }
            if let o = campi["origine"], o != "fiera", o != "altro" { campi["origine"] = nil }
            return AzioneCRM(tipo: tipo, riepilogo: riepilogo, destinatario: destinatario, campi: campi,
                             frase: valore("frase"))
        }
    }

    /// Il dialogo diventa un incontro con le azioni da confermare sul computer.
    func salva() {
        let contesto = Archivio.contenitore.mainContext
        let titolo = scelta.map { frase(.titoloSu).replacingOccurrences(of: "%@", with: $0.titolo) } ?? frase(.titoloLibero)
        let nuova = Sessione(titolo: titolo, lingua: lingua, durata: Date().timeIntervalSince(inizio), nomeFileAudio: nil)
        var secondo = 0.0
        nuova.segmenti = turni.map { t in
            defer { secondo += 1 }
            return Segmento(inizio: secondo, fine: secondo + 1, parlante: t.chi == "tacc" ? "P2" : "P1", testo: t.testo)
        }
        nuova.nomiParlanti = ["P1": frase(.io), "P2": "Peppino"]
        nuova.trascrizione = turni.map(\.testo).joined(separator: "\n")
        nuova.azioniCRM = proposte
        nuova.riassunto = schede.map(\.testo).joined(separator: "\n\n---\n\n")
        nuova.riferimentoTacc = scelta?.id
        nuova.stato = .trascritta
        contesto.insert(nuova)
        try? contesto.save()
        turni = []
        proposte = []
        accettate = []
        schede = []
        passo = .dialogo
    }

    // MARK: Istruzioni per il modello

    func istruzioniDialogo(contesto: Registrazione?) -> String {
        let base: String
        switch lingua.prefix(2) {
        case "en": base = "You are Peppino, the voice assistant of Argo Notebook. The user is often driving and tells you what to record in the CRM (Dynamics 365 Sales): new or updated leads, opportunities, notes, calls to make, lost deals. The user dictates in several sentences: reply with ONE very short sentence (for example «Got it.» or «Got it, anything else?»), never repeat or summarise what they said, no lists, no markdown, no emoji. Ask at most one question, only if an essential detail is missing (company, call-back date, amount) and it was not said earlier in the conversation. Never say you have saved anything: when the user is done they say «queue it»."
        case "es": base = "Eres Peppino, el asistente de voz de Argo Cuaderno. El usuario a menudo conduce y te dice qué registrar en el CRM (Dynamics 365 Sales): clientes potenciales nuevos o actualizados, oportunidades, notas, llamadas, oportunidades perdidas. El usuario dicta en varias frases: responde con UNA frase muy corta (por ejemplo «Anotado.» o «Anotado, ¿algo más?»), no repitas ni resumas lo que dijo, sin listas, sin markdown, sin emojis. Haz como mucho una pregunta, solo si falta un dato esencial (empresa, fecha de la llamada, importe) que no se haya dicho antes en la conversación. Nunca digas que has guardado algo: cuando termina, el usuario dice «ponlo en cola»."
        case "de": base = "Du bist Peppino, der Sprachassistent von Argo Notizbuch. Der Nutzer fährt oft Auto und sagt dir, was ins CRM (Dynamics 365 Sales) soll: neue oder geänderte Leads, Verkaufschancen, Notizen, Rückrufe, verlorene Geschäfte. Der Nutzer diktiert in mehreren Sätzen: Antworte mit EINEM sehr kurzen Satz (zum Beispiel «Notiert.» oder «Notiert, noch etwas?»), wiederhole oder fasse nicht zusammen, was er gesagt hat, ohne Listen, ohne Markdown, ohne Emojis. Stelle höchstens eine Frage, nur wenn eine wichtige Angabe fehlt (Firma, Datum des Rückrufs, Betrag) und sie vorher im Gespräch nicht genannt wurde. Sag nie, dass du etwas gespeichert hast: Wenn er fertig ist, sagt der Nutzer «in die Warteschlange»."
        default: base = "Sei Peppino, l'assistente a voce di Argo Taccuino. L'utente spesso guida e ti dice cosa registrare nel CRM (Dynamics 365 Sales): lead nuovi o aggiornati, opportunità, note, telefonate da fare, trattative perse. L'utente detta in più frasi: rispondi con UNA frase brevissima (per esempio «Segnato.» o «Segnato, altro?»), non ripetere e non riassumere quello che ha detto, senza elenchi, senza markdown, senza emoji. Fai al massimo una domanda, solo se manca un dato essenziale (azienda, data del richiamo, importo) che non è stato detto prima nella conversazione. Non dire mai di aver salvato qualcosa: quando ha finito, l'utente dice «metti in coda»."
        }
        guard let contesto else { return base }
        return base + " " + frase(.regolaDomande) + "\n\n" + frase(.contestoIncontro).replacingOccurrences(of: "%@", with: contesto.titolo)
            + "\n" + String(contesto.contesto.prefix(1000))
    }

    /// Istruzioni del dialogo con quello che è stato detto finora. Peppino riparte da qui a ogni frase dell'utente
    /// (conversazione nuova, così non si sfora il contesto di 2048 token) e dopo l'estrazione: non perde il filo
    /// e non richiede dati già detti. `escludiUltimo`: l'ultima frase dell'utente va come messaggio, non qui.
    func istruzioniConMemoria(escludiUltimo: Bool = false) -> String {
        var passati = turni
        let ultimo = passati.last.flatMap { $0.chi == "tacc" ? nil : $0 }
        if escludiUltimo, ultimo != nil { passati.removeLast() }
        var testo = istruzioniDialogo(contesto: scelta)
        if !accettate.isEmpty { testo += "\n\n" + frase(.giaAccettate) + " " + accettate.map(\.riepilogo).joined(separator: "; ") }
        if !passati.isEmpty {
            let io = frase(.io)
            var storia = passati.map { ($0.chi == "tacc" ? "Peppino" : io) + ": " + $0.testo }.joined(separator: "\n")
            if storia.count > 1000 { storia = "…" + String(storia.suffix(1000)) }
            testo += "\n\n" + frase(.finora) + "\n" + storia
        }
        // Passaggi della registrazione che c'entrano con l'ultima frase (per rispondere alle domande sull'incontro)
        if let ultimo {
            let brani = passaggi(ultimo.testo)
            if !brani.isEmpty { testo += "\n\n" + frase(.passaggi) + "\n«" + brani + "»" }
        }
        return testo
    }

    /// Suggerimenti dalla registrazione: stesse azioni dell'estrazione, ma dal contenuto dell'incontro.
    static let istruzioniSuggerimenti = """
    You read a summary and transcript of a sales meeting and suggest the follow-up CRM actions for Dynamics 365 Sales. Output ONLY a JSON array (at most 4 items), no other text.
    Each item has "tipo" (one of: lead.crea, lead.aggiorna, contatto.aggiorna, opportunita.crea, opportunita.aggiorna, nota.crea, attivita.crea), "riepilogo" (one short sentence in the language of the meeting), "frase" (the words of the meeting it comes from) and only the useful keys among:
    nome, cognome, azienda, ruolo, email, telefono, argomento, descrizione, valore_stimato (number, euro), data_chiusura_stimata (YYYY-MM-DD), titolo, testo, tipo_attivita ("telefonata" or "task"), oggetto, scadenza (YYYY-MM-DD).
    Suggest only what the meeting clearly supports: a promised call back or deadline becomes attivita.crea with scadenza computed from OGGI; a discussed deal with an amount becomes opportunita.crea (for a range use the middle value). Never invent names, emails, numbers or dates. If nothing fits output [].
    """

    static let chiaviDestinatario = ["nome", "cognome", "azienda", "email", "opportunita"]
    private static let paroleDomanda: Set<String> = ["cosa", "quanto", "quanti", "quando", "come", "chi", "quale", "ricordami",
        "ricordo", "what", "how", "when", "who", "remind", "qué", "cuánto", "cuándo", "cómo", "recuerdo", "was", "wie", "wann", "wer", "erinnere"]

    /// «Cosa gli ho detto sul costo?», «non mi ricordo quando…»: una domanda, non un dato da caricare.
    static func domanda(_ detto: String) -> Bool {
        if detto.trimmingCharacters(in: .whitespaces).hasSuffix("?") { return true }
        let t = normalizza(detto)
        let prima = String(t.split(separator: " ").first ?? "")
        return paroleDomanda.contains(prima) || t.contains("non mi ricordo") || t.contains("ricordami") || t.contains("i don't remember")
    }

    static let radiciCosto: Set<String> = ["cost", "prez", "euro", "mila", "budg", "spes", "offe", "stim", "pric", "quan", "prec", "kost", "preis"]
    static let radiciTempi: Set<String> = ["quan", "temp", "sett", "mesi", "mese", "gior", "entr", "dura", "when", "week", "mont", "time", "sema", "wann", "woch", "zeit"]
    private static let vuote: Set<String> = ["cosa", "come", "sono", "abbi", "sull", "dell", "nell", "dett", "rico", "ques", "quel", "anch", "però", "perc"]

    /// Radici di quattro lettere delle parole lunghe (confronto alla buona, senza dizionario).
    static func radici(_ testo: String) -> Set<String> {
        Set(normalizza(testo).split(separator: " ").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { $0.count >= 4 }.map { String($0.prefix(4)) }.filter { !vuote.contains($0) })
    }

    private static func chi(_ a: AzioneCRM) -> String {
        normalizza(a.destinatario["azienda"] ?? a.campi["azienda"] ?? a.destinatario["cognome"] ?? a.campi["cognome"] ?? "")
    }

    /// Istruzioni dell'estrazione: sempre le stesse (in inglese, il modello le segue meglio), valori nella lingua del dialogo.
    static let istruzioniEstrazione = """
    You turn a salesperson's dictation into CRM actions for Dynamics 365 Sales. Output ONLY a JSON array, no other text.
    Each item has "tipo" (one of: lead.crea, lead.aggiorna, lead.squalifica, contatto.aggiorna, opportunita.crea, opportunita.aggiorna, opportunita.chiudi_persa, nota.crea, attivita.crea), "riepilogo" (one short sentence in the user's language), "frase" (the user's words it comes from) and only the useful keys among:
    nome, cognome, azienda, ruolo, email, telefono, cellulare, argomento, descrizione, origine ("fiera" or "altro"), valore_stimato (number, euro), data_chiusura_stimata (YYYY-MM-DD), motivo, opportunita (topic of an existing opportunity), titolo, testo, tipo_attivita ("telefonata" or "task"), oggetto, scadenza (YYYY-MM-DD).
    Rules: lead.crea for a new person met (nome, cognome, azienda, argomento). For actions on an existing person or company put nome, cognome, azienda to identify them. A call back «in two months» becomes attivita.crea with tipo_attivita "telefonata" and scadenza computed from OGGI. A deal lost or cancelled becomes opportunita.chiudi_persa with motivo. Never invent names, emails, numbers or dates that were not said. If nothing should go to the CRM output [].
    """

    // MARK: Frasi fisse

    enum Frase {
        case benvenuto, benvenutoSenzaRegistrazioni, elenco, nonHoCapitoQuale, parliamoDi, cosaMettiamo, riepilogo
        case nessunaAzione, messeInCoda, messaInCodaUna, cosaCambio, nienteDaMettere, titoloSu, titoloLibero, io
        case contestoIncontro, estraggo, finora, suggerisco, tenute, allegaRelazione, riepilogoRelazione, titoloRelazione
        case giaAccettate, passaggi, regolaDomande, guardo
    }

    func frase(_ f: Frase) -> String {
        let tabella: [Frase: [String]] = [  // it, en, es, de
            .benvenuto: ["Ciao, sono Peppino. Mi parli di una registrazione? Dimmi sì o no.",
                         "Hi, I'm Peppino. Is this about a recording? Say yes or no.",
                         "Hola, soy Peppino. ¿Me hablas de una grabación? Di sí o no.",
                         "Hallo, ich bin Peppino. Geht es um eine Aufnahme? Sag ja oder nein."],
            .benvenutoSenzaRegistrazioni: ["Ciao, sono Peppino. Dimmi cosa mettiamo nel CRM.",
                                           "Hi, I'm Peppino. Tell me what goes into the CRM.",
                                           "Hola, soy Peppino. Dime qué ponemos en el CRM.",
                                           "Hallo, ich bin Peppino. Sag mir, was ins CRM soll."],
            .elenco: ["Le ultime: %@. Quale? Dimmi il numero, oppure altre.",
                      "The latest: %@. Which one? Say the number, or more.",
                      "Las últimas: %@. ¿Cuál? Dime el número, o más.",
                      "Die letzten: %@. Welche? Sag die Nummer, oder mehr."],
            .nonHoCapitoQuale: ["Non ho capito quale. Dimmi uno, due o tre, oppure altre.",
                                "I didn't catch which one. Say one, two or three, or more.",
                                "No entendí cuál. Di uno, dos o tres, o más.",
                                "Ich habe nicht verstanden, welche. Sag eins, zwei oder drei, oder mehr."],
            .parliamoDi: ["Va bene, parliamo di %@. Cosa mettiamo nel CRM?",
                          "Okay, let's talk about %@. What goes into the CRM?",
                          "Vale, hablemos de %@. ¿Qué ponemos en el CRM?",
                          "Gut, reden wir über %@. Was soll ins CRM?"],
            .cosaMettiamo: ["Ti ascolto: cosa mettiamo nel CRM? Quando hai finito di' metti in coda.",
                            "I'm listening: what goes into the CRM? When you're done say queue it.",
                            "Te escucho: ¿qué ponemos en el CRM? Cuando termines di ponlo en cola.",
                            "Ich höre zu: Was soll ins CRM? Wenn du fertig bist, sag in die Warteschlange."],
            .riepilogo: ["Ho capito %d azioni: %@. Le metto in coda? Dimmi sì o no.",
                         "I got %d actions: %@. Shall I queue them? Say yes or no.",
                         "He entendido %d acciones: %@. ¿Las pongo en cola? Di sí o no.",
                         "Ich habe %d Aktionen verstanden: %@. Soll ich sie einreihen? Sag ja oder nein."],
            .nessunaAzione: ["Non ho trovato niente da mettere nel CRM. Dimmelo in un altro modo?",
                             "I found nothing for the CRM. Can you put it another way?",
                             "No encontré nada para el CRM. ¿Me lo dices de otra forma?",
                             "Ich habe nichts fürs CRM gefunden. Sagst du es anders?"],
            .messeInCoda: ["Fatto: %d azioni in coda. Le confermi sul computer. Vuoi aggiungere altro?",
                           "Done: %d actions queued. You confirm them on the computer. Anything else?",
                           "Hecho: %d acciones en cola. Las confirmas en el ordenador. ¿Algo más?",
                           "Erledigt: %d Aktionen eingereiht. Du bestätigst sie am Computer. Noch etwas?"],
            .messaInCodaUna: ["Fatto: un'azione in coda. La confermi sul computer. Vuoi aggiungere altro?",
                              "Done: one action queued. You confirm it on the computer. Anything else?",
                              "Hecho: una acción en cola. La confirmas en el ordenador. ¿Algo más?",
                              "Erledigt: eine Aktion eingereiht. Du bestätigst sie am Computer. Noch etwas?"],
            .cosaCambio: ["Va bene, non metto niente in coda. Cosa cambio?",
                          "Okay, nothing queued. What should I change?",
                          "Vale, no pongo nada en cola. ¿Qué cambio?",
                          "Gut, nichts eingereiht. Was soll ich ändern?"],
            .nienteDaMettere: ["Non mi hai ancora detto niente da mettere nel CRM.",
                               "You haven't told me anything for the CRM yet.",
                               "Todavía no me has dicho nada para el CRM.",
                               "Du hast mir noch nichts fürs CRM gesagt."],
            .titoloSu: ["Peppino · %@", "Peppino · %@", "Peppino · %@", "Peppino · %@"],
            .titoloLibero: ["Peppino · dettatura", "Peppino · dictation", "Peppino · dictado", "Peppino · Diktat"],
            .io: ["Io", "Me", "Yo", "Ich"],
            .suggerisco: ["Dalla registrazione «%T» ti suggerisco: %@. Le teniamo? Poi dimmi cosa aggiungere.",
                          "From the recording «%T» I suggest: %@. Shall we keep them? Then tell me what to add.",
                          "De la grabación «%T» te sugiero: %@. ¿Las mantenemos? Luego dime qué añadir.",
                          "Aus der Aufnahme «%T» schlage ich vor: %@. Behalten wir sie? Dann sag mir, was dazu kommt."],
            .tenute: ["Tenute. Cosa aggiungiamo? Quando hai finito di' metti in coda.",
                      "Kept. What shall we add? When you're done say queue it.",
                      "Mantenidas. ¿Qué añadimos? Cuando termines di ponlo en cola.",
                      "Behalten. Was kommt dazu? Wenn du fertig bist, sag in die Warteschlange."],
            .allegaRelazione: ["Allego anche la relazione dell'incontro nel CRM? Dimmi sì o no.",
                               "Shall I also attach the meeting report in the CRM? Say yes or no.",
                               "¿Adjunto también el informe de la reunión en el CRM? Di sí o no.",
                               "Soll ich auch den Gesprächsbericht im CRM anhängen? Sag ja oder nein."],
            .riepilogoRelazione: ["Allegare la relazione di «%@»", "Attach the report of «%@»",
                                  "Adjuntar el informe de «%@»", "Bericht von «%@» anhängen"],
            .titoloRelazione: ["Relazione incontro · %@", "Meeting report · %@", "Informe de la reunión · %@", "Gesprächsbericht · %@"],
            .giaAccettate: ["Azioni già messe da parte (suggerite e accettate):", "Actions already set aside (suggested and accepted):",
                            "Acciones ya apartadas (sugeridas y aceptadas):", "Bereits vorgemerkte Aktionen (vorgeschlagen und angenommen):"],
            .passaggi: ["Passaggi della registrazione che riguardano l'ultima frase dell'utente:",
                        "Passages of the recording about the user's last sentence:",
                        "Fragmentos de la grabación sobre la última frase del usuario:",
                        "Stellen der Aufnahme zum letzten Satz des Nutzers:"],
            .regolaDomande: ["Se l'utente chiede cosa è stato detto nell'incontro (costi, tempi, accordi), rispondi in una o due frasi usando solo i passaggi e il riassunto della registrazione; se non c'è, dillo.",
                             "If the user asks what was said in the meeting (costs, timing, agreements), answer in one or two sentences using only the passages and the summary of the recording; if it is not there, say so.",
                             "Si el usuario pregunta qué se dijo en la reunión (costes, plazos, acuerdos), responde en una o dos frases usando solo los fragmentos y el resumen de la grabación; si no está, dilo.",
                             "Fragt der Nutzer, was im Termin gesagt wurde (Kosten, Zeiten, Absprachen), antworte in ein oder zwei Sätzen nur mit den Stellen und der Zusammenfassung der Aufnahme; steht es nicht drin, sag es."],
            .guardo: ["Va bene. Un attimo, guardo la registrazione.", "Okay. One moment, I'm looking at the recording.",
                      "Vale. Un momento, miro la grabación.", "Gut. Einen Moment, ich schaue mir die Aufnahme an."],
            .finora: ["Conversazione finora (non chiedere di nuovo dati già detti):",
                       "Conversation so far (do not ask again for details already given):",
                       "Conversación hasta ahora (no vuelvas a pedir datos ya dichos):",
                       "Bisheriges Gespräch (frag nicht erneut nach bereits genannten Angaben):"],
            .contestoIncontro: ["L'utente parla di questo incontro registrato, «%@»:",
                                "The user is talking about this recorded meeting, «%@»:",
                                "El usuario habla de esta reunión grabada, «%@»:",
                                "Der Nutzer spricht über diesen aufgenommenen Termin, «%@»:"],
            .estraggo: ["Un attimo, preparo le azioni.", "One moment, preparing the actions.",
                        "Un momento, preparo las acciones.", "Einen Moment, ich bereite die Aktionen vor."],
        ]
        let indice = ["it": 0, "en": 1, "es": 2, "de": 3][String(lingua.prefix(2))] ?? 0
        return tabella[f]?[indice] ?? ""
    }

    // MARK: Parole

    static let si: Set<String> = ["si", "sì", "certo", "ok", "okay", "va bene", "esatto", "volentieri", "yes", "yeah",
                                  "yep", "sure", "sí", "claro", "vale", "ja", "genau", "klar", "gerne", "conferma",
                                  "confermo", "procedi", "sì grazie", "si grazie"]
    static let no: Set<String> = ["no", "no grazie", "nope", "nein", "nein danke", "no gracias", "niente", "nessuna"]
    static let altre = ["altre", "altri", "altro", "more", "others", "más", "otras", "mehr", "andere", "weitere"]
    static let inCoda = ["metti in coda", "mettile in coda", "mettilo in coda", "in coda", "è tutto", "ho finito",
                         "queue it", "queue them", "that's it", "i'm done", "ponlo en cola", "en cola", "es todo",
                         "he terminado", "in die warteschlange", "einreihen", "das ist alles", "fertig"]
    static let ordinali: [[String]] = [
        ["1", "uno", "una", "primo", "prima", "one", "first", "primera", "primero", "eins", "erste", "ersten"],
        ["2", "due", "secondo", "seconda", "two", "second", "dos", "segunda", "segundo", "zwei", "zweite", "zweiten"],
        ["3", "tre", "terzo", "terza", "three", "third", "tres", "tercera", "tercero", "drei", "dritte", "dritten"],
    ]

    static func numeri(_ lingua: String) -> [String] {
        switch lingua.prefix(2) {
        case "en": ["one", "two", "three"]
        case "es": ["uno", "dos", "tres"]
        case "de": ["eins", "zwei", "drei"]
        default: ["uno", "due", "tre"]
        }
    }

    static let dataISO: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static let orarioISO: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    static func quando(_ data: Date, lingua: String) -> String {
        let locale = Locale(identifier: lingua)
        let ora = data.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
        if Calendar.current.isDateInToday(data) { return ["it": "oggi alle", "en": "today at", "es": "hoy a las", "de": "heute um"][String(lingua.prefix(2))].map { "\($0) \(ora)" } ?? ora }
        if Calendar.current.isDateInYesterday(data) { return ["it": "ieri alle", "en": "yesterday at", "es": "ayer a las", "de": "gestern um"][String(lingua.prefix(2))].map { "\($0) \(ora)" } ?? ora }
        return data.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
    }

    /// Minuscole, senza punteggiatura (tranne l'apostrofo), spazi singoli.
    static func normalizza(_ testo: String) -> String {
        testo.lowercased()
            .components(separatedBy: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "'")))
            .joined()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// La frase intera è una delle risposte (sì/no), al massimo con qualche parola in più all'inizio o in fondo.
    static func e(_ testo: String, in insieme: Set<String>) -> Bool {
        if insieme.contains(testo) { return true }
        let parole = testo.split(separator: " ").map(String.init)
        guard parole.count <= 4 else { return false }
        return parole.contains { insieme.contains($0) } && !parole.contains { (insieme == si ? no : si).contains($0) }
    }

    static func contiene(_ testo: String, _ frasi: [String]) -> Bool {
        frasi.contains { parola(testo, $0) }
    }

    static func parola(_ testo: String, _ cercata: String) -> Bool {
        " \(testo) ".contains(" \(cercata) ")
    }
}
