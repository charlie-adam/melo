// A control socket so other local tools can drive playback. It listens on a Unix domain socket in Application
// Support, readable only by the user who runs Melo, so no web page can reach it the way it could a localhost port.
// Each connection sends one JSON line, `{ method, params }`, and gets one JSON line back:
// `{ "ok": true, "result": ... }` or `{ "ok": false, "error": "..." }`.
//
// Methods are a few bridge requests from Protocol.swift, run through Bridge.run, plus `search.play`, which finds a song
// by name and plays the top result, and three for playlists: `playlists.list` (the library's playlists),
// `playlist.play` and `playlist.addCurrent` (the playing song).
import Foundation
import OSLog

private let remoteLog = Logger(subsystem: "com.charlieadam.melo", category: "remote")

/// A request on the control socket.
enum RemoteRequest: Decodable, Equatable {
  case bridge(Request)
  case searchPlay(SearchPlayParams)
  case playlistsList
  case playlistPlay(PlaylistParams)
  case playlistAddCurrent(PlaylistParams)

  /// The bridge requests the socket accepts: transport, seek, volume, and reading the player and queue.
  static func allows(_ request: Request) -> Bool {
    switch request {
    case .playerPlay, .playerPause, .playerToggle, .playerSeek, .playerSetVolume, .playerGet, .queueNext,
      .queuePrevious, .queueGet, .queueSetShuffle:
      true
    default: false
    }
  }

  private enum Keys: String, CodingKey { case method, params }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Keys.self)
    switch try container.decode(String.self, forKey: .method) {
    case "search.play":
      self = .searchPlay(try container.decode(SearchPlayParams.self, forKey: .params))
      return
    case "playlists.list":
      self = .playlistsList
      return
    case "playlist.play":
      self = .playlistPlay(try container.decode(PlaylistParams.self, forKey: .params))
      return
    case "playlist.addCurrent":
      self = .playlistAddCurrent(try container.decode(PlaylistParams.self, forKey: .params))
      return
    default: break
    }
    let request = try Request(from: decoder)
    guard Self.allows(request) else {
      throw DecodingError.dataCorruptedError(forKey: .method, in: container, debugDescription: "Not allowed on the socket")
    }
    self = .bridge(request)
  }
}

/// `search.play`: what to search YouTube Music's songs for.
struct SearchPlayParams: Decodable, Equatable {
  static let maxLength = 200
  let query: String

  init(query: String) { self.query = query }

  init(from decoder: any Decoder) throws {
    enum Keys: String, CodingKey { case query }
    let container = try decoder.container(keyedBy: Keys.self)
    query = try container.decode(String.self, forKey: .query).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty, query.count <= Self.maxLength else {
      throw DecodingError.dataCorruptedError(forKey: .query, in: container, debugDescription: "Empty or too long")
    }
  }
}

/// `playlist.play` and `playlist.addCurrent`: a playlist id from `playlists.list`, without the VL prefix.
struct PlaylistParams: Decodable, Equatable {
  let playlistId: String

  init(playlistId: String) { self.playlistId = playlistId }

  init(from decoder: any Decoder) throws {
    enum Keys: String, CodingKey { case playlistId }
    let container = try decoder.container(keyedBy: Keys.self)
    playlistId = try container.decode(String.self, forKey: .playlistId)
    guard isId(playlistId), playlistId.count <= 200 else {
      throw DecodingError.dataCorruptedError(forKey: .playlistId, in: container, debugDescription: "Not a playlist id")
    }
  }
}

@MainActor
enum Remote {
  /// The songs filter, as `SEARCH_FILTERS.songs` in ui/src/api/requests.ts.
  static let songsFilter = "EgWKAQIIAWoMEA4QChADEAQQCRAF"

  struct NoMatch: Error, CustomStringConvertible {
    var description = "No song found"
  }

  /// Answers one request line with one reply line, never throwing: failures become `{ ok: false, error }`.
  static func reply(to line: Data) async -> Data {
    var reply: [String: Any]
    do {
      let request = try JSONDecoder().decode(RemoteRequest.self, from: line)
      reply = ["ok": true, "result": try await run(request)]
    } catch is DecodingError {
      reply = ["ok": false, "error": "Invalid request"]
    } catch {
      reply = ["ok": false, "error": "\(error)"]
    }
    let data = (try? JSONSerialization.data(withJSONObject: reply, options: .fragmentsAllowed)) ?? Data()
    return data + Data("\n".utf8)
  }

