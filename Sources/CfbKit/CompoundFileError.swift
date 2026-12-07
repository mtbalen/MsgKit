/// A file the reader can't read, with the reason in plain words.
public enum CompoundFileError: Error, CustomStringConvertible, Equatable {
    case unreadable(String)

    public var description: String {
        switch self { case .unreadable(let reason): reason }
    }
}
