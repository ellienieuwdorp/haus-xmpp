import Foundation

extension MessageStore {
    static let attachmentColumns = """
        a.name,a.media_type,a.size,a.width,a.height,a.hash,a.cipher_hash,a.secret,a.url,a.upload_state,a.task_id,a.sealed_account
        """
    static let linkPreviewColumns = "p.url,p.title,p.summary,p.image_data,p.image_type,p.image_alt,p.source"
    // The rows `decodeRow` reads. The joins add at most one row each, so `messages` alone decides what is found and in
    // which order.
    static let selectMessages = """
        SELECT \(columns),\(attachmentColumns),\(linkPreviewColumns) FROM messages
        LEFT JOIN attachments a ON a.account_id=messages.account_id AND a.message_id=messages.id
        LEFT JOIN message_link_previews p ON p.account_id=messages.account_id AND p.message_id=messages.id
        """

    static func decodeRow(_ row: [Value]) throws -> StoredMessage {
        var message = try decode(row)
        let attachment = Array(row[16..<28])
        if case .text(let name) = attachment[0] {
            message.attachment = StoredAttachment(name: name, mediaType: attachment[1].string, size: attachment[2].integer,
                                                  width: optionalInteger(attachment[3]), height: optionalInteger(attachment[4]),
                                                  hash: attachment[5].string, cipherHash: attachment[6].optionalString,
                                                  secret: attachment[7].data ?? Data(), url: attachment[8].optionalString,
                                                  uploadState: attachment[9].optionalString.flatMap(StoredAttachment.UploadState.init(rawValue:)),
                                                  uploadTaskID: optionalInteger(attachment[10]))
            message.attachment?.sealedAccount = attachment[11].optionalString
        }
        message.linkPreview = decodeLinkPreview(Array(row[28...]))
        return message
    }

    // Nil when the row has no preview (a NULL url from the join).
    private static func decodeLinkPreview(_ values: [Value]) -> StoredLinkPreview? {
        guard let url = values[0].optionalString, let source = values[6].optionalString.flatMap(StoredLinkPreview.Source.init) else { return nil }
        return StoredLinkPreview(url: url, title: values[1].optionalString, summary: values[2].optionalString, imageData: values[3].data,
                                 imageType: values[4].optionalString, imageAlt: values[5].optionalString, source: source)
    }
}
