import Foundation

/// Peppino in cloud: istruzioni e attrezzi (function calling) per il modello Realtime. Il dialogo lo guida il
/// modello; i dati (registrazioni, passaggi, coda delle azioni) li dà il telefono, tramite `RegiaTacc`.
enum PeppinoCloud {
    static func nomeLingua(_ lingua: String) -> String {
        switch lingua.prefix(2) {
        case "en": "English"
        case "es": "Spanish"
        case "de": "German"
        default: "Italian"
        }
    }

    /// Per Argo senza Peppino: chiusura a voce.
    static func chiusura(lingua: String) -> String {
        "\n\nSpeak \(nomeLingua(lingua)). When the user says goodbye or asks to close or stop the conversation, say a very short goodbye and call chiudi_conversazione."
    }

    @MainActor
    static func istruzioni(lingua: String, regia: RegiaTacc) -> String {
        let oggi = ISO8601DateFormatter.string(from: .now, timeZone: .current, formatOptions: [.withFullDate])
        return regia.istruzioniDialogo(contesto: nil) + """


        You are talking in real time, in \(nomeLingua(lingua)), with a salesperson who is often driving. Today is \(oggi).
        Let the user finish: never talk over them; replies of one short sentence while they dictate.
        Flow:
        1. Greet briefly as Peppino and ask whether they want to talk about one of their recordings.
        2. If yes, call elenca_registrazioni and read at most the first three (number, title, when), then call scegli_registrazione with their answer.
        3. When a recording is chosen and its content is available, suggest at most three CRM actions clearly supported by it (for example a promised call back, a deal with an amount) and ask if they want to keep them. Never invent names, numbers or dates.
        4. Questions about what was said in the meeting (costs, timing, agreements): call cerca_nella_registrazione and answer in one or two sentences from what it returns; if nothing is found, say so.
        5. Collect what the user dictates for the CRM: new or updated leads, opportunities, notes, calls or tasks with a due date, lost deals.
        6. When they say «queue it» / «metti in coda» / «è tutto», call proponi_azioni with ALL the actions (kept suggestions plus dictated ones), read the short summaries and ask for a yes or no.
        7. If yes and a recording was chosen, ask whether to also attach the meeting report to the CRM; then call metti_in_coda with allega_relazione true or false. Tell them they confirm the actions on the computer.
        8. When they say goodbye or ask to close, say a very short goodbye and call chiudi_conversazione.
        Never say anything has been written to the CRM: the phone only queues actions.
        """
    }

    private static let campiAzione: [String: Any] = {
        var p: [String: Any] = [
            "tipo": ["type": "string", "enum": ["lead.crea", "lead.aggiorna", "lead.squalifica", "contatto.aggiorna",
                                                 "opportunita.crea", "opportunita.aggiorna", "opportunita.chiudi_persa",
                                                 "nota.crea", "attivita.crea"]],
            "riepilogo": ["type": "string", "description": "One short sentence in the user's language"],
            "frase": ["type": "string", "description": "The user's or the meeting's words it comes from"],
            "valore_stimato": ["type": "number", "description": "Euro"],
            "tipo_attivita": ["type": "string", "enum": ["telefonata", "task"]],
            "origine": ["type": "string", "enum": ["fiera", "altro"]],
        ]
        for k in ["nome", "cognome", "azienda", "ruolo", "email", "telefono", "cellulare", "argomento", "descrizione",
                  "motivo", "opportunita", "titolo", "testo", "oggetto"] {
            p[k] = ["type": "string"]
        }
        for k in ["scadenza", "data_chiusura_stimata"] { p[k] = ["type": "string", "description": "YYYY-MM-DD"] }
        return p
    }()

    static let attrezzoChiudi = RealtimeCloud.Attrezzo(
        nome: "chiudi_conversazione", descrizione: "Close the voice conversation (the user said goodbye or asked to stop).",
        parametri: ["type": "object", "properties": [:] as [String: Any]])

    static let attrezzi: [RealtimeCloud.Attrezzo] = [
        .init(nome: "elenca_registrazioni", descrizione: "List the user's latest recorded meetings on the phone, numbered.",
              parametri: ["type": "object", "properties": [:] as [String: Any]]),
        .init(nome: "scegli_registrazione",
              descrizione: "Choose the recording the user wants to talk about, by number or by words of its title. Returns its summary if available.",
              parametri: ["type": "object", "properties": ["riferimento": ["type": "string"]], "required": ["riferimento"]]),
        .init(nome: "cerca_nella_registrazione",
              descrizione: "Find what was said in the chosen recording about a topic (costs, timing, agreements…).",
              parametri: ["type": "object", "properties": ["domanda": ["type": "string"]], "required": ["domanda"]]),
        .init(nome: "proponi_azioni",
              descrizione: "Prepare ALL the CRM actions to queue (kept suggestions plus dictated ones). Returns their summaries.",
              parametri: ["type": "object",
                          "properties": ["azioni": ["type": "array", "items": ["type": "object", "properties": campiAzione,
                                                                                    "required": ["tipo", "riepilogo"]]]],
                          "required": ["azioni"]]),
        .init(nome: "metti_in_coda",
              descrizione: "After the user's yes: queue the prepared actions for confirmation on the computer, optionally attaching the meeting report.",
              parametri: ["type": "object", "properties": ["allega_relazione": ["type": "boolean"]], "required": ["allega_relazione"]]),
        attrezzoChiudi,
    ]
}
