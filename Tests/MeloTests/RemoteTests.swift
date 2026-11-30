import Foundation
import Testing

@testable import Melo

@Suite struct RemoteRequestTests {
  func decode(_ body: Any) throws -> RemoteRequest {
    try JSONDecoder().decode(RemoteRequest.self, from: JSONSerialization.data(withJSONObject: body))
  }

  @Test func decodesTransportThroughTheBridgeProtocol() throws {
    #expect(try decode(["method": "player.toggle"]) == .bridge(.playerToggle))
    #expect(try decode(["method": "queue.next"]) == .bridge(.queueNext))
    #expect(try decode(["method": "player.seek", "params": ["seconds": 30]]) == .bridge(.playerSeek(SeekParams(seconds: 30))))
    #expect(
      try decode(["method": "player.setVolume", "params": ["volume": 0.5]])
        == .bridge(.playerSetVolume(VolumeParams(volume: 0.5))))
  }

  @Test func decodesSearchPlay() throws {
    #expect(
      try decode(["method": "search.play", "params": ["query": "  kinetic radiohead "]])
        == .searchPlay(SearchPlayParams(query: "kinetic radiohead")))
  }

  @Test func refusesEverythingElse() {
    #expect(throws: DecodingError.self) { try decode(["method": "auth.signOut"]) }
    #expect(throws: DecodingError.self) { try decode(["method": "api.call", "params": ["endpoint": "search", "body": [:]]]) }
    #expect(throws: DecodingError.self) { try decode(["method": "search.play", "params": ["query": " "]]) }
  }

  @Test func topSongIsTheFirstSongResult() throws {
    let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../ui/src/api/__fixtures__/search-songs.json")
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    let item = try #require(Remote.topSong(in: json))
    #expect(item.videoId == "_1KDA806Klg")
    #expect(item.title == "Kinetic")
    #expect(item.artists.map(\.name) == ["Radiohead"])
    #expect(item.album?.name == "Pyramid Song")
    #expect(Remote.topSong(in: ["contents": [:]]) == nil)
  }

  @Test func decodesPlaylistMethods() throws {
    #expect(try decode(["method": "playlists.list"]) == .playlistsList)
    #expect(try decode(["method": "playlist.play", "params": ["playlistId": "PLabc"]]) == .playlistPlay(PlaylistParams(playlistId: "PLabc")))
    #expect(
      try decode(["method": "playlist.addCurrent", "params": ["playlistId": "LM"]])
        == .playlistAddCurrent(PlaylistParams(playlistId: "LM")))
    #expect(throws: DecodingError.self) { try decode(["method": "playlist.play", "params": ["playlistId": "PL/../x"]]) }
  }

  @Test func readsLibraryPlaylistsAndPlaylistSongs() throws {
    let library = try fixture("synthetic-library-playlists")
    #expect(Remote.libraryPlaylists(in: library).map(\.title) == ["Liked music", "Synthetic Road Trip"])
    #expect(Remote.libraryPlaylists(in: library).map(\.playlistId) == ["LM", "PLsyntheticplaylist0001"])
    let songs = Remote.playlistSongs(in: try fixture("playlist"))
    #expect(!songs.isEmpty)
    #expect(songs.allSatisfy { !$0.title.isEmpty && !$0.artists.isEmpty })
  }

  func fixture(_ name: String) throws -> Any {
    let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../ui/src/api/__fixtures__/\(name).json")
    return try JSONSerialization.jsonObject(with: Data(contentsOf: url))
  }
}

@Suite(.serialized) struct RemoteServerTests {
  /// Sends one line and reads the reply line, as `nc -U` would.
  func send(_ line: String, to path: String) throws -> [String: Any] {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    try #require(connected == 0)
    _ = Array((line + "\n").utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    var reply = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while case let count = read(fd, &buffer, buffer.count), count > 0 { reply.append(contentsOf: buffer[..<count]) }
    return try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
  }

  @Test func answersOverTheSocket() throws {
    let path = NSTemporaryDirectory() + "melo-\(UUID().uuidString.prefix(8)).sock"
    let server = try RemoteServer(path: path)
    defer { server.stop() }

    let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
    #expect(mode == 0o600)

    let state = try send(#"{"method":"player.get"}"#, to: path)
    #expect(state["ok"] as? Bool == true)
    #expect((state["result"] as? [String: Any])?["status"] as? String == "idle")

    let refused = try send(#"{"method":"auth.signOut"}"#, to: path)
    #expect(refused["ok"] as? Bool == false)
  }
}
