//! The same playlist on two phones: mine and Mom's.

mod common;

use common::phone::FakePhone;
use common::{Options, Shape, make_library};
use loadin_core::add::{Item, Job, Outcome, Places};
use loadin_core::library::Listed;
use loadin_core::parcel::{self, Received};
use loadin_core::share::{Collect, Collected};
use loadin_core::tags;
use loadin_core::trouble::{Kind, Trouble};
use rusqlite::{Connection, params};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use tempfile::TempDir;

const LIBRARY: &str = "iTunes_Control/iTunes/MediaLibrary.sqlitedb";
/// The playlist on my phone, numbered as Music numbers them.
const TAPES: i64 = 6_123_456_789_012_345_678;

struct Side {
    dir: TempDir,
    phone: FakePhone,
    /// Music, which has the library open the whole time.
    music: Connection,
    cancel: Arc<AtomicBool>,
}

impl Side {
    fn new(shape: Shape) -> Self {
        static TEMPLATES: OnceLock<Mutex<HashMap<bool, Vec<u8>>>> = OnceLock::new();
        let dir = TempDir::new().unwrap();
        let root = dir.path().join("phone");
        std::fs::create_dir_all(root.join("iTunes_Control/iTunes")).unwrap();
        let mut templates = TEMPLATES.get_or_init(Mutex::default).lock().unwrap();
        let template = templates.entry(shape == Shape::Migrated).or_insert_with(|| {
            let file = dir.path().join("template.sqlitedb");
            make_library(&file, &Options { shape, ..Options::default() });
            std::fs::read(file).unwrap()
        });
        std::fs::write(root.join(LIBRARY), template).unwrap();
        let music = open(&root);
        Self { phone: FakePhone::new(&root), dir, music, cancel: Arc::default() }
    }

    fn job(&self) -> Job<FakePhone> {
        let places = Places { work: self.dir.path().join("work"), backups: self.dir.path().join("backups") };
        Job::new(self.phone.clone(), places, self.cancel.clone(), Arc::new(|_| {}))
    }

    /// After a restart Music opens the library that's there now.
    fn restart(&mut self) {
        self.music = open(&self.phone.root);
        assert_eq!(self.text("PRAGMA integrity_check"), "ok");
    }

    fn number(&self, sql: &str) -> i64 {
        self.music.query_row(sql, [], |r| r.get(0)).unwrap_or_else(|e| panic!("{sql}: {e}"))
    }
    fn text(&self, sql: &str) -> String {
        self.music.query_row(sql, [], |r| r.get(0)).unwrap_or_else(|e| panic!("{sql}: {e}"))
    }

    /// Adds a song with this app, as on the main screen.
    async fn add(&mut self, file: &str, title: &str) {
        let audio = audio(file);
        let found = tags::inspect(&audio, file).unwrap();
        let mut song = found.song;
        song.title = title.into();
        (song.artist, song.album) = ("Vindle".into(), "Tapes".into());
        song.file_size = std::fs::metadata(&audio).unwrap().len() as i64;
        let cover = found.cover.map(|cover| {
            song.cover = Some(0);
            let file = self.dir.path().join("cover.jpg");
            std::fs::write(&file, cover).unwrap();
            file
        });
        let outcome = self.job().add(&[Item { sync_id: 0, song, audio, cover }], true).await.unwrap();
        assert_eq!(outcome.added, 1, "{title}");
        self.restart();
    }

    fn item(&self, title: &str) -> i64 {
        self.music.query_row("SELECT MAX(item_pid) FROM item_extra WHERE title = ?1", [title], |r| r.get(0)).unwrap_or_else(|e| panic!("{title}: {e}"))
    }

