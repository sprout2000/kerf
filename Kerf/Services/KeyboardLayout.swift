import AppKit
import Carbon.HIToolbox

enum KeyboardLayout {
    /// The characters to compare with a shortcut. Non-Latin layouts don't have the letters and
    /// brackets used there, so for those it's what the key types in a Latin one.
    static func shortcutCharacters(for event: NSEvent,
                                   latin: (UInt16, Bool) -> String? = latinCharacters) -> String? {
        guard let typed = event.charactersIgnoringModifiers else { return nil }
        // Arrows and the like are not ASCII either, but the same in every layout.
        if typed.allSatisfy(\.isASCII) || event.specialKey != nil { return typed }
        // Only letters and brackets. Others, such as the plus sign on the German key beside Ü,
        // would come as a surprise.
        guard let character = latin(event.keyCode, event.modifierFlags.contains(.shift)),
              character.range(of: "^[A-Za-z\\[\\]]$", options: .regularExpression) != nil
        else { return typed }
        return character
    }

    /// What a key types in the layout macOS uses for shortcuts while a non-Latin one, such as
    /// Russian or Japanese kana, is selected. If the selected layout is Latin, it's that one.
    static func latinCharacters(keyCode: UInt16, shift: Bool) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buffer in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            var deadKeys: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDown),
                                        shift ? UInt32(shiftKey >> 8) : 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys,
                                        characters.count, &length, &characters)
            guard status == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: characters, count: length)
        }
    }
}
