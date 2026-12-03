import Foundation

/// A file MsgKit can't read, with the reason in plain words.
public enum MsgError: Error, CustomStringConvertible, Equatable {
    case unreadable(String)

    public var description: String {
        switch self { case .unreadable(let reason): reason }
    }
}

/// Someone a message is from or to.
public struct MsgAddress: Sendable, Hashable {
    /// The name shown, such as "Jane Smith". May be empty, or be the address itself.
    public var name: String
    /// The internet (SMTP) address, such as `jane@example.com`, when the message holds one or it could be found in the
    /// message's headers. Nil for an Exchange address that can't be resolved.
    public var email: String?
    /// The address type: "SMTP", or "EX" for an Exchange address.
    public var addressType: String?
    /// The address in its own type: for an Exchange address, its X.500 distinguished name (`/O=EXCHANGELABS/OU=...`).
    public var rawAddress: String?

    public init(name: String, email: String? = nil, addressType: String? = nil, rawAddress: String? = nil) {
        self.name = name
        self.email = email
        self.addressType = addressType
        self.rawAddress = rawAddress
    }

    /// "Name <address>", or whichever of the two there is.
    public var formatted: String {
        guard let email, !email.isEmpty else { return name }
        if name.isEmpty || name.caseInsensitiveCompare(email) == .orderedSame { return email }
        return "\(name) <\(email)>"
    }
}

/// A recipient of a message, with how it was sent to them.
public struct MsgRecipient: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case to, cc, bcc
        /// A recipient type MsgKit doesn't name, such as a resource for a meeting.
        case other(Int)
    }

    public var kind: Kind
    public var address: MsgAddress

    public init(kind: Kind, address: MsgAddress) {
        self.kind = kind
        self.address = address
    }
}

/// An object embedded with OLE (a Word document pasted into an RTF message, a file packaged as an icon): the streams of
/// its storage, and the file inside, where one can be found.
public struct MsgOLEObject: Sendable, Hashable {
    /// The storage's class id, which names the application, such as Word's `{00020906-...}` or Packager's.
    public var classID: String?
    /// Every stream in the object's storage, by path (`CONTENTS`, `\u{1}Ole10Native`, `ObjectPool/_123/WordDocument`).
    public var streams: [String: Data]
    /// The file inside the object: a packaged file's name and bytes (from its `\u{1}Ole10Native` stream), or the
    /// `CONTENTS` or `Package` stream (as a PDF or an Office document is kept) with no name.
    public var file: (name: String?, data: Data)? {
        if let native = streams["\u{1}Ole10Native"], let packaged = OLE.packagedFile(native) { return packaged }
        if let data = streams["CONTENTS"] ?? streams["Package"] { return (nil, data) }
        return nil
    }

    public init(classID: String?, streams: [String: Data]) {
        self.classID = classID
        self.streams = streams
    }

    public static func == (a: Self, b: Self) -> Bool { a.classID == b.classID && a.streams == b.streams }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(classID)
        hasher.combine(streams)
    }
}

/// How a message's attachments are read.
public enum MsgAttachmentLoading: Sendable {
    /// Every attachment's bytes with the message.
    case withMessage
    /// The message's headers, body and attachments' names first; each attachment's bytes left in the file until
    /// `loaded()` asks for them (`.deferred`). A preview of a 50 MB email then reads kilobytes, not the 50 MB. Items
    /// attached to the message are read as messages, their own attachments left in the file too. The file is kept
    /// open (mapped, from a URL) while the message is.
    case onDemand
}

/// An attachment's content left in its file till it's wanted (`MsgAttachmentLoading.onDemand`).
public struct MsgDeferredContent: Sendable {
    /// Its size in bytes, when known: for a `.msg` exact, for a `.eml` close (worked out from its encoding's length,
    /// as it isn't decoded till it's loaded).
    public let size: Int?
    let reader: @Sendable () -> MsgAttachment.Content

    init(size: Int?, _ reader: @escaping @Sendable () -> MsgAttachment.Content) {
        self.size = size
        self.reader = reader
    }