    /// Makes or changes the playlist in Music.
    fn arrange(&self, name: &str, titles: &[&str]) {
        let order = self.number("SELECT MAX(name_order) FROM sort_map") + 1;
        self.music
            .execute("INSERT OR IGNORE INTO sort_map (name, name_order, name_section, sort_key) VALUES (?1, ?2, 26, x'ff')", params![name, order])
            .unwrap();
        self.music
            .execute(
                "INSERT OR REPLACE INTO container (container_pid, name, name_order, date_modified, contained_media_type, is_editable, store_cloud_id)
                 VALUES (?1, ?2, (SELECT name_order FROM sort_map WHERE name = ?2), 900000000, 8, 1, 77)",
                params![TAPES, name],
            )
            .unwrap();
        self.music.execute("DELETE FROM container_item WHERE container_pid = ?1", [TAPES]).unwrap();
        for (i, title) in titles.iter().enumerate() {
            self.music
                .execute("INSERT INTO container_item (container_pid, item_pid, position, uuid) VALUES (?1, ?2, ?3, 'x')", params![TAPES, self.item(title), i as i64])
                .unwrap();
        }
    }

    /// The songs in a playlist as Music shows them, with what's in the file of those that have one.
    fn playlist(&self, id: i64) -> Vec<(String, Option<Vec<u8>>)> {
        self.music
            .prepare(
                "SELECT title, path || '/' || location FROM container_item m JOIN item USING (item_pid) JOIN item_extra USING (item_pid)
                 LEFT JOIN base_location b ON b.base_location_id = item.base_location_id AND path LIKE 'iTunes_Control/Music/F%'
                 WHERE container_pid = ?1 ORDER BY position",
            )
            .unwrap()
            .query_map([id], |r| Ok((r.get(0)?, r.get::<_, Option<String>>(1)?)))
            .unwrap()
            .map(Result::unwrap)
            .map(|(title, path)| (title, path.map(|path| std::fs::read(self.phone.root.join(path)).unwrap())))
            .collect()
    }

    fn titles(&self, id: i64) -> Vec<String> {
        self.playlist(id).into_iter().map(|(title, _)| title).collect()
    }

    // ---- my side

    async fn collect(&self, sent: &HashSet<i64>) -> Result<Collected, Trouble> {
        self.collect_within(sent, 95_000_000, 3).await
    }

    async fn collect_within(&self, sent: &HashSet<i64>, limit: u64, most: usize) -> Result<Collected, Trouble> {
        let what = Collect { playlist: TAPES, id: None, sent: sent.clone(), out: self.dir.path().join("out"), limit, most };
        self.job().collect(&what).await
    }

    // ---- Mom's side

    fn inbox(&self) -> PathBuf {
        self.dir.path().join("inbox")
    }

    fn receive(&self, files: &[PathBuf]) -> PathBuf {
        files.iter().map(|file| parcel::receive(file, &self.inbox()).unwrap()).next_back().unwrap()
    }

    async fn update(&mut self, folder: &Path, known: &HashMap<i64, i64>) -> Outcome {
        let outcome = self.job().update(folder, known, true).await.unwrap();
        if outcome.changed {
            self.restart();
        }
        outcome
    }

    /// Takes a song from Apple Music out of the library.
    fn without(&self, title: &str) {
        let item = self.item(title);
        for table in ["item", "item_extra", "item_store", "item_stats", "item_search", "item_playback", "item_video", "chapter", "lyrics"] {
            self.music.execute(&format!("DELETE FROM {table} WHERE item_pid = ?1"), [item]).unwrap();
        }
    }

    /// Music adds a song from Apple Music, and says which number it got.
    fn add_from_apple_music(&self, title: &str, number: i64) -> i64 {
        let item = self.number("SELECT MAX(item_pid) + 1 FROM item");
        self.music.execute("INSERT INTO item (item_pid, media_type) VALUES (?1, 8)", [item]).unwrap();
        self.music.execute("INSERT INTO item_extra (item_pid, title) VALUES (?1, ?2)", params![item, title]).unwrap();
        self.music
            .execute("INSERT INTO item_store (item_pid, subscription_store_item_id, store_saga_id, cloud_in_my_library, is_subscription) VALUES (?1, ?2, ?1, 1, 1)", params![item, number])
            .unwrap();
        item
    }
}

