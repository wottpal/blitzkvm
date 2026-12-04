// Prints the text of the first QR code in a picture (a screenshot of the
// pairing sheet). Run by approvals-rig enroll --pairing-image.
import CoreImage
import Foundation
import Vision

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: qr.swift IMAGE\n".utf8))
    exit(2)
}
let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let image = CIImage(contentsOf: url) else {
    FileHandle.standardError.write(Data("can't read \(url.path) as a picture\n".utf8))
    exit(1)
}
let request = VNDetectBarcodesRequest()
request.symbologies = [.qr]
do {
    try VNImageRequestHandler(ciImage: image).perform([request])
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
guard let text = request.results?.compactMap(\.payloadStringValue).first else {
    FileHandle.standardError.write(Data("no QR code in \(url.path)\n".utf8))
    exit(1)
}
print(text)
