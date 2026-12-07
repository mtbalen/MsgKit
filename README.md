# MsgKit

Email files read in Swift, with no outside libraries: Outlook's `.msg` and `winmail.dat` (TNEF), and internet
messages (`.eml`, Apple Mail's `.emlx`), all into one `MsgMessage`. The compound file, MAPI properties (named ones
too), compressed RTF, MIME, attached messages and OLE objects. DocxKit's sibling.

- **Reads** the subject, the sender and whom it was sent for, recipients by type (To, Cc, Bcc), with their internet
  (SMTP) addresses even when Outlook kept Exchange ones (from the SMTP properties, or the message's own headers by
  name), the dates sent, received, created and modified, the internet headers, ids for threading (Message-ID,
  In-Reply-To, References, conversation topic), and the body as text, HTML and RTF.
- **Attachments**: files with their names, types and content ids (inline images marked as such), attached Outlook
  items read as messages in turn, OLE objects with their streams and the file packaged inside, and links (attachments
  by reference) listed without bytes.
- **Meetings, tasks, contacts and categories**, from Outlook's named properties: a meeting's start, end, location,
  whether it's all day or recurs; a task's dates, status and progress; a contact's names, company, emails, phones
  and addresses. Every named property is there too, by set and name (`message.namedProperties`).
- **TNEF**: `winmail.dat` read on its own (`TnefReader`) or found attached to a message (`attachment.tnef`), a `.msg`
  or an `.eml` alike.
- **`.eml` and `.emlx`** (`EmlReader`): addresses, dates, ids, importance and keywords from the headers; text and
  HTML bodies from multipart/alternative; inline images from multipart/related; attachments with RFC 2231 names;
  forwarded messages read in turn. Base64, quoted-printable and charsets read as mail really has them.
  `MailReader.read(url)` reads any of the formats, by what the file holds.
- **RTF bodies**: decompressed, the HTML Outlook wraps in RTF taken out again, or a plain RTF body's formatting
  converted to HTML (paragraphs, alignment, bold, italic, underline, colours, links, tables).
  `message.htmlBody` and `message.textBody` give the best of what's there, and `htmlBodyWithInlineImages()` writes
  inline images in as `data:` URLs, for showing a message in a web view on its own.
- **Exports** a message as a standard `.eml` (`message.emlData()`): text and HTML as alternatives, inline images beside
  the HTML, attachments after, attached messages as `message/rfc822`.
- **Reads only what's wanted.** The file is mapped, not copied, and with `attachments: .onDemand` a message's
  headers, body and attachments' names and sizes are read first, each attachment's bytes only when `loaded()` asks
  for them: a preview of a 50 MB email reads kilobytes. Read whole, a stream is copied once, not three times.
- **Opens compound files** in general (`CompoundFile`): streams by path, so old `.doc`, `.xls` and `.ppt` files can be
  looked inside too.

Foundation only (no AppKit): macOS 13 or later, iOS 16 or later.

The package also provides the `CfbKit` library for readers that only need the compound-file
container. A SwiftPM target can depend on `.product(name: "CfbKit", package: "MsgKit")`
and use `import CfbKit` to access `CompoundFile`. Existing MsgKit clients can continue to
use `CompoundFile` through `import MsgKit`.

`docs/Example.msg` is a message to try it on: a meeting request with an inline image, a file, a forwarded email and a
`winmail.dat` inside it. The tests make it and check that the copy in `docs` is what they make.

## Using it

```swift
// Package.swift
.package(url: "https://github.com/mtbalen/MsgKit", from: "0.3.0")
```

```swift
import MsgKit

let message = try MailReader.read(url)   // .msg, winmail.dat, .eml or .emlx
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

if let meeting = message.appointment {
    print(meeting.start ?? "", meeting.location ?? "", message.recipients.count, "attendees")
}

let winmail = try TnefReader.read(winmailURL)

// A preview: headers and body now, attachments when they're opened.
let preview = try MailReader.read(url, attachments: .onDemand)
for attachment in preview.visibleAttachments {
    print(attachment.fileName ?? "?", attachment.size ?? 0, "bytes")   // nothing read yet
}
let first = preview.visibleAttachments.first?.loaded()   // its bytes read now: .file, .ole or .none
```

A file that isn't a message, or is too damaged to read, throws `MsgError.unreadable` with the reason in plain words.

## Safety

A `.msg` comes from anywhere, so the compound file is read with care. Every chain of sectors stops within the sectors
the file has, every tree is walked once without recursion, and each entry belongs to one storage, so a file whose chains
loop or whose storages share their trees is read in proportion to its size. All that's read from one file is held to
twice its size (an attachment left in the file and read later, the same on its own), attachments to 1,000, and
items attached to items to 10 levels. TNEF lengths and counts are checked against what's left, MIME nesting stops at 12
levels, and RTF is tokenized without recursion. Links in RTF become links only for web and mail addresses. The tests
include files of each kind damaged at random. Every public type is `Sendable` and the package builds in Swift 6's
language mode, so reading is safe off the main thread, in a `Task`, and an `.onDemand` message can be handed to another
thread and its attachments loaded there.

## Notes on Outlook's formats

- Outlook often keeps only an Exchange address (`/O=EXCHANGELABS/...`) where a reader wants an email address. The
  SMTP properties are tried first; failing them, the message's own internet headers, matched by name. When a message
  was sent on someone's behalf, the From header names them, not the sender, so the sender is found there only by name.
- Outlook keeps most HTML mail as RTF wrapping HTML (`\fromhtml1`): the HTML is in `\*\htmltag` groups, and what's
  marked `\htmlrtf` is RTF's own rendering of it, left out. Taking the HTML back out gives what was sent, not a
  conversion of a conversion. Only RTF that never was HTML is converted.
- A compound file is a file system in a file, and nothing in the format stops two streams sharing sectors or two
  storages sharing entries. So one budget (twice the file's size) covers everything read from a file, the message and
  every attachment loaded later from it, each stream counted once, and each directory entry is listed once in the
  whole file. Without that, a few kilobytes pointing at themselves could be read as gigabytes.

## Not yet

Writing `.msg`; `.pst` and `.ost`; `.olm`; the content of old Office documents (only their container); recurrence
patterns decoded from their binary form (Outlook's description is given); fonts and sizes in RTF converted to HTML;
named properties of attachments and recipients.

## Tests

```sh
swift test
```

The tests make their messages in code (`Tests/MsgKitTests/Fixtures.swift`, a small compound file writer), plus one real
message from MSGReader (see `THIRD_PARTY_NOTICES.md`) and `docs/Example.msg`. Swift Testing, not XCTest.

## Licence

MIT: see `LICENSE`.