fn open(root: &Path) -> Connection {
    let music = Connection::open(root.join(LIBRARY)).unwrap();
    music.execute_batch("PRAGMA wal_autocheckpoint = 0;").unwrap();
    // So that there's always something that's only in the log.
    music.execute_batch("UPDATE item_stats SET play_count_user = play_count_user + 1 WHERE item_pid = (SELECT MIN(item_pid) FROM item);").unwrap();
    music
}

fn audio(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/audio").join(name)
}

fn bytes(name: &str) -> Option<Vec<u8>> {
    Some(std::fs::read(audio(name)).unwrap())
}

/// My phone with a playlist of three songs from Apple Music and two files.
async fn mine() -> Side {
    let mut me = Side::new(Shape::Migrated);
    me.add("full.mp3", "Late Night").await;
    me.add("pcm.wav", "Rough Mix").await;
    me.arrange("Tapes", &["Nights", "Late Night", "Halo", "Rough Mix", "Pyramids"]);
    me
}

#[tokio::test]
async fn the_playlist_is_the_same_on_both_phones() {
    let mut me = mine().await;
    let listed = me.job().playlists().await.unwrap();
    assert_eq!(listed[0], Listed { id: TAPES, name: "Tapes".into(), songs: 5, files: 2 });

    // Mom has a library of her own, without two of the songs from Apple Music.
    let mut mom = Side::new(Shape::BuiltNew);
    mom.without("Halo");
    mom.without("Pyramids");
    let her_mix = mom.playlist(900);

    let sent = me.collect(&HashSet::new()).await.unwrap();
    assert_eq!((sent.name.as_str(), sent.songs, sent.packed.len(), sent.files.len(), sent.fits), ("Tapes", 5, 2, 1, true));
    assert_eq!(sent.files[0].file_name().unwrap(), "Tapes.loadin");
    assert!(sent.left_out.is_empty());

    let folder = mom.receive(&sent.files);
    let compared = mom.job().compare(&folder, &HashMap::new()).await.unwrap();
    assert!(compared.is_new && compared.differs && compared.files.is_empty());
    let halo = me.number("SELECT subscription_store_item_id FROM item_store JOIN item_extra USING (item_pid) WHERE title = 'Halo'");
    let pyramids = me.number("SELECT subscription_store_item_id FROM item_store JOIN item_extra USING (item_pid) WHERE title = 'Pyramids'");
    assert_eq!(HashSet::from_iter(compared.store), HashSet::from([halo, pyramids]));

    // Her Music adds those two. One comes under another number, as happens with other editions.
    mom.add_from_apple_music("Halo", halo);
    let other = mom.add_from_apple_music("Pyramids", 1);
    let outcome = mom.update(&folder, &HashMap::from([(pyramids, other)])).await;
    assert_eq!((outcome.added, outcome.left_out.len(), outcome.changed, outcome.restarting), (2, 0, true, true));

    // The same songs in the same order, and the files are the same to the last byte.
    let hers = mom.playlist(sent.id);
    let mp3 = bytes("full.mp3");
    let wav = bytes("pcm.wav");
    assert_eq!(hers, [("Nights".into(), None), ("Late Night".into(), mp3), ("Halo".into(), None), ("Rough Mix".into(), wav), ("Pyramids".into(), None)]);
    assert_eq!(me.playlist(TAPES), hers);

    // As Music itself would make it.
    let id = sent.id;
    assert_eq!(mom.text(&format!("SELECT name || is_owner || is_editable || is_hidden || contained_media_type || store_cloud_id || sync_id FROM container WHERE container_pid = {id}")), "Tapes110800");
    assert_eq!(mom.number(&format!("SELECT count FROM container_item_media_type WHERE container_pid = {id} AND media_type = 8")), 5);
    assert_eq!(mom.number(&format!("SELECT COUNT(DISTINCT uuid) FROM container_item WHERE container_pid = {id} AND length(uuid) = 36")), 5);
    assert_eq!(mom.number(&format!("SELECT COUNT(*) FROM container_item WHERE container_pid = {id} AND occurrence_id = item_pid || '_0'")), 5);
    assert_eq!(mom.number(&format!("SELECT COUNT(*) FROM container JOIN sort_map USING (name_order) WHERE container_pid = {id} AND sort_map.name = 'Tapes'")), 1);

    // The songs have everything they have on mine, covers included.
    let row = "SELECT title || '|' || item_artist || '|' || album || '|' || album_artist || '|' || genre || '|' || year || '|' || track_number || '|' || total_time_ms
                 || '|' || audio_format || '|' || bit_rate || '|' || sample_rate || '|' || duration || '|' || file_size || '|' || lyrics || '|' || item_store.sync_id
               FROM item_extra JOIN item USING (item_pid) JOIN item_playback USING (item_pid) JOIN lyrics USING (item_pid) JOIN item_store USING (item_pid)
               JOIN item_artist USING (item_artist_pid) JOIN album ON album.album_pid = item.album_pid
               JOIN album_artist ON album_artist.album_artist_pid = item.album_artist_pid JOIN genre USING (genre_id) WHERE title = 'Late Night'";
    assert_eq!(mom.text(row), me.text(row));
    let cover = |side: &Side| {
        let path = side.text("SELECT relative_path FROM artwork JOIN best_artwork_token ON available_artwork_token = artwork_token JOIN item_extra ON item_pid = entity_pid WHERE entity_type = 0 AND title = 'Late Night'");
        std::fs::read(side.phone.root.join("iTunes_Control/iTunes/Artwork/Originals").join(path)).unwrap()
    };
    assert_eq!(cover(&mom), cover(&me));

    // Her own things are as they were, and the files that came are gone again.
    assert_eq!(mom.playlist(900), her_mix);
    assert_eq!(Received::load(&folder).unwrap().items(&folder).len(), 0);
    assert!(Received::load(&folder).unwrap().done);
    // Mine was only read.
    assert!(!me.phone.script.lock().unwrap().requests.iter().rev().take(20).any(|r| r.starts_with("create") || r.starts_with("rename") || r.starts_with("remove")));

    // ---- I change it: a new file, one file gone, another order, another name.
    me.add("flac.flac", "Encore").await;
    me.arrange("Tapes 2027", &["Encore", "Rough Mix", "Nights", "Halo"]);
    let first: HashSet<i64> = sent.packed.iter().copied().collect();
    let next = me.collect(&first).await.unwrap();
    assert_eq!((next.id, next.packed.len(), next.songs), (sent.id, 1, 4));
    assert_ne!(next.state, sent.state);
    assert!(next.size < 200_000, "only the new song goes, not {} bytes", next.size);

    let kept = mom.number(&format!("SELECT container_item_pid FROM container_item JOIN item_extra USING (item_pid) WHERE container_pid = {id} AND title = 'Nights'"));
    let folder = mom.receive(&next.files);
    let compared = mom.job().compare(&folder, &HashMap::new()).await.unwrap();
    assert_eq!((compared.is_new, compared.differs, compared.removed), (false, true, 2));
    assert!(compared.files.is_empty() && compared.store.is_empty());
    let outcome = mom.update(&folder, &HashMap::new()).await;
    assert_eq!((outcome.added, outcome.left_out.len()), (1, 0));
    assert_eq!(mom.playlist(id), [("Encore".into(), bytes("flac.flac")), ("Rough Mix".into(), bytes("pcm.wav")), ("Nights".into(), None), ("Halo".into(), None)]);
    assert_eq!(mom.text(&format!("SELECT name FROM container WHERE container_pid = {id}")), "Tapes 2027");
    assert_eq!(mom.number(&format!("SELECT COUNT(*) FROM container WHERE container_pid != 900 AND container_pid != {id}")), 0);
    // A song that stays keeps its place's number. One that left is still in her library.
    assert_eq!(mom.number(&format!("SELECT container_item_pid FROM container_item JOIN item_extra USING (item_pid) WHERE container_pid = {id} AND title = 'Nights'")), kept);
    assert_eq!(mom.number("SELECT COUNT(*) FROM item_extra WHERE title = 'Late Night'"), 1);

    // ---- The same again changes nothing, and nothing restarts.
    let all: HashSet<i64> = first.iter().chain(&next.packed).copied().collect();
    let same = me.collect(&all).await.unwrap();
    assert_eq!((same.packed.len(), &same.state), (0, &next.state));
    let folder = mom.receive(&same.files);
    assert!(!mom.job().compare(&folder, &HashMap::new()).await.unwrap().differs);
    let restarts = mom.phone.script.lock().unwrap().restarts;
    let outcome = mom.update(&folder, &HashMap::new()).await;
    assert!(!outcome.changed && !outcome.restarting);
    assert_eq!(mom.phone.script.lock().unwrap().restarts, restarts);

    // ---- Everything goes: an empty playlist, not a leftover one.
    me.arrange("Tapes 2027", &[]);
    let none = me.collect(&all).await.unwrap();
    let folder = mom.receive(&none.files);
    assert!(mom.update(&folder, &HashMap::new()).await.changed);
    assert_eq!(mom.playlist(id), []);
    assert_eq!(mom.number(&format!("SELECT contained_media_type FROM container WHERE container_pid = {id}")), 0);
}

