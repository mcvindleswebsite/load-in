import AVFoundation
import CryptoKit
import MessageUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import LoadIn

/// What only iOS can check: its converters, and the way files come in.
@MainActor
final class LoadInTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func audio(_ name: String) throws -> URL {
        let bundled = try XCTUnwrap(Bundle(for: Self.self).resourceURL).appending(path: "audio").appending(path: name)
        let copy = folder.appending(path: name)
        try FileManager.default.copyItem(at: bundled, to: copy)
        return copy
    }

    /// Each kind of file that Music can't take comes out as one it can.
    func testConverts() async throws {
        for (name, how, format) in [
            ("float.wav", "lossless", 601),
            ("adts.aac", "repack", 502),
            ("fragmented.m4a", "repack", 502),
            ("video.mp4", "repack", 502),
            ("opus.opus", "lossy", 502),
        ] {
            let file = try audio(name)
            let found = try await Core.inspect(file, name: name, cover: folder.appending(path: "cover.jpg"))
            XCTAssertEqual(found.convert, how, name)
            do {
                let made = try await Converter.convert(file, how: how, into: folder)
                let again = try await Core.inspect(made, name: name, cover: folder.appending(path: "cover.jpg"))
                XCTAssertNil(again.convert, name)
                XCTAssertEqual(again.song.audioFormat, format, name)
                XCTAssertGreaterThan(again.song.durationMs, 150, name)
                let player = try AVAudioPlayer(contentsOf: made)
                XCTAssertGreaterThan(player.duration, 0.15, name)
                print("CONVERTED \(name): \(again.label), \(again.song.durationMs) ms")
            } catch {
                XCTFail("\(name): \(error)")
            }
        }
    }

    /// Files come in, get read, and leave the list with everything they brought.
    func testQueue() async throws {
        let queue = SongQueue()
        queue.remove(Set(queue.songs.map(\.id)))
        queue.add([try audio("full.mp3"), try audio("float.wav"), folder.appending(path: "missing.mp3")])
        for _ in 0..<100 where queue.isBusy { try await Task.sleep(for: .milliseconds(100)) }

        XCTAssertEqual(queue.ready.count, 2)
        let first = queue.songs[0]
        XCTAssertEqual(first.song.title, "Late Night")
        XCTAssertTrue(first.hasCover)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.coverFile.filePath))
        XCTAssertEqual(queue.songs[1].song.audioFormat, 601)
        XCTAssertEqual(queue.songs[1].displayTitle, "float")
        guard case .problem = queue.songs[2].state else { return XCTFail("a missing file has to say so") }

        // A song that's its own album stays that when it's renamed.
        var details = queue.songs[1].song
        details.title = "Demo"
        queue.rename(queue.songs[1], to: details)
        XCTAssertEqual(queue.songs[1].song.album, "Demo - Single")

        // It's all there the next time the app opens.
        XCTAssertEqual(SongQueue().songs.map(\.displayTitle), queue.songs.filter { $0.state == .ready }.map(\.displayTitle))

        queue.remove(Set(queue.songs.map(\.id)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.folder.filePath))
    }

    /// Put together by hand here, as another iPhone's Load In does (see core/src/parcel.rs).
    private func update(_ name: String, song: URL, made: Int) throws -> URL {
        let mark = Data("LoadIn1\n".utf8)
        let audio = try Data(contentsOf: song)
        let sha1 = Insecure.SHA1.hash(data: audio).map { String(format: "%02x", $0) }.joined()
        let list = try JSONSerialization.data(withJSONObject: [
            "playlist": [
                "id": 7,
                "name": name,
                "entries": [
                    ["sync_id": 123, "song": ["title": "Late Night", "artist": "Vindle", "extension": "mp3"]],
                    ["store_id": 1_440_833_081, "song": ["title": "Parking Lot", "artist": "Vindle"]],
                ],
            ] as [String: Any],
            "made": made,
            "part": 1,
            "parts": 1,
            "files": [["name": "songs/123.mp3", "at": 8, "size": audio.count, "sha1": sha1] as [String: Any]],
        ] as [String: Any])
        let length = withUnsafeBytes(of: UInt64(list.count).littleEndian) { Data($0) }
        let file = folder.appending(path: "\(name).loadin")
        try (mark + audio + list + length + mark).write(to: file)
        return file
    }

    /// A playlist from another iPhone comes in, with its song, and its next version takes its place.
    func testReceivesAPlaylist() async throws {
        try? FileManager.default.removeItem(at: Files.received)
        let sharing = Sharing()
        let song = try audio("full.mp3")
        let first = try await sharing.receive(try update("Tapes", song: song, made: 1000))
        XCTAssertEqual(first.name, "Tapes")
        XCTAssertEqual([first.songs, first.files], [2, 1])
        XCTAssertFalse(first.done)
        XCTAssertEqual(sharing.incoming, [first])
        let there = URL(fileURLWithPath: first.folder).appending(path: "songs/123.mp3")
        XCTAssertEqual(try Data(contentsOf: there), try Data(contentsOf: song))

        let second = try await sharing.receive(try update("Tapes II", song: song, made: 2000))
        XCTAssertEqual(second.id, first.id)
        XCTAssertEqual(sharing.incoming, [second])
        XCTAssertEqual(second.name, "Tapes II")

        // Something else that ends in .loadin
        let other = folder.appending(path: "other.loadin")
        try Data("hello".utf8).write(to: other)
        do {
            _ = try await sharing.receive(other)
            XCTFail("that wasn't a playlist")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("isn't a playlist"), error.localizedDescription)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.filePath), "only iOS's own copies are cleaned up")

        sharing.forget(second)
        XCTAssertTrue(sharing.incoming.isEmpty)
        await sharing.refresh()
        XCTAssertTrue(sharing.incoming.isEmpty)
    }

    /// Who gets which playlist, and what they have already, is there the next time the app opens.
    func testRemembersWhatWasSent() throws {
        let sharing = Sharing()
        sharing.links.forEach { sharing.stop($0.id) }
        sharing.share(ListedPlaylist(id: 5, name: "Tapes", songs: 3, files: 2))
        sharing.share(ListedPlaylist(id: 5, name: "Tapes", songs: 3, files: 2))
        XCTAssertEqual(sharing.links.count, 1)
        let id = sharing.links[0].id
        sharing.setPerson("Mom", number: "555 0100", for: id)
        var parcel = Parcel(id: 99, name: "Tapes", files: [], size: 1, fits: true, songs: 3, packed: [1, 2], leftOut: [], state: "a")
        XCTAssertTrue(parcel.isNews(to: sharing.links[0]))
        sharing.markSent(parcel, for: id)

        let link = try XCTUnwrap(Sharing()[id])
        XCTAssertEqual(link.person, "Mom")
        XCTAssertEqual(link.copies, 99)
        XCTAssertEqual(link.sent, [1, 2])
        XCTAssertNotNil(link.lastSent)
        parcel.packed = []
        XCTAssertFalse(parcel.isNews(to: link))
        parcel.state = "b"
        XCTAssertTrue(parcel.isNews(to: link))

        sharing.startOver(id)
        XCTAssertEqual(Sharing()[id]?.sent, [])
        XCTAssertEqual(Sharing()[id]?.copies, 99)
        sharing.stop(id)
        XCTAssertTrue(Sharing().links.isEmpty)
    }

    /// Both sides have to agree on what answers look like. The core's tests check the same file.
    func testReadsTheCoresAnswers() throws {
        struct Answers: Decodable {
            var playlists: [ListedPlaylist]
            var collect: Parcel
            var compare: Core.Comparison
            var update: Core.Outcome
        }
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "answers", withExtension: "json"))
        let answers = try JSONDecoder().decode(Answers.self, from: Data(contentsOf: file))
        XCTAssertEqual(answers.playlists, [ListedPlaylist(id: 1 << 62, name: "Tapes", songs: 32, files: 5)])
        XCTAssertEqual(
            answers.collect,
            Parcel(
                id: 7, name: "Tapes", files: ["/tmp/Tapes.loadin"], size: 24_300_000, fits: true, songs: 32,
                packed: [1, -2], leftOut: ["Halo"], state: "ab12"
            )
        )
        XCTAssertEqual(answers.compare.files, [3])
        XCTAssertEqual(answers.compare.store, [1_440_833_081])
        XCTAssertEqual(answers.update.leftOut, 1)
        XCTAssertTrue(answers.update.changed && answers.update.restarting)
    }

    /// And on what's asked. Without a pairing, the core gets as far as missing that.
    func testAsksTheCoreTheRightWay() async throws {
        let device = Device()
        device.forgetPairing()
        let adder = Adder()
        let sharing = Sharing()
        func ends() async throws {
            for _ in 0..<100 where adder.phase == .running { try await Task.sleep(for: .milliseconds(50)) }
            guard case .failed(let error) = adder.phase else { return XCTFail("\(adder.phase)") }
            XCTAssertEqual(error.kind, "pairing", error.message)
        }
        var link = PlaylistLink(playlist: 5, name: "Tapes", sent: [1, -2])
        for copies in [nil, 99] as [Int64?] {
            link.copies = copies
            adder.send(link, device: device) { _ in XCTFail("nothing can be ready") }
            try await ends()
        }
        let playlist = try await sharing.receive(try update("Tapes", song: try audio("full.mp3"), made: 1))
        for anyway in [false, true] {
            adder.update(playlist, anyway: anyway, sharing: sharing, device: device)
            try await ends()
        }
        sharing.forget(playlist)

        var request = device.reach
        request["do"] = "compare"
        request["folder"] = playlist.folder
        request["known"] = [[1_440_833_081, -5]] as [[Int64]]
        do {
            let _: Core.Comparison = try await Core.ask(request)
            XCTFail("it can't have worked")
        } catch let error as CoreError {
            XCTAssertEqual(error.kind, "pairing", error.message)
        }
    }

    /// iOS knows whose files these are, and Messages takes them.
    func testFilesBelongToThisApp() throws {
        let type = try XCTUnwrap(UTType(filenameExtension: "loadin"))
        XCTAssertEqual(type.identifier, "com.mcvindle.loadin.playlist")
        XCTAssertEqual(type.localizedDescription, "Load In playlist")
        print("CONVERTED messages: text \(MFMessageComposeViewController.canSendText()), files \(MFMessageComposeViewController.canSendAttachments())")
        XCTAssertTrue(MFMessageComposeViewController.isSupportedAttachmentUTI(type.identifier))
        if MFMessageComposeViewController.canSendText() {
            let file = try update("Tapes", song: try audio("full.mp3"), made: 1)
            let taken = MFMessageComposeViewController().addAttachmentURL(file, withAlternateFilename: nil)
            print("CONVERTED attached: \(taken)")
        }
    }

    func testCoversAreSquare() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 500), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1000, height: 500))
        }
        let cover = try XCTUnwrap(wide.asCover().flatMap(UIImage.init(data:)))
        XCTAssertEqual(cover.size, CGSize(width: 1200, height: 1200))
    }

    /// Without a VPN, the attempt has to end by itself and say what's missing.
    func testSaysWhenTheresNoWayIn() async throws {
        do {
            let _: Core.Outcome = try await Core.ask(["do": "add", "pairing": "/nowhere", "work": "/tmp", "backups": "/tmp", "songs": [Int]()])
            XCTFail("it can't have worked")
        } catch let error as CoreError {
            XCTAssertEqual(error.kind, "pairing")
        }
    }

    /// The code is there right away, and pairing can be called off.
    func testPairingShowsACode() async throws {
        let pairing = Pairing()
        pairing.start {}
        for _ in 0..<50 where pairing.code.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(pairing.code.count, 6)
        XCTAssertEqual(pairing.phase, .waiting)
        pairing.cancel()
        for _ in 0..<50 where pairing.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(pairing.phase, .idle)
    }
}