    /// Reads the content from the file: `.file`, `.ole` or `.none`, never `.deferred`. Each call reads it again. `.none`
    /// too once what's been read from the file comes to twice its size (many attachments pointed at the same bytes,
    /// as only a damaged or hostile file has them); the same attachment read again isn't counted again.
    public func load() -> MsgAttachment.Content { reader() }
}

/// An attachment of a message.
public struct MsgAttachment: Sendable {
    public enum Content: Sendable {
        /// A file's bytes.
        case file(Data)
        /// An Outlook item attached to the message: a forwarded email, a meeting, a contact.
        case message(MsgMessage)
        /// An object embedded with OLE.
        case ole(MsgOLEObject)
        /// Nothing held in the message: an attachment by reference (a link to a file) or one whose bytes are missing
        /// or couldn't be read within the file's bounds.
        case none
        /// Left in the file, read with `loaded()` (a message read with `MsgAttachmentLoading.onDemand`).
        case deferred(MsgDeferredContent)
    }

    /// The file's name, long form preferred (PR_ATTACH_LONG_FILENAME, then the 8.3 one, then the display name). For an
    /// attached item without any of them, its subject.
    public var fileName: String?
    /// The name Outlook shows (PR_DISPLAY_NAME), if different from the file's.
    public var displayName: String?
    public var mimeType: String?
    /// The content id an HTML body refers to it by (`<img src="cid:...">`), without angle brackets.
    public var contentID: String?
    public var contentLocation: String?
    /// How it's attached (PR_ATTACH_METHOD): 1 by value, 2–4 by reference, 5 an Outlook item, 6 OLE.
    public var method: Int?
    /// Whether it's part of the body rather than an attachment the reader sees: hidden (PR_ATTACHMENT_HIDDEN), or
    /// marked as referred to by the HTML (ATT_MHTML_REF in PR_ATTACH_FLAGS).
    public var isInline: Bool
    public var content: Content

    public init(fileName: String? = nil, displayName: String? = nil, mimeType: String? = nil, contentID: String? = nil,
                contentLocation: String? = nil, method: Int? = nil, isInline: Bool = false, content: Content) {
        self.fileName = fileName
        self.displayName = displayName
        self.mimeType = mimeType
        self.contentID = contentID
        self.contentLocation = contentLocation
        self.method = method
        self.isInline = isInline
        self.content = content
    }

    /// Whether its content has been read: false only for one left in the file (`.deferred`).
    public var isLoaded: Bool {
        if case .deferred = content { return false }
        return true
    }

    /// The attachment with its content read, if it was left in the file; as it is otherwise.
    public func loaded() -> MsgAttachment {
        guard case .deferred(let deferred) = content else { return self }
        var copy = self
        copy.content = deferred.load()
        return copy
    }

    /// Its size in bytes: a file's, or what's known of one left in the file. Nil for an attached item or a link.
    public var size: Int? {
        switch content {
        case .file(let data): data.count
        case .ole(let object): object.file?.data.count
        case .deferred(let deferred): deferred.size
        case .message, .none: nil
        }
    }

    /// The file's bytes, or nil if it's an attached message, an OLE object, absent or not yet read (`loaded()`).
    public var data: Data? {
        if case .file(let data) = content { return data }
        return nil
    }

    /// The attached Outlook item, if it's one.
    public var message: MsgMessage? {
        if case .message(let message) = content { return message }
        return nil
    }

    /// Whether it's a TNEF stream (`winmail.dat`), by its first bytes: whatever it's called or labelled.
    public var isTNEF: Bool { data.map(TnefReader.isTNEF) ?? false }

    /// The message inside a TNEF attachment (`winmail.dat`), with its attachments, or nil if it isn't one or can't be
    /// read.
    public var tnef: MsgMessage? {
        guard isTNEF, let data else { return nil }
        return try? TnefReader.read(data)
    }
}