#[tokio::test]
async fn a_song_can_be_in_it_twice() {
    let me = mine().await;
    me.arrange("Tapes", &["Late Night", "Nights", "Late Night", "Nights", "Nights"]);
    let sent = me.collect(&HashSet::new()).await.unwrap();
    assert_eq!((sent.packed.len(), sent.songs), (1, 5));
    let mut mom = Side::new(Shape::Migrated);
    let folder = mom.receive(&sent.files);
    mom.update(&folder, &HashMap::new()).await;
    assert_eq!(mom.titles(sent.id), ["Late Night", "Nights", "Late Night", "Nights", "Nights"]);
    me.arrange("Tapes", &["Nights", "Late Night", "Nights"]);
    let next = me.collect(&sent.packed.iter().copied().collect()).await.unwrap();
    let folder = mom.receive(&next.files);
    mom.update(&folder, &HashMap::new()).await;
    assert_eq!(mom.titles(sent.id), ["Nights", "Late Night", "Nights"]);
}

#[tokio::test]
async fn says_whats_missing_and_catches_up() {
    let mut me = mine().await;
    let first = me.collect(&HashSet::new()).await.unwrap();
    let kept: Vec<PathBuf> = vec![me.dir.path().join("first.loadin")];
    std::fs::copy(&first.files[0], &kept[0]).unwrap();
    me.add("flac.flac", "Encore").await;
    me.arrange("Tapes", &["Nights", "Encore", "Late Night", "Rough Mix"]);
    let second = me.collect(&first.packed.iter().copied().collect()).await.unwrap();

    // Mom never opened the first one.
    let mut mom = Side::new(Shape::Migrated);
    let folder = mom.receive(&second.files);
    let compared = mom.job().compare(&folder, &HashMap::new()).await.unwrap();
    assert_eq!(compared.files.len(), 2);
    let outcome = mom.update(&folder, &HashMap::new()).await;
    assert_eq!((outcome.added, outcome.left_out.len()), (1, 2));
    assert_eq!(mom.titles(second.id), ["Nights", "Encore"]);

    // Then she does: it's older, so only its songs count.
    let folder = mom.receive(&kept);
    assert!(!Received::load(&folder).unwrap().done);
    let outcome = mom.update(&folder, &HashMap::new()).await;
    assert_eq!((outcome.added, outcome.left_out.len()), (2, 0));
    assert_eq!(mom.playlist(second.id), me.playlist(TAPES));

    // Opening one that's been put in changes nothing, and leaves nothing lying around.
    let folder = mom.receive(&second.files);
    let received = Received::load(&folder).unwrap();
    assert!(received.done && received.items(&folder).is_empty());
}

