import Foundation
import Testing
@testable import Kerf

struct LocalizationTests {
    /// French counts the enabled segments, the others all of them.
    @Test(arguments: [
        ("en", "1 of 1 segment", "1 of 3 segments", "1 keyframe", "2 keyframes"),
        ("de", "1 von 1 Segment", "1 von 3 Segmenten", "1 Schlüsselbild", "2 Schlüsselbilder"),
        ("es", "1 de 1 segmento", "1 de 3 segmentos", "1 fotograma clave", "2 fotogramas clave"),
        ("fr", "1 segment sur 1", "1 segment sur 3", "1 image clé", "2 images clés"),
        ("ja", "1 個中 1 個のセグメント", "3 個中 1 個のセグメント", "キーフレーム 1 個", "キーフレーム 2 個"),
        ("pt", "1 de 1 segmento", "1 de 3 segmentos", "1 quadro-chave", "2 quadros-chave"),
        ("zh-Hans", "1 / 1 个片段", "1 / 3 个片段", "1 个关键帧", "2 个关键帧"),
    ])
    func countsMatchTheirNouns(language: String, oneOfOne: String, oneOfThree: String,
                               oneKeyframe: String, twoKeyframes: String) throws {
        let app = Bundle(for: EditorModel.self)
        let bundle = try #require(app.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)))
        let locale = Locale(identifier: language)
        func segments(_ enabled: Int, of all: Int) -> String {
            String(localized: "\(enabled) of \(all) segments", bundle: bundle, locale: locale)
        }
        func keyframes(_ count: Int) -> String {
            String(localized: "\(count) keyframes", bundle: bundle, locale: locale)
        }
        #expect(segments(1, of: 1) == oneOfOne)
        #expect(segments(1, of: 3) == oneOfThree)
        #expect(keyframes(1) == oneKeyframe)
        #expect(keyframes(2) == twoKeyframes)
    }
}
