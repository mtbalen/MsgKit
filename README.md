# MsgKit

Outlook's `.msg` files and `winmail.dat` (TNEF) read in Swift, with no outside libraries: the compound file, the MAPI
properties, compressed RTF, attached messages and OLE objects. DocxKit's sibling.

- **Reads** the subject, the sender and whom it was sent for, recipients by type (To, Cc, Bcc), with their internet
  (SMTP) addresses even when Outlook kept Exchange ones (from the SMTP properties, or the message's own headers by
  name), the dates sent, received, created and modified, the internet headers, ids for threading (Message-ID,
  In-Reply-To, References, conversation topic), and the body as text, HTML and RTF.
- **Attachments**: files with their names, types and content ids (inline images marked as such), attached Outlook
  items read as messages in turn, OLE objects with their streams and the file packaged inside, and links (attachments
  by reference) listed without bytes.
- **TNEF**: `winmail.dat` read on its own (`TnefReader`) or found attached to a message (`attachment.tnef`), into the
  same `MsgMessage`.
- **RTF bodies**: decompressed, the HTML Outlook wraps in RTF taken out again, or the text of a plain RTF body.
  `message.htmlBody` and `message.textBody` give the best of what's there.
- **Exports** a message as a standard `.eml` (`message.emlData()`): text and HTML as alternatives, inline images beside
  the HTML, attachments after, attached messages as `message/rfc822`.
- **Opens compound files** in general (`CompoundFile`): streams by path, so old `.doc`, `.xls` and `.ppt` files can be
  looked inside too.

Foundation only (no AppKit): macOS 13 or later, iOS 16 or later.

## Using it

```swift
// Package.swift
.package(url: "https://github.com/mtbalen/MsgKit", from: "0.1.0")
```

```swift
import MsgKit

let message = try MsgReader.read(url)
print(message.subject, message.sender?.formatted ?? "", message.sentDate ?? "")
for recipient in message.recipients where recipient.kind == .to {
    print(recipient.address.name, recipient.address.email ?? "(Exchange only)")
}
print(message.textBody ?? "")

for attachment in message.visibleAttachments {
    switch attachment.content {
    case .file(let data): try data.write(to: folder.appendingPathComponent(attachment.fileName ?? "attachment"))
    case .message(let forwarded): print("attached email:", forwarded.subject)
    case .ole(let object): print("embedded object:", object.file?.name ?? "?")
    case .none: break
    }
    if let inner = attachment.tnef { print("winmail.dat holds", inner.attachments.count, "files") }
}

try message.emlData().write(to: emlURL)

let winmail = try TnefReader.read(winmailURL)
```

A file that isn't a message, or is too damaged to read, throws `MsgError.unreadable` with the reason in plain words.

## Safety

A `.msg` comes from anywhere, so the compound file is read with care. Every chain of sectors stops within the sectors
the file has, every tree is walked once without recursion, and each entry belongs to one storage, so a file whose
chains loop or whose storages share their trees is read in proportion to its size. All that's read from one file is
held to twice its size, attachments to 1,000, and items attached to items to 10 levels. TNEF lengths and counts are
checked against what's left, and RTF is tokenized without recursion. The tests include files damaged at random.

## Not in 0.1

Writing `.msg`; `.pst` and `.ost`; `.olm`; named properties (`__nameid_version1.0`); the content of old Office documents
(only their container); reading `.eml`.

## Tests

```sh
swift test
```

The tests make their messages in code (`Tests/MsgKitTests/Fixtures.swift`, a small compound file writer), plus one real
message from MSGReader (see `THIRD_PARTY_NOTICES.md`). Swift Testing, not XCTest.

## Licence

MIT: see `LICENSE`.
