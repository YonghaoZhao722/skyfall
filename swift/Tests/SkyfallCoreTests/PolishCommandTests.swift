import Foundation
import Testing
@testable import SkyfallCore

/// Commands said in Polish and read as the English ones.
@Suite struct PolishCommandTests {
    private func plan(_ task: String, front: String? = nil) -> InstantPlan? {
        let app = front.flatMap { AppIndex.shared.resolve($0).singleApp }.map { FrontAppInfo(name: $0.name, bundleId: $0.bundleId) }
        return instantPlan(ActArgs(
            task: task, treeFile: nil, image: nil, threshold: 0.9, noVision: true, shortlist: nil,
            model: URL(fileURLWithPath: "/usr/bin/true"), litertLib: nil, dispatchDir: nil
        ), elements: [], keymap: nil, frontApp: app)
    }

    private func steps(_ task: String, front: String? = nil) -> [String] {
        (plan(task, front: front)?.steps ?? []).map { step in
            switch step {
            case .open(let app): "open \(app.name)"
            case .press(let combo): combo.keys
            default: "other"
            }
        }
    }

    @Test("A command in Polish is the English one, also without the Polish letters", arguments: [
        ("przewiń w dół", Command.scroll(.down, amount: 1)), ("Przewiń trochę w dół.", .scroll(.down, amount: 1)),
        ("przewiń na sam dół", .scroll(.down, amount: 5)), ("przewiń do góry", .scroll(.up, amount: 1)), ("niżej", .scroll(.down, amount: 1)),
        ("przewiń na górę", .scroll(.up, amount: 5)), ("jeszcze raz", .repeatLast), ("więcej", .repeatLast),
        ("otwórz nową kartę", .newTab), ("nowa karta", .newTab), ("zamknij kartę", .closeTab), ("zamknij tę zakładkę", .closeTab),
        ("następna karta", .nextTab), ("przejdź do poprzedniej karty", .prevTab), ("nowe okno", .newWindow), ("zamknij okno", .closeWindow(name: nil)),
        ("wstecz", .back), ("wróć", .back), ("cofnij się", .back), ("do przodu", .forward), ("odśwież stronę", .reload),
        ("cofnij", .undo), ("przywróć", .redo), ("skopiuj to", .copy), ("wklej", .paste), ("wytnij", .cut), ("zaznacz wszystko", .selectAll),
        ("zapisz", .save), ("wydrukuj", .print), ("powiększ", .zoomIn), ("pomniejsz", .zoomOut), ("rzeczywisty rozmiar", .actualSize),
        ("znajdź fakturę", .find(text: "fakturę")), ("wyszukaj fakturę na tej stronie", .find(text: "fakturę")),
        ("zamknij Safari", .quitApp(name: "safari")), ("wyjdź z Safari", .quitApp(name: "safari")), ("zamknij aplikację", .quitApp(name: "")),
        ("gdzie jest przycisk Wyślij", .point(target: "przycisk wyślij")), ("Proszę, przewiń w dół", .scroll(.down, amount: 1)),
        ("przestań", .sessionControl(verb: "stop")), ("anuluj", .sessionControl(verb: "stop")),
    ])
    func commands(said: String, command: Command) {
        #expect(parseRequest(said) == .single(command))
        #expect(parseRequest(said.decomposedStringWithCanonicalMapping) == .single(command))
    }

    @Test("Typed without the Polish letters", arguments: [
        ("przewin w dol", Command.scroll(.down, amount: 1)), ("otworz nowa karte", .newTab), ("wroc", .back), ("odswiez", .reload),
        ("nacisnij spacje", .press(KeyCombo(machine: "space")!)),
    ])
    func bare(said: String, command: Command) {
        #expect(parseRequest(said) == .single(command))
    }

    @Test("A key by its Polish name, or its English one", arguments: [
        ("naciśnij Enter", "return"), ("wciśnij klawisz Escape", "escape"), ("naciśnij spację", "space"),
        ("naciśnij strzałkę w dół", "down"), ("naciśnij cmd+t", "cmd+t"), ("naciśnij 7", "7"),
    ])
    func keys(said: String, key: String) throws {
        #expect(parseRequest(said) == .single(.press(try #require(KeyCombo(machine: key)))))
    }

    @Test("Apps open and quit, whatever form the name takes", arguments: [
        ("otwórz Safari", ["open Safari"]), ("Otwórz safari.", ["open Safari"]), ("otworz safari", ["open Safari"]),
        ("Proszę, otwórz aplikację Notatki", ["open Notes"]), ("czy możesz otworzyć pocztę?", ["open Mail"]),
        ("uruchom mi Kalkulator, proszę", ["open Calculator"]), ("przejdź do kalendarza", ["open Calendar"]),
        ("włącz Kalkulator", ["open Calculator"]), ("zamknij Notatki", ["open Notes", "cmd+q"]), ("wyjdź z notatek", ["open Notes", "cmd+q"]),
        ("otwórz Safari i Notatki", ["open Safari", "open Notes"]),
        ("otwórz Kalkulator i zamknij Notatki", ["open Calculator", "open Notes", "cmd+q"]),
    ])
    func apps(said: String, expected: [String]) {
        #expect(steps(said) == expected)
    }