  static func run(_ request: RemoteRequest) async throws -> Any {
    switch request {
    case .bridge(let request): return try await Bridge.run(request)
    case .searchPlay(let params):
      let json = try await InnerTubeClient.shared.call("search", body: ["query": params.query, "params": songsFilter])
      guard let item = topSong(in: json) else { throw NoMatch() }
      guard let queue = Queue.shared else { throw QueueError(description: "No queue") }
      try await queue.set([item], at: 0, source: nil, continuation: nil)
      return try Bridge.json(item)
    case .playlistsList:
      let json = try await InnerTubeClient.shared.call("browse", body: ["browseId": "FEmusic_liked_playlists"])
      return libraryPlaylists(in: json).map { ["title": $0.title, "playlistId": $0.playlistId] }
    case .playlistPlay(let params):
      // The first page of tracks, as the playlist screen's Play button queues them.
      let json = try await InnerTubeClient.shared.call("browse", body: ["browseId": "VL" + params.playlistId])
      let items = playlistSongs(in: json)
      guard !items.isEmpty else { throw NoMatch(description: "No playable songs in that playlist") }
      guard let queue = Queue.shared else { throw QueueError(description: "No queue") }
      let title = text(dig(find("musicResponsiveHeaderRenderer", in: json), "title")) ?? "Playlist"
      try await queue.set(items, at: 0, source: QueueSource(title: title, browseId: "VL" + params.playlistId), continuation: nil)
      return ["title": title, "count": items.count]
    case .playlistAddCurrent(let params):
      guard let item = Queue.shared?.state.current?.item else { throw NoMatch(description: "Nothing is playing") }
      let json = try await InnerTubeClient.shared.call(
        "browse/edit_playlist",
        body: ["playlistId": params.playlistId, "actions": [["action": "ACTION_ADD_VIDEO", "addedVideoId": item.videoId]]])
      // As checkStatus in ui/src/api/parse/mutation.ts.
      if let status = dig(json, "status") as? String, !status.contains("SUCCEEDED") {
        throw QueueError(description: "YouTube Music refused the change")
      }
      return try Bridge.json(item)
    }
  }

  /// The playlists in a `FEmusic_liked_playlists` browse, in library order, skipping the New playlist tile.
  nonisolated static func libraryPlaylists(in json: Any) -> [(title: String, playlistId: String)] {
    let sections = dig(json, "contents", "singleColumnBrowseResultsRenderer", "tabs", 0, "tabRenderer", "content",
      "sectionListRenderer", "contents") as? [Any] ?? []
    let cards = sections.flatMap { section in
      [dig(section, "gridRenderer", "items"), dig(section, "itemSectionRenderer", "contents", 0, "gridRenderer", "items")]
        .compactMap { $0 as? [Any] }.joined()
    }
    return cards.compactMap { card in
      guard let renderer = dig(card, "musicTwoRowItemRenderer"),
        let browseId = dig(renderer, "navigationEndpoint", "browseEndpoint", "browseId") as? String,
        browseId.hasPrefix("VL"), let title = text(dig(renderer, "title"))
      else { return nil }
      return (title, String(browseId.dropFirst(2)))
    }
  }

  /// The playable songs in a playlist browse's track shelf.
  nonisolated static func playlistSongs(in json: Any) -> [QueueItem] {
    let rows = dig(find("musicPlaylistShelfRenderer", in: json), "contents") as? [Any] ?? []
    return rows.compactMap { row in
      guard let renderer = dig(row, "musicResponsiveListItemRenderer"),
        dig(renderer, "musicItemRendererDisplayPolicy") as? String != "MUSIC_ITEM_RENDERER_DISPLAY_POLICY_GREY_OUT"
      else { return nil }
      return song(renderer)
    }
  }

  /// The first song in a songs-filtered `search` response, read the way `items()` in ui/src/api/parse/common.ts
  /// reads a `musicResponsiveListItemRenderer`.
  nonisolated static func topSong(in json: Any) -> QueueItem? {
    let list = dig(json, "contents", "tabbedSearchResultsRenderer", "tabs", 0, "tabRenderer", "content",
      "sectionListRenderer", "contents") as? [Any] ?? []
    let rows = list.flatMap { dig($0, "musicShelfRenderer", "contents") as? [Any] ?? [] }
    for row in rows {
      if let renderer = dig(row, "musicResponsiveListItemRenderer"), let item = song(renderer) { return item }
    }
    return nil
  }