/// An Outlook message: from a `.msg` file, a TNEF stream (`winmail.dat`), or attached to either.
public struct MsgMessage: Sendable {
    /// The item's kind: "IPM.Note" for an email, "IPM.Appointment", "IPM.Contact", "IPM.Schedule.Meeting.Request"...
    public var messageClass: String?
    public var subject: String = ""
    /// The subject without its prefix ("RE: ", "FW: "), as Outlook threads by.
    public var conversationTopic: String?
    /// Who sent it.
    public var sender: MsgAddress?
    /// Whom it was sent for, when someone sent it on another's behalf (or from a shared mailbox).
    public var sentRepresenting: MsgAddress?
    /// The recipients, by type, as the message lists them.
    public var recipients: [MsgRecipient] = []
    /// The To, Cc and Bcc lines as Outlook shows them (names, separated by semicolons).
    public var displayTo: String?, displayCc: String?, displayBcc: String?
    /// When it was sent (PR_CLIENT_SUBMIT_TIME, or the Date header).
    public var sentDate: Date?
    /// When it arrived (PR_MESSAGE_DELIVERY_TIME).
    public var receivedDate: Date?
    public var creationDate: Date?
    public var modificationDate: Date?
    /// Its importance: 0 low, 1 normal, 2 high.
    public var importance: Int?
    /// The internet headers the message arrived with, as they came (absent for a message never sent or sent inside
    /// one Exchange organization).
    public var transportHeaders: String?
    public var messageID: String?
    public var inReplyTo: String?
    public var references: String?
    /// The plain-text body, as the message holds it.
    public var body: String?
    /// The HTML body, as the message holds it (decoded with its codepage or the charset it declares).
    public var html: String?
    /// The RTF body, decompressed.
    public var rtf: Data?
    public var attachments: [MsgAttachment] = []
    /// Its categories ("Disclosure", "Privileged").
    public var categories: [String] = []
    /// A meeting's or appointment's details (for meeting requests and calendar items).
    public var appointment: MsgAppointment?
    /// A task's details.
    public var task: MsgTask?
    /// A contact's details.
    public var contact: MsgContact?
    /// Every named property the message has, by set and name: Outlook's own fields beyond those above.
    public var namedProperties: [MsgNamedProperty: MsgValue] = [:]

    public init() {}

    /// The internet headers, unfolded, in order: name and value. Empty if there are none.
    public var headers: [(name: String, value: String)] { Headers.parse(transportHeaders ?? "") }

    /// The HTML body: as held, or taken out of an RTF body that wraps it (as Outlook keeps HTML mail it received), or
    /// the RTF body's formatting converted to HTML. Nil for a message with only plain text.
    public var htmlBody: String? {
        if let html, !html.isEmpty { return html }
        return rtf.flatMap(RTF.html)
    }

    /// The HTML body with its inline images (`cid:` references to attachments) written in as `data:` URLs, so it can be
    /// shown on its own, in a web view with no access to the message. Images not found are left as they were.
    public func htmlBodyWithInlineImages() -> String? {
        guard var html = htmlBody else { return nil }
        for attachment in attachments {
            guard let id = attachment.contentID, html.contains("cid:" + id), let data = attachment.loaded().data
            else { continue }
            let type = attachment.mimeType ?? MIMEType.guess(attachment.fileName) ?? "application/octet-stream"
            html = html.replacingOccurrences(of: "cid:" + id, with: "data:\(type);base64,\(data.base64EncodedString())")
        }
        return html
    }

    /// The body as plain text: as held, or from the RTF body, or from the HTML.
    public var textBody: String? {
        if let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return body }
        if let rtf, RTF.encapsulatedHTML(rtf) == nil, let text = RTF.text(rtf), !text.isEmpty { return text }
        return htmlBody.map(HTMLText.text)
    }

    /// The attachments a reader sees: those not inline in the body.
    public var visibleAttachments: [MsgAttachment] { attachments.filter { !$0.isInline } }

    /// The message with every attachment read that was left in the file, its attached items' too.
    public func loaded() -> MsgMessage {
        var copy = self
        copy.attachments = attachments.map { attachment in
            var attachment = attachment.loaded()
            if case .message(let inner) = attachment.content { attachment.content = .message(inner.loaded()) }
            return attachment
        }
        return copy
    }
}