    @Test("Opening an app goes on with what else was asked", arguments: [
        "otwórz Safari i wyszukaj koty", "otwórz Safari, a potem wyszukaj koty", "Otwórz Safari, wyszukaj koty",
    ])
    func goesOn(said: String) throws {
        let planned = try #require(plan(said))
        #expect(planned.steps.count == 1 && planned.continues)
        #expect(planned.note == "continues: search for koty")
    }

    @Test("What names no app opens and quits none", arguments: [
        "otwórz folder Pobrane", "otwórz pierwszy link", "otwórz ostatnią wiadomość", "zamknij to okienko", "zamknij wiadomość",
        "zamknij wszystko", "zakończ rozmowę", "włącz powiadomienia", "włącz bluetooth", "nie otwieraj Safari",
    ])
    func noApp(said: String) {
        #expect(steps(said, front: "safari").isEmpty)
    }

    @Test("Text to type keeps its letters and its case")
    func typing() {
        #expect(parseRequest("wpisz Cześć, Aniu!") == .single(.type(text: "Cześć, Aniu!")))
        #expect(typingPayload("wpisz Dzień dobry") == "Dzień dobry")
        for said in ["wpisz w pasku adresu", "wpisz moje imię", "wpisz hasło", "wpisz koty w pole wyszukiwania", "napisz wiadomość do Ani"] {
            #expect(parseRequest(said) == nil, "\(said)")
        }
    }

    @Test("An address, and a search")
    func addresses() {
        func url(_ said: String) -> String? {
            guard case .single(.openURL(let url, _))? = parseRequest(said) else { return nil }
            return url
        }
        #expect(url("otwórz stronę youtube.com")?.contains("youtube.com") == true)
        #expect(url("wejdź na amazon.com")?.contains("amazon.com") == true)
        #expect(url("wyszukaj koty na YouTube")?.contains("youtube.com/results?search_query=koty") == true)
        #expect(url("wyszukaj w Google przepis na chleb")?.contains("google.com/search?q=przepis") == true)
        #expect(isSearchRequest("wyszukaj sól i pieprz") && typingPayload("wyszukaj sól i pieprz") == "sól i pieprz")
    }

    @Test("What only looks like a command stays as it was said", arguments: [
        "dalej", "dodaj kartę", "zapisz jako PDF", "skopiuj link", "powiększ okno", "cofnij wysłanie", "otwórz", "wklej obraz pod spodem",
        "wpisz cześć i naciśnij Enter", "wyszukaj koty i otwórz pierwszy wynik",
    ])
    func unchanged(said: String) {
        #expect(Language.inEnglish(said) == said)
        #expect(parseRequest(said) == nil)
    }

    @Test("English and Spanish requests are not read as Polish ones")
    func others() throws {
        func requests(_ file: String, _ list: String, _ key: String) throws -> [String] {
            let data = try Data(contentsOf: repoRoot().appendingPathComponent(file))
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (json?[list] as? [[String: Any]] ?? []).compactMap { $0[key] as? String }
        }
        let said = try requests("bench/natural/manifest.json", "entries", "command")
            + requests("bench/everyday/cases.json", "cases", "text") + requests("bench/voice/manifest.json", "entries", "command")
            + Array(Language.spanish.commands.whole.keys) + Language.spanish.commands.starts.map { $0.said + "Safari" }
        #expect(said.count >= 300)
        let polish = Language.polish.commands
        for text in said {
            #expect(polish.english(for: text) == nil, "\(text)")
            let lowered = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,!? "))
            #expect(!polish.openings.contains { lowered.hasPrefix($0 + " ") || lowered.hasPrefix($0 + ",") }, "\(text)")
            #expect(!polish.endings.contains { lowered.hasSuffix(" " + $0) }, "\(text)")
        }
    }

    @Test("The lists are written the way a request is compared, and say each thing once")
    func lists() {
        let commands = Language.polish.commands
        #expect(commands.repeated.isEmpty, "\(commands.repeated)")
        for phrase in Array(commands.whole.keys) + commands.starts.map(\.said) + commands.openings + commands.endings {
            #expect(phrase == phrase.lowercased().precomposedStringWithCanonicalMapping && !phrase.contains("  "), "\(phrase)")
        }
        for english in Set(commands.whole.values) { #expect(parseRequest(english) != nil, "\(english)") }
    }
}