  /// A `musicResponsiveListItemRenderer` row as a queue item. Artist and album links can sit in any column after the
  /// title: search puts both in the second, playlists put the album in the third.
  nonisolated private static func song(_ renderer: Any) -> QueueItem? {
    guard let videoId = dig(renderer, "playlistItemData", "videoId") as? String, isId(videoId),
      let title = text(dig(renderer, "flexColumns", 0, "musicResponsiveListItemFlexColumnRenderer", "text"))
    else { return nil }
    let columns = (dig(renderer, "flexColumns") as? [Any] ?? []).dropFirst()
    let byline = columns.flatMap { dig($0, "musicResponsiveListItemFlexColumnRenderer", "text", "runs") as? [Any] ?? [] }
    var artists: [QueueItem.Artist] = []
    var album: QueueItem.Album?
    for run in byline {
      guard let name = dig(run, "text") as? String,
        let browseId = dig(run, "navigationEndpoint", "browseEndpoint", "browseId") as? String
      else { continue }
      switch dig(run, "navigationEndpoint", "browseEndpoint", "browseEndpointContextSupportedConfigs",
        "browseEndpointContextMusicConfig", "pageType") as? String {
      case "MUSIC_PAGE_TYPE_ARTIST": artists.append(QueueItem.Artist(name: name, browseId: browseId))
      case "MUSIC_PAGE_TYPE_ALBUM": album = QueueItem.Album(name: name, browseId: browseId)
      default: break
      }
    }
    // An upload's byline links its channel, not an artist page; name the channel, as `artists()` in common.ts does.
    if artists.isEmpty, let name = dig(byline.first, "text") as? String { artists = [QueueItem.Artist(name: name)] }
    let thumbnails = dig(renderer, "thumbnail", "musicThumbnailRenderer", "thumbnail", "thumbnails") as? [Any]
    let thumbnail = thumbnails?.last.flatMap { dig($0, "url") as? String }
    return QueueItem(videoId: videoId, title: title, artists: artists, album: album, thumbnailUrl: thumbnail)
  }

  /// The joined text of a `{ runs: [{ text }] }` node, nil when empty.
  nonisolated private static func text(_ node: Any?) -> String? {
    let joined = (dig(node, "runs") as? [Any])?.compactMap { dig($0, "text") as? String }.joined()
    return joined?.isEmpty == false ? joined : nil
  }

  /// The first value under `key` anywhere in `value`, depth first, as `findKey` in ui/src/api/parse/common.ts.
  nonisolated private static func find(_ key: String, in value: Any?) -> Any? {
    if let object = value as? [String: Any] {
      if let found = object[key] { return found }
      return object.values.lazy.compactMap { find(key, in: $0) }.first
    }
    return (value as? [Any])?.lazy.compactMap { find(key, in: $0) }.first
  }

  /// Walks JSON by object keys and array indexes, nil at the first miss.
  nonisolated private static func dig(_ value: Any?, _ path: Any...) -> Any? {
    path.reduce(value) { value, step in
      switch step {
      case let key as String: (value as? [String: Any])?[key]
      case let index as Int: (value as? [Any]).flatMap { $0.indices.contains(index) ? $0[index] : nil }
      default: nil
      }
    }
  }
}

/// The listening socket. Connections are served off the main thread; requests run on the main actor.
final class RemoteServer: Sendable {
  /// One request line at most this long; a client that sends more, or nothing for `timeout` seconds, is dropped.
  static let maxLine = 16 * 1024
  static let timeout = 5

  static var defaultPath: String {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return support.appending(path: "Melo/control.sock").path
  }

  struct Failed: Error, CustomStringConvertible {
    let description: String
  }

  let path: String
  private let source: DispatchSourceRead

  /// Binds and starts listening. The folder is made private to the user and the socket is 0600; an old socket left by
  /// a crash is replaced.
  init(path: String) throws {
    self.path = path
    let folder = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    chmod(folder, 0o700)
    unlink(path)

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failed(description: "Path too long") }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Failed(description: "socket: errno \(errno)") }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
      let code = errno
      close(fd)
      throw Failed(description: "bind or listen: errno \(code)")
    }

    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "melo.remote"))
    source.setEventHandler {
      let client = accept(fd, nil, nil)
      guard client >= 0 else { return }
      DispatchQueue.global().async { Self.serve(client) }
    }
    source.setCancelHandler { close(fd) }
    source.resume()
    remoteLog.info("Listening on the control socket")
  }

  func stop() {
    source.cancel()
    unlink(path)
  }

  private static func serve(_ client: Int32) {
    // The socket file is already 0600; this also refuses a peer running as anyone else.
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
      remoteLog.error("Refused a control connection from another user")
      close(client)
      return
    }
    var noSigPipe: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var wait = timeval(tv_sec: timeout, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))

    guard let line = readLine(client) else {
      remoteLog.error("Dropped a control connection that sent no complete line")
      close(client)
      return
    }
    Task { @MainActor in
      let reply = await Remote.reply(to: line)
      remoteLog.debug("Control request: \(line.count) bytes in, \(reply.count) out")
      DispatchQueue.global().async {
        reply.withUnsafeBytes { _ = write(client, $0.baseAddress, $0.count) }
        close(client)
      }
    }
  }

  /// Reads up to the first newline, or to end of input. nil on a timeout, an error, an empty line or an overlong one.
  private static func readLine(_ client: Int32) -> Data? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while data.count <= maxLine {
      let count = read(client, &buffer, buffer.count)
      if count < 0 { return nil }
      if count == 0 { break }
      data.append(contentsOf: buffer[..<count])
      if let newline = data.firstIndex(of: UInt8(ascii: "\n")) {
        data = data[..<newline]
        break
      }
    }
    return data.isEmpty || data.count > maxLine ? nil : Data(data)
  }
}