#[tokio::test]
async fn goes_by_the_file_not_the_name() {
    let mut me = mine().await;
    me.arrange("Tapes", &["Rough Mix"]);
    let first = me.collect(&HashSet::new()).await.unwrap();

    // She already added the very same file herself: no second copy.
    let mut mom = Side::new(Shape::Migrated);
    mom.add("pcm.wav", "Rough Mix").await;
    let folder = mom.receive(&first.files);
    let outcome = mom.update(&folder, &HashMap::new()).await;
    assert_eq!((outcome.added, outcome.changed), (0, true));
    assert_eq!(mom.playlist(first.id), [("Rough Mix".into(), bytes("pcm.wav"))]);

    // A new mix under the old name, after taking the old one out.
    let old = me.item("Rough Mix");
    for table in ["item", "item_extra", "item_store"] {
        me.music.execute(&format!("DELETE FROM {table} WHERE item_pid = ?1"), [old]).unwrap();
    }
    me.add("flac.flac", "Rough Mix").await;
    me.arrange("Tapes", &["Rough Mix"]);
    let next = me.collect(&first.packed.iter().copied().collect()).await.unwrap();
    assert_eq!(next.packed.len(), 1);
    let folder = mom.receive(&next.files);
    assert_eq!(mom.update(&folder, &HashMap::new()).await.added, 1);
    assert_eq!(mom.playlist(first.id), [("Rough Mix".into(), bytes("flac.flac"))]);
}

