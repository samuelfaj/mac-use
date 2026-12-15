import Foundation
import XCTest
@testable import MacUse

final class KeyboardLayoutTests: XCTestCase {
    func testTableMapsCharactersThroughLayoutLayersInOrder() {
        // Key codes are positions: on an AZERTY-like layout code 0 types "q" and code 12 types "a".
        // A hard-coded US table would send cmd+q when the caller asked for cmd+a.
        let table = KeyboardLayout.table { keyCode, state in
            switch (keyCode, state) {
            case (0, 0): return "q"
            case (12, 0): return "a"
            case (20, 0): return "a"        // later key code for the same character loses
            case (18, 0): return "&"
            case (18, 0x02): return "1"     // shifted digit on the same physical key
            case (5, 0): return "x"
            case (6, 0x02): return "x"      // base layer wins over a later layer
            case (3, 0): return ""          // dead key output without a character
            case (4, 0): return "ab"        // multi-character output
            default: return nil
            }
        }
        XCTAssertEqual(table["a"], InputKey(code: 12, flags: []))
        XCTAssertEqual(table["q"], InputKey(code: 0, flags: []))
        XCTAssertEqual(table["1"], InputKey(code: 18, flags: .maskShift))
        XCTAssertEqual(table["&"], InputKey(code: 18, flags: []))
        XCTAssertEqual(table["x"], InputKey(code: 5, flags: []))
        XCTAssertNil(table["ab"])
        XCTAssertNil(table[""])
    }

    func testTableORsExtraStateIntoEveryTranslateCall() {
        // Command can select a separate layout layer (AZERTY digits under cmd);
        // dropping it maps those characters to the wrong key.
        let table = KeyboardLayout.table(extraState: 0x01) { keyCode, state in
            keyCode == 19 && state == 0x01 ? "2" : nil
        }
        XCTAssertEqual(table["2"], InputKey(code: 19, flags: []))
    }

    func testInstalledUSLayoutMapsCharactersToPhysicalCodes() throws {
        // Wrong key code means wrong shortcut: cmd+a must hit the key that types "a".
        guard let table = KeyboardLayout.layout(id: "com.apple.keylayout.US", command: false) else {
            throw XCTSkip("com.apple.keylayout.US is not installed")
        }
        XCTAssertEqual(table["a"], InputKey(code: 0, flags: []))
        XCTAssertEqual(table["A"], InputKey(code: 0, flags: .maskShift))
        XCTAssertEqual(table["/"], InputKey(code: 44, flags: []))
    }

    func testInstalledFrenchLayoutMapsAAndQToAZERTYPositions() throws {
        // On AZERTY the physical positions swap a and q; a US table turns cmd+a into cmd+q.
        guard let table = KeyboardLayout.layout(id: "com.apple.keylayout.French", command: false) else {
            throw XCTSkip("com.apple.keylayout.French is not installed")
        }
        XCTAssertEqual(table["a"], InputKey(code: 12, flags: []))
        XCTAssertEqual(table["q"], InputKey(code: 0, flags: []))
    }
}
