#if HAS_OWN_XML
import CIndiumXML
import Foundation

/// As much of Foundation's `XMLParser` as is used here, by a libxml2 of our own (LinuxApp/scripts/build-xml.sh): FoundationXML
/// takes the system's, which newer systems have under another name.
final class XMLParser {
    weak var delegate: (any XMLParserDelegate)?
    private let data: Data

    init(data: Data) { self.data = data }

    /// - Returns: whether it is well formed.
    func parse() -> Bool {
        let to = Unmanaged.passUnretained(self).toOpaque()
        return data.withUnsafeBytes { bytes in
            indium_xml_read(bytes.bindMemory(to: CChar.self).baseAddress, bytes.count, to, { to, name, words in
                var attributes: [String: String] = [:], word = words!
                while let name = word[0], let value = word[1] {
                    attributes[String(cString: name)] = String(cString: value)
                    word += 2
                }
                let parser = XMLParser.of(to)
                parser.delegate?.parser(parser, didStartElement: String(cString: name!), namespaceURI: nil, qualifiedName: nil, attributes: attributes)
            }, { to, text, length in
                let parser = XMLParser.of(to)
                parser.delegate?.parser(parser, foundCharacters: String(decoding: UnsafeRawBufferPointer(start: text, count: length), as: UTF8.self))
            }, { to, name in
                let parser = XMLParser.of(to)
                parser.delegate?.parser(parser, didEndElement: String(cString: name!), namespaceURI: nil, qualifiedName: nil)
            })
        }
    }

    private static func of(_ pointer: UnsafeMutableRawPointer?) -> XMLParser { Unmanaged.fromOpaque(pointer!).takeUnretainedValue() }
}

protocol XMLParserDelegate: AnyObject {
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String])
    func parser(_ parser: XMLParser, foundCharacters string: String)
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?)
}
#endif