#[tokio::test]
async fn knows_what_can_go_to_another_phone() {
    let me = mine().await;
    me.arrange("Tapes", &["Nights", "Late Night", "Rough Mix", "Halo", "EARFQUAKE"]);
    // Another app gives files made-up Apple Music numbers, so that they can be favourites.
    let file = me.item("Late Night");
    me.music.execute("UPDATE item_store SET store_item_id = 9000000123, subscription_store_item_id = 9000000123, store_saga_id = 9000000123, cloud_in_my_library = 1 WHERE item_pid = ?1", [file]).unwrap();
    // A download from Apple Music that's in the same folders.
    let (download, place) = (me.item("Nights"), me.number("SELECT base_location_id FROM item JOIN item_extra USING (item_pid) WHERE title = 'Late Night'"));
    me.music.execute("UPDATE item SET base_location_id = ?2 WHERE item_pid = ?1", [download, place]).unwrap();
    me.music.execute("UPDATE item_extra SET location = 'ABCD.m4p' WHERE item_pid = ?1", [download]).unwrap();
    me.music.execute("UPDATE item_store SET is_protected = 1 WHERE item_pid = ?1", [download]).unwrap();
    // Uploaded from a computer, and not on this phone.
    let uploaded = me.item("Halo");
    me.music.execute("UPDATE item_store SET store_item_id = 0, subscription_store_item_id = 0 WHERE item_pid = ?1", [uploaded]).unwrap();

    let sent = me.collect(&HashSet::new()).await.unwrap();
    assert_eq!((sent.songs, sent.packed.len(), sent.left_out.clone()), (4, 2, vec!["Halo".to_string()]));
    let contents = parcel::read(&sent.files[0]).unwrap();
    let kinds: Vec<(bool, bool)> = contents.playlist.entries.iter().map(|e| (e.sync_id != 0, e.store_id != 0)).collect();
    assert_eq!(kinds, [(false, true), (true, false), (true, false), (false, true)]);

    me.arrange("Tapes", &["Halo"]);
    assert!(me.collect(&HashSet::new()).await.unwrap_err().message.contains("None of this playlist's songs"));
    me.music.execute("DELETE FROM container WHERE container_pid = ?1", [TAPES]).unwrap();
    assert!(me.collect(&HashSet::new()).await.unwrap_err().message.contains("Choose it again"));
}

