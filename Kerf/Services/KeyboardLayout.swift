import AppKit
import Carbon.HIToolbox

enum KeyboardLayout {
    static let us = layout(named: "US")

    /// The layout macOS uses for shortcuts while a non-Latin one, such as Russian or Japanese kana,
    /// is selected. If the selected layout is Latin, it's that one.
    static var latin: TISInputSource? {
        TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
    }

    /// The characters to compare with a shortcut. Non-Latin layouts may not have the letters and
    /// brackets used there, so for those it's what the key types in a Latin one.
    static func shortcutCharacters(for event: NSEvent, latin: @autoclosure () -> TISInputSource? = latin) -> String? {
        guard let typed = event.charactersIgnoringModifiers else { return nil }
        // What is a shortcut already stays one. Arrows and the like are the same in every layout.
        if isLetterOrBracket(typed) || typed == "+" || event.specialKey != nil { return typed }
        let latin = latin()
        let shift = event.modifierFlags.intersection(.shift)
        // Only letters and brackets. Others, such as the plus sign on the German key beside Ü,
        // would come as a surprise.
        if let character = characters(in: latin, keyCode: event.keyCode, modifiers: shift),
           isLetterOrBracket(character) { return character }
        // If the Latin layout types the same, it's the selected one, and the key means what it says.
        // Caps Lock is tried either way, as the event may or may not reflect it. So are dead keys.
        let isLatin = [shift, shift.union(.capsLock)].contains { modifiers in
            [true, false].contains {
                typed == characters(in: latin, keyCode: event.keyCode, modifiers: modifiers, deadKeysTypeNothing: $0)
            }
        }
        if isLatin { return typed }
        // Many Latin layouts, such as the German one, have no keys for brackets alone.
        if let bracket = characters(in: us, keyCode: event.keyCode, modifiers: shift),
           ["[", "]"].contains(bracket) { return bracket }
        return typed
    }

    private static func isLetterOrBracket(_ characters: String) -> Bool {
        characters.range(of: "^[A-Za-z\\[\\]]$", options: .regularExpression) != nil
    }

    /// One of the layouts that come with macOS, whether it's turned on or not.
    static func layout(named name: String) -> TISInputSource? {
        let id = [kTISPropertyInputSourceID: "com.apple.keylayout.\(name)"] as CFDictionary
        return (TISCreateInputSourceList(id, true)?.takeRetainedValue() as? [TISInputSource])?.first
    }

    /// What a key types in a layout on this Mac's kind of keyboard, with Shift and Caps Lock as in
    /// `modifiers`. Dead keys, such as the French one for accents, type the accent, or nothing if
    /// `deadKeysTypeNothing`.
    static func characters(in layout: TISInputSource?, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [],
                           deadKeysTypeNothing: Bool = false) -> String? {
        guard let layout, let property = TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buffer in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            let keys = (modifiers.contains(.shift) ? shiftKey : 0) | (modifiers.contains(.capsLock) ? alphaLock : 0)
            var deadKeys: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDown),
                                        UInt32(keys >> 8), UInt32(LMGetKbdType()),
                                        deadKeysTypeNothing ? 0 : OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                        &deadKeys,
                                        characters.count, &length, &characters)
            guard status == noErr else { return nil }
            return String(utf16CodeUnits: characters, count: length)
        }
    }
}

extension NSEvent {
    /// The system has shortcuts with the Globe key, such as Globe-E for the emoji. Arrows and the like always
    /// have this modifier.
    var isGlobeShortcut: Bool { modifierFlags.contains(.function) && specialKey == nil }
}
