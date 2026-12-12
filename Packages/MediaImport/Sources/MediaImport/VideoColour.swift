import CoreVideo

// Colour description as ITU-T H.273 code points, the numbering AV1 sequence headers and Matroska's Colour element
// share. Nil means unspecified.
struct VideoColour: Equatable {
    var primaries: Int?
    var transfer: Int?
    var matrix: Int?
    var fullRange: Bool?

    static let unspecified = VideoColour()

    // H.273 code 2 is "unspecified"; 0 is reserved for primaries and transfer.
    init(primaries: Int? = nil, transfer: Int? = nil, matrix: Int? = nil, fullRange: Bool? = nil) {
        self.primaries = primaries.flatMap { $0 == 2 || $0 == 0 ? nil : $0 }
        self.transfer = transfer.flatMap { $0 == 2 || $0 == 0 ? nil : $0 }
        self.matrix = matrix.flatMap { $0 == 2 ? nil : $0 }
        self.fullRange = fullRange
    }

    // What the stream signals wins over the container; whatever neither gives follows from the matrix, which itself
    // defaults by frame height the way players treat untagged video (BT.709 from 720 lines up, else BT.601).
    func resolved(container: VideoColour?, height: Int) -> VideoColour {
        let matrix = matrix ?? container?.matrix ?? (height >= 720 ? 1 : 6)
        let implied = Self.implied(byMatrix: matrix)
        return VideoColour(
            primaries: primaries ?? container?.primaries ?? implied.primaries,
            transfer: transfer ?? container?.transfer ?? implied.transfer,
            matrix: matrix,
            fullRange: fullRange ?? container?.fullRange ?? false)
    }

    private static func implied(byMatrix matrix: Int) -> (primaries: Int, transfer: Int) {
        switch matrix {
        case 5: (5, 6)
        case 6: (6, 6)
        case 9, 10: (9, 14)
        default: (1, 1)
        }
    }

    func attach(to buffer: CVPixelBuffer) {
        if let primaries, let value = CVColorPrimariesGetStringForIntegerCodePoint(Int32(primaries)) {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, value.takeUnretainedValue(), .shouldPropagate)
        }
        if let transfer, let value = CVTransferFunctionGetStringForIntegerCodePoint(Int32(transfer)) {
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, value.takeUnretainedValue(), .shouldPropagate)
        }
        if let matrix, let value = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(matrix)) {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, value.takeUnretainedValue(), .shouldPropagate)
        }
    }
}