#[tokio::test]
async fn big_updates_come_in_parts() {
    let mut me = mine().await;
    me.add("flac.flac", "Encore").await;
    me.arrange("Tapes", &["Late Night", "Rough Mix", "Encore"]);
    let size = |name| std::fs::metadata(audio(name)).unwrap().len();
    let biggest = ["full.mp3", "pcm.wav", "flac.flac"].map(size).into_iter().max().unwrap();
    let sent = me.collect_within(&HashSet::new(), biggest, 3).await.unwrap();
    assert!(sent.fits && (2..=3).contains(&sent.files.len()), "{sent:?}");
    assert!(sent.files[0].ends_with(format!("Tapes 1 of {}.loadin", sent.files.len())));

    // In any order, and Mom can already put in what's there.
    let mut mom = Side::new(Shape::Migrated);
    let folder = mom.receive(&sent.files[1..]);
    let outcome = mom.update(&folder, &HashMap::new()).await;
    assert!(outcome.added > 0 && !outcome.left_out.is_empty());
    let folder = mom.receive(&sent.files[..1]);
    let outcome = mom.update(&folder, &HashMap::new()).await;
    assert!(outcome.added > 0 && outcome.left_out.is_empty());
    assert_eq!(mom.playlist(sent.id), me.playlist(TAPES));

    // Too much for messages: one file, for AirDrop.
    let all = me.collect_within(&HashSet::new(), biggest, 1).await.unwrap();
    assert!(!all.fits && all.files.len() == 1);
    let one = me.collect_within(&HashSet::new(), biggest - 1, 9).await.unwrap();
    assert!(!one.fits && one.files.len() == 1);
}

#[tokio::test]
async fn doesnt_trust_what_comes_from_outside() {
    let me = mine().await;
    let sent = me.collect(&HashSet::new()).await.unwrap();
    let good = std::fs::read(&sent.files[0]).unwrap();
    let dir = TempDir::new().unwrap();
    let try_it = |bytes: &[u8]| {
        let file = dir.path().join("update.loadin");
        std::fs::write(&file, bytes).unwrap();
        let result = parcel::receive(&file, &dir.path().join("inbox"));
        result.map_err(|e| e.message).err().unwrap_or_default()
    };
    assert_eq!(try_it(&good), "");
    // Cut off anywhere, or with a bit flipped in a song.
    for length in [0, 5, 8, 20, good.len() / 2, good.len() - 1] {
        assert!(!try_it(&good[..length]).is_empty(), "{length}");
    }
    let mut flipped = good.clone();
    flipped[5_000] ^= 1;
    assert!(try_it(&flipped).contains("one piece"));
    assert!(try_it(b"PK\x03\x04 something else entirely").contains("isn't a playlist"));
    assert!(try_it(b"LoadIn2\n something from the future").contains("newer"));

    // Names that lead somewhere else, here or on the phone.
    let length = u64::from_le_bytes(good[good.len() - 16..good.len() - 8].try_into().unwrap()) as usize;
    let (songs, list) = good[..good.len() - 16].split_at(good.len() - 16 - length);
    let list = String::from_utf8(list.to_vec()).unwrap();
    for (from, to) in [
        ("\"name\":\"songs/", "\"name\":\"../songs/"),
        ("\"name\":\"songs/", "\"name\":\"songs/../../"),
        ("\"name\":\"covers/", "\"name\":\"/covers/"),
        ("\"extension\":\"mp3\"", "\"extension\":\"mp3/../../../x\""),
        ("\"extension\":\"mp3\"", "\"extension\":\"\""),
        ("\"cover\":\"", "\"cover\":\"../"),
        ("\"playlist\":{\"id\":", "\"playlist\":{\"id\":-"),
        ("\"at\":8,", "\"at\":18446744073709551615,"),
    ] {
        assert!(list.contains(from), "{from}");
        let changed = list.replacen(from, to, 1).into_bytes();
        let bytes = [songs, &changed, &(changed.len() as u64).to_le_bytes(), b"LoadIn1\n"].concat();
        assert!(try_it(&bytes).contains("one piece"), "{to}");
    }
}

