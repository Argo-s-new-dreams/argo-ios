import Foundation
import MSAL
import UIKit

/// Configurazione della modalità cloud di Argo Live (laboratorio): la risorsa Azure OpenAI **dell'azienda** e la
/// registrazione Entra di Argo desktop. Nessuna chiave: si entra con l'account Microsoft dell'utente e con il suo
/// token l'app chiede alla risorsa una chiave temporanea per la sessione (vedi `RealtimeCloud`).
/// I valori non sono segreti: stanno nelle impostazioni (UserDefaults), in futuro anche dalla configurazione gestita.
struct ConfigurazioneCloud {
    var endpoint: String        // https://<risorsa>.openai.azure.com
    var deployment: String      // deployment del modello Realtime (es. gpt-realtime)
    var trascrizione: String    // facoltativo: deployment di trascrizione, per il testo di quello che dici
    var clientId: String        // registrazione Entra di Argo desktop (Application ID)
    var tenantId: String

    static var attuale: ConfigurazioneCloud {
        let d = UserDefaults.standard
        return ConfigurazioneCloud(
            endpoint: (d.string(forKey: "cloudEndpoint") ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            deployment: (d.string(forKey: "cloudDeployment") ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            trascrizione: (d.string(forKey: "cloudTrascrizione") ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            clientId: (d.string(forKey: "cloudClientId") ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            tenantId: (d.string(forKey: "cloudTenantId") ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var completa: Bool { mancanti.isEmpty }

    /// Nomi dei campi obbligatori ancora vuoti o non validi, nell'ordine della schermata.
    var mancanti: [String] {
        var m: [String] = []
        if URL(string: endpoint)?.scheme?.lowercased() != "https" { m.append("Endpoint (deve iniziare con https://)") }
        if deployment.isEmpty { m.append("Deployment") }
        if clientId.isEmpty { m.append("Client ID") }
        if tenantId.isEmpty { m.append("Tenant ID") }
        return m
    }

    /// https://<risorsa>.openai.azure.com (senza barra finale né percorso).
    var base: String {
        var e = endpoint
        while e.hasSuffix("/") { e.removeLast() }
        if let r = e.range(of: "/openai") { e = String(e[..<r.lowerBound]) }
        // Risorsa Foundry: l'indirizzo «services.ai.azure.com» ha anche la forma Azure OpenAI, che usa il Realtime
        if e.hasSuffix(".services.ai.azure.com") { e = e.replacingOccurrences(of: ".services.ai.azure.com", with: ".openai.azure.com") }
        return e
    }
}

enum ErroreCloud: LocalizedError {
    case nonConfigurato, nonAutenticato, servizio(Int, String), risposta, connessione(String)
    var errorDescription: String? {
        switch self {
        case .nonConfigurato: "Modalità cloud non configurata: servono endpoint, deployment, client ID e tenant."
        case .nonAutenticato: "Entra con il tuo account Microsoft in Parla con Argo › Cloud."
        case .servizio(let codice, let testo): "Azure OpenAI ha risposto \(codice): \(testo.prefix(200))"
        case .risposta: "Risposta inattesa da Azure OpenAI."
        case .connessione(let testo): "Connessione cloud non riuscita: \(testo)"
        }
    }
}

/// Accesso con l'account Microsoft (MSAL), token delegato per Azure OpenAI.
@MainActor
final class AccessoMicrosoft {
    static let condiviso = AccessoMicrosoft()
    static let ambito = ["https://cognitiveservices.azure.com/.default"]
    static let redirect = "msauth.blog.argosnewdreams.argo://auth"

    private var applicazione: MSALPublicClientApplication?
    private var configurata: (String, String)?

    private func app(_ c: ConfigurazioneCloud) throws -> MSALPublicClientApplication {
        if let applicazione, let conf = configurata, conf.0 == c.clientId, conf.1 == c.tenantId { return applicazione }
        guard let url = URL(string: "https://login.microsoftonline.com/\(c.tenantId)") else { throw ErroreCloud.nonConfigurato }
        let autorita = try MSALAADAuthority(url: url)
        let config = MSALPublicClientApplicationConfig(clientId: c.clientId, redirectUri: Self.redirect, authority: autorita)
        // Cache nel Portachiavi dell'app, senza gruppo condiviso (niente entitlement in più)
        config.cacheConfig.keychainSharingGroup = Bundle.main.bundleIdentifier ?? "blog.argosnewdreams.argo"
        let nuova = try MSALPublicClientApplication(configuration: config)
        applicazione = nuova
        configurata = (c.clientId, c.tenantId)
        return nuova
    }

    /// Nome dell'account con cui si è entrati, se c'è.
    func account(_ c: ConfigurazioneCloud = .attuale) -> String? {
        guard c.completa, let app = try? app(c) else { return nil }
        return (try? app.allAccounts())?.first?.username
    }

    /// Token senza interazione (per la scelta automatica e l'avvio in auto). Lancia se serve entrare di nuovo.
    func tokenSilenzioso(_ c: ConfigurazioneCloud = .attuale) async throws -> String {
        guard c.completa else { throw ErroreCloud.nonConfigurato }
        let app = try app(c)
        guard let account = (try? app.allAccounts())?.first else { throw ErroreCloud.nonAutenticato }
        let parametri = MSALSilentTokenParameters(scopes: Self.ambito, account: account)
        return try await withCheckedThrowingContinuation { cont in
            app.acquireTokenSilent(with: parametri) { risultato, errore in
                if let risultato { cont.resume(returning: risultato.accessToken) }
                else { cont.resume(throwing: errore ?? ErroreCloud.nonAutenticato) }
            }
        }
    }

    /// Entra con l'account Microsoft (finestra di accesso di Microsoft). Ritorna il nome dell'account.
    func entra(_ c: ConfigurazioneCloud = .attuale) async throws -> String {
        guard c.completa else { throw ErroreCloud.nonConfigurato }
        let app = try app(c)
        guard let scena = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let radice = scena.keyWindow?.rootViewController else { throw ErroreCloud.nonAutenticato }
        var presentante = radice
        while let sopra = presentante.presentedViewController { presentante = sopra }
        let web = MSALWebviewParameters(authPresentationViewController: presentante)
        let parametri = MSALInteractiveTokenParameters(scopes: Self.ambito, webviewParameters: web)
        return try await withCheckedThrowingContinuation { cont in
            app.acquireToken(with: parametri) { risultato, errore in
                if let risultato { cont.resume(returning: risultato.account.username ?? "") }
                else { cont.resume(throwing: errore ?? ErroreCloud.nonAutenticato) }
            }
        }
    }

    /// Token per un'altra risorsa dell'azienda (Dynamics, Business Central) con lo stesso account, senza interazione.
    func token(ambiti: [String], _ c: ConfigurazioneCloud = .attuale) async throws -> String {
        guard c.completa else { throw ErroreCloud.nonConfigurato }
        let app = try app(c)
        guard let account = (try? app.allAccounts())?.first else { throw ErroreCloud.nonAutenticato }
        let parametri = MSALSilentTokenParameters(scopes: ambiti, account: account)
        return try await withCheckedThrowingContinuation { cont in
            app.acquireTokenSilent(with: parametri) { risultato, errore in
                if let risultato { cont.resume(returning: risultato.accessToken) }
                else { cont.resume(throwing: errore ?? ErroreCloud.nonAutenticato) }
            }
        }
    }

    /// Consenso (finestra di Microsoft) ai permessi di un'altra risorsa: Dynamics o Business Central.
    func consenti(ambiti: [String], _ c: ConfigurazioneCloud = .attuale) async throws {
        guard c.completa else { throw ErroreCloud.nonConfigurato }
        let app = try app(c)
        guard let scena = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let radice = scena.keyWindow?.rootViewController else { throw ErroreCloud.nonAutenticato }
        var presentante = radice
        while let sopra = presentante.presentedViewController { presentante = sopra }
        let parametri = MSALInteractiveTokenParameters(scopes: ambiti,
                                                       webviewParameters: MSALWebviewParameters(authPresentationViewController: presentante))
        if let account = (try? app.allAccounts())?.first { parametri.account = account }
        let _: Void = try await withCheckedThrowingContinuation { cont in
            app.acquireToken(with: parametri) { risultato, errore in
                if risultato != nil { cont.resume() } else { cont.resume(throwing: errore ?? ErroreCloud.nonAutenticato) }
            }
        }
    }

    func esci(_ c: ConfigurazioneCloud = .attuale) {
        guard let app = try? app(c) else { return }
        for account in (try? app.allAccounts()) ?? [] { try? app.remove(account) }
    }

    /// Risposta della finestra di accesso (redirect msauth…).
    static func gestisci(_ url: URL) -> Bool {
        MSALPublicClientApplication.handleMSALResponse(url, sourceApplication: nil)
    }
}

/// Quando usare il cloud («cloudModo»): «automatico» (predefinito) se il telefono è lento per Gemma (meno di 7,5 GB
/// di memoria, come l'iPhone 14) o se Gemma non è scaricato; «sempre»; «mai». In ogni caso solo se la modalità cloud
/// è configurata e l'utente è già entrato con l'account Microsoft (token senza interazione).
enum SceltaCloud {
    static var telefonoLento: Bool { ProcessInfo.processInfo.physicalMemory < 7_500_000_000 }

    static var modo: String { UserDefaults.standard.string(forKey: "cloudModo") ?? "automatico" }

    @MainActor
    static func usaCloud() async -> Bool {
        let c = ConfigurazioneCloud.attuale
        guard c.completa, modo != "mai" else { return false }
        if modo == "automatico", !(telefonoLento || !ModelloLive.presente) { return false }
        return (try? await AccessoMicrosoft.condiviso.tokenSilenzioso(c)) != nil
    }
}
