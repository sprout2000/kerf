import AppKit
import Carbon.HIToolbox

enum KeyboardLayout {
    @MainActor static let us = layout(named: "US")

    /// The layout macOS uses for shortcuts while a non-Latin one, such as Russian or Japanese kana,
    /// is selected. If the selected layout is Latin, it's that one.
    static var latin: TISInputSource? {
        TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
    }

    /// Input methods, such as the Japanese one, have a Latin layout even while they type something else.
    static var selected: TISInputSource? {
        TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
    }

    /// The characters to compare with a shortcut. Non-Latin layouts may not have the letters and
    /// brackets used there, so for those it's what the key types in a Latin one.
    @MainActor
    static func shortcutCharacters(for event: NSEvent, latin: @autoclosure () -> TISInputSource? = latin,
                                   selected: @autoclosure () -> TISInputSource? = selected,
                                   keyboard: UInt32 = thisKeyboard) -> String? {
        guard let typed = event.charactersIgnoringModifiers else { return nil }
        // Arrows and the like are the same in every layout.
        if typed == "+" || event.specialKey != nil { return typed }
        let latin = latin()
        let shift = event.modifierFlags.intersection(.shift)
        func characters(in layout: TISInputSource?, modifiers: NSEvent.ModifierFlags,
                        deadKeysTypeNothing: Bool = false) -> String? {
            self.characters(in: layout, keyCode: event.keyCode, modifiers: modifiers,
                            deadKeysTypeNothing: deadKeysTypeNothing, keyboard: keyboard)
        }
        func bracket(in layout: TISInputSource?) -> String? {
            characters(in: layout, modifiers: shift).flatMap { isBracket($0) ? $0 : nil }
        }
        /// In Turkish, "İ" is the capital of "i", and "I" that of "ı", which is another key.
        func smallTurkishI(for capital: String?) -> String? {
            guard let capital, let small = ["İ": "i", "I": "ı"][capital],
                  characters(in: latin, modifiers: []) == small else { return nil }
            return small
        }
        if let small = smallTurkishI(for: typed) { return small }
        // Non-Latin layouts may type letters and brackets with Shift or Caps Lock, on keys that mean something else.
        // Those that are typed without them stay, also as the system doesn't count some Latin layouts as such.
        let character = characters(in: latin, modifiers: shift)
        if isLetterOrBracket(typed), let character, isLetter(typed) || isLetter(character) {
            let selected = selected()
            if !canTypeASCII(selected), characters(in: selected, modifiers: []).map(isLetterOrBracket) != true {
                return smallTurkishI(for: character) ?? (isLetterOrBracket(character) ? character : nil)
            }
        }
        // Many layouts for scripts written from right to left have both the other way round. Like the system's
        // shortcuts, they go by the Latin layout.
        if isBracket(typed), let reference = [latin, us].first(where: { bracket(in: $0) != nil }),
           let latinBracket = bracket(in: reference), latinBracket != typed {
            func types(_ character: String, _ layout: TISInputSource?, _ key: UInt16) -> Bool {
                self.characters(in: layout, keyCode: key, modifiers: shift, keyboard: keyboard) == character
            }
            let selected = selected()
            let isMirrored = (0..<128).contains { types(typed, reference, $0) && types(latinBracket, selected, $0) }
            return isMirrored ? latinBracket : typed
        }
        // What is a shortcut already stays one.
        if isLetterOrBracket(typed) { return typed }
        // Only letters and brackets. Others, such as the plus sign on the German key beside Ü,
        // would come as a surprise.
        if let small = smallTurkishI(for: character) { return small }
        if let character, isLetterOrBracket(character) { return character }
        // Dead keys that type nothing are the same in all layouts.
        if typed.isEmpty, id(of: latin) == id(of: selected()) { return typed }
        // If the Latin layout types the same, it's the selected one, and the key means what it says.
        // Caps Lock is tried either way, as the event may or may not reflect it. So are dead keys.
        let isLatin = !typed.isEmpty && [shift, shift.union(.capsLock)].contains { modifiers in
            [true, false].contains { typed == characters(in: latin, modifiers: modifiers, deadKeysTypeNothing: $0) }
        }
        if isLatin { return typed }
        // Many Latin layouts, such as the German one, have no keys for brackets alone.
        return bracket(in: us) ?? typed
    }

    private static func isBracket(_ characters: String) -> Bool { ["[", "]"].contains(characters) }

    private static func isLetter(_ characters: String) -> Bool {
        characters.range(of: "^[A-Za-z]$", options: .regularExpression) != nil
    }

    /// Whether the system counts the layout as a Latin one. Also if that isn't known.
    private static func canTypeASCII(_ layout: TISInputSource?) -> Bool {
        guard let layout, let property = TISGetInputSourceProperty(layout, kTISPropertyInputSourceIsASCIICapable)
        else { return true }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(property).takeUnretainedValue())
    }

    private static func isLetterOrBracket(_ characters: String) -> Bool { isLetter(characters) || isBracket(characters) }

    private static func id(of layout: TISInputSource?) -> String? {
        guard let layout, let property = TISGetInputSourceProperty(layout, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
    }

    /// The kind of keyboard: some keys have other places on European or Japanese ones.
    static var thisKeyboard: UInt32 { UInt32(LMGetKbdType()) }

    /// One of the layouts that come with macOS, whether it's turned on or not.
    static func layout(named name: String) -> TISInputSource? {
        let id = [kTISPropertyInputSourceID: "com.apple.keylayout.\(name)"] as CFDictionary
        return (TISCreateInputSourceList(id, true)?.takeRetainedValue() as? [TISInputSource])?.first
    }

    /// What a key types in a layout on a kind of keyboard, with Shift and Caps Lock as in
    /// `modifiers`. Dead keys, such as the French one for accents, type the accent, or nothing if
    /// `deadKeysTypeNothing`.
    static func characters(in layout: TISInputSource?, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [],
                           deadKeysTypeNothing: Bool = false, keyboard: UInt32 = thisKeyboard) -> String? {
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
                                        UInt32(keys >> 8), keyboard,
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
