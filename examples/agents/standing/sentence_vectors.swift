// Optional fixture encoder. The comparison supplies only synthetic text.
// Use the installed English model. Never request a model download.
import Foundation
import NaturalLanguage

guard let model = NLEmbedding.sentenceEmbedding(for: .english) else {
    fatalError("An installed English sentence embedding is required")
}

struct Batch: Encodable {
    let revision: Int
    let dimensions: Int
    let vectors: [[Double]]
}

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let texts = try JSONDecoder().decode([String].self, from: Data(contentsOf: url))
let vectors = try texts.map { text -> [Double] in
    guard let vector = model.vector(for: text), vector.count == model.dimension else {
        throw CocoaError(.coderInvalidValue)
    }
    return vector
}
let batch = Batch(revision: model.revision, dimensions: model.dimension, vectors: vectors)
FileHandle.standardOutput.write(try JSONEncoder().encode(batch))