#[tokio::test]
async fn survives_the_connection_dropping_anywhere() {
    tokio::time::pause();
    let me = mine().await;
    let count = |side: &Side| side.phone.script.lock().unwrap().requests.len();
    let before = count(&me);
    let calm = me.collect(&HashSet::new()).await.unwrap();
    let requests = count(&me) - before;
    assert!(requests > 20, "{requests}");
    for i in 0..requests {
        let at = count(&me) + i;
        me.phone.script.lock().unwrap().drop_at = Some(at);
        let found = me.collect(&HashSet::new()).await.unwrap_or_else(|e| panic!("{i}: {e}"));
        assert_eq!((found.state, found.packed, found.size), (calm.state.clone(), calm.packed.clone(), calm.size), "{i}");
    }

    for strict in [false, true] {
        let mut mom = Side::new(Shape::Migrated);
        mom.phone.script.lock().unwrap().strict = strict;
        let folder = mom.receive(&calm.files);
        mom.update(&folder, &HashMap::new()).await;
        let requests = count(&mom);
        for drop_at in 0..requests {
            for drop_after_doing in [false, true] {
                let mut mom = Side::new(Shape::Migrated);
                {
                    let mut script = mom.phone.script.lock().unwrap();
                    (script.strict, script.drop_at, script.drop_after_doing) = (strict, Some(drop_at), drop_after_doing);
                }
                let folder = mom.receive(&calm.files);
                let outcome = mom.update(&folder, &HashMap::new()).await;
                assert_eq!((outcome.added, outcome.left_out.len()), (2, 0), "{drop_at}");
                assert_eq!(mom.playlist(calm.id), me.playlist(TAPES), "{drop_at}");
            }
        }
    }
}

#[tokio::test]
async fn cancelling_leaves_nothing_behind() {
    let me = mine().await;
    let cancel = me.cancel.clone();
    me.phone.script.lock().unwrap().before = Some(Box::new(move |request| {
        if request.starts_with("open iTunes_Control/Music") {
            cancel.store(true, Ordering::Relaxed);
        }
    }));
    assert_eq!(me.collect(&HashSet::new()).await.unwrap_err().kind, Kind::Cancelled);
    assert!(!me.dir.path().join("out").exists());
    assert_eq!(std::fs::read_dir(me.dir.path().join("work")).unwrap().count(), 0);

    me.cancel.store(false, Ordering::Relaxed);
    me.phone.script.lock().unwrap().before = None;
    let sent = me.collect(&HashSet::new()).await.unwrap();
    let mut mom = Side::new(Shape::Migrated);
    let folder = mom.receive(&sent.files);
    let cancel = mom.cancel.clone();
    mom.phone.script.lock().unwrap().before = Some(Box::new(move |request| {
        if request.starts_with("create iTunes_Control/Music") {
            cancel.store(true, Ordering::Relaxed);
        }
    }));
    assert_eq!(mom.job().update(&folder, &HashMap::new(), true).await.unwrap_err().kind, Kind::Cancelled);
    assert_eq!(mom.playlist(sent.id), []);
    // What came is still here for the next try.
    mom.cancel.store(false, Ordering::Relaxed);
    mom.phone.script.lock().unwrap().before = None;
    assert_eq!(mom.update(&folder, &HashMap::new()).await.added, 2);
    assert_eq!(mom.playlist(sent.id), me.playlist(TAPES));
}

#[tokio::test]
async fn without_any_of_its_songs_theres_no_playlist() {
    let me = mine().await;
    me.arrange("Tapes", &["Nights", "Halo"]);
    let sent = me.collect(&HashSet::new()).await.unwrap();
    let mut mom = Side::new(Shape::BuiltNew);
    mom.without("Nights");
    mom.without("Halo");
    let folder = mom.receive(&sent.files);
    let outcome = mom.update(&folder, &HashMap::new()).await;
    assert_eq!((outcome.changed, outcome.left_out.len()), (false, 2));
    assert_eq!(mom.number(&format!("SELECT COUNT(*) FROM container WHERE container_pid = {}", sent.id)), 0);
}
