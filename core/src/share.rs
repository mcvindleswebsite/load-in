//! The same playlist on two phones. One side reads it and packs what the other doesn't have yet
//! ([`Job::collect`]), the other puts it into its own library ([`Job::update`]).

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use serde::Serialize;
use sha1::{Digest as _, Sha1};

use crate::add::{Connect, Job, Load, Outcome, Step};
use crate::library::{self, Comparison, Listed, Playlist, Song, Source};
use crate::parcel::{self, Packer, Received};
use crate::tags;
use crate::trouble::{Result, Trouble, note};

/// What to take off this phone.
pub struct Collect {
    pub playlist: i64,
    /// The number its copies have, if it's been sent before.
    pub id: Option<i64>,
    /// Songs that were sent before, by what they're synced under. They don't go again.
    pub sent: HashSet<i64>,
    /// Where the files go.
    pub out: PathBuf,
    /// The most a message can carry.
    pub limit: u64,
    /// How many messages are still fine. If it takes more, it becomes one big file.
    pub most: usize,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Collected {
    pub id: i64,
    pub name: String,
    pub files: Vec<PathBuf>,
    /// Bytes, all files together.
    pub size: u64,
    /// Whether each file is small enough for a message.
    pub fits: bool,
    /// How many songs the playlist has.
    pub songs: usize,
    /// The songs that are in the files, by what they're synced under.
    pub packed: Vec<i64>,
    /// Titles of songs that can't go: neither on Apple Music, nor with a file on this phone.
    pub left_out: Vec<String>,
    /// Stays the same for as long as the playlist does.
    pub state: String,
}

/// A song that has to be packed.
struct Wanted {
    /// Its place in the playlist.
    entry: usize,
    file: String,
    cover: Option<String>,
    size: u64,
}

impl<C: Connect> Job<C> {
    /// The playlists on this phone.
    pub async fn playlists(mut self) -> Result<Vec<Listed>> {
        self.clear_work()?;
        (self.report)(Step::Connecting);
        let found = self.snapshot("playlists").await.and_then(|library| Ok(library::playlists(&library.file)?));
        self.clear_work()?;
        found
    }

    /// Packs a playlist for another phone.
    pub async fn collect(mut self, what: &Collect) -> Result<Collected> {
        self.clear_work()?;
        _ = std::fs::remove_dir_all(&what.out);
        std::fs::create_dir_all(&what.out)?;
        let result = self.pack(what).await;
        self.clear_work()?;
        if result.is_err() {
            _ = std::fs::remove_dir_all(&what.out);
        }
        result
    }

    async fn pack(&mut self, what: &Collect) -> Result<Collected> {
        (self.report)(Step::Connecting);
        let library = self.snapshot("playlist").await?;
        let Some((mut playlist, sources)) = library::read_playlist(&library.file, what.playlist)? else {
            return Err(Trouble::other("That playlist isn't in your library any more. Choose it again."));
        };
        playlist.id = what.id.unwrap_or(playlist.id);

        let wanted = self.measure(&mut playlist, sources, &what.sent).await?;
        let sizes: Vec<u64> = wanted.iter().map(|song| song.size).collect();
        let fits = sizes.iter().all(|size| *size <= what.limit) && parts(&sizes, what.limit) <= what.most;
        let limit = if fits { what.limit } else { u64::MAX };
        let total: u64 = sizes.iter().sum();
        note(format!("packing {} of {} songs, {} MB", wanted.len(), playlist.entries.len(), total / 1_000_000));

        let mut found = Collected { id: playlist.id, name: playlist.name.clone(), fits, ..Collected::default() };
        let mut packers = vec![Packer::create(&what.out.join("1"))?];
        let (count, mut done) = (wanted.len(), 0);
        for (index, song) in wanted.iter().enumerate() {
            self.go_on()?;
            let last = packers.len() - 1;
            if packers[last].size() + song.size > limit && packers[last].size() > 8 {
                packers.push(Packer::create(&what.out.join((last + 2).to_string()))?);
            }
            let last = packers.len() - 1;
            let report = self.report.clone();
            let size = song.size.max(1) as f64;
            let progress = move |so_far: u64| {
                report(Step::Copying { index, count, song: so_far as f64 / size, done: (done + so_far) as f64 / total.max(1) as f64 });
            };
            let entry = &mut playlist.entries[song.entry];
            if self.take(song, entry, &mut packers[last], progress).await? {
                found.packed.push(entry.sync_id);
            } else {
                entry.sync_id = 0;
            }
            done += song.size;
        }

        // What can't go to another phone isn't in the list either.
        found.left_out = playlist.entries.iter().filter(|e| e.sync_id == 0 && e.store_id == 0).map(|e| e.song.title.clone()).collect();
        playlist.entries.retain(|entry| entry.sync_id != 0 || entry.store_id != 0);
        if playlist.entries.is_empty() && !found.left_out.is_empty() {
            return Err(Trouble::other("None of this playlist's songs can go to another iPhone: they're neither on Apple Music nor files on this one."));
        }
        found.songs = playlist.entries.len();
        found.state = state(&playlist);

        let (made, parts) = (parcel::now(), packers.len());
        for (i, packer) in packers.into_iter().enumerate() {
            let path = packer.path.clone();
            packer.finish(&playlist, made, i + 1, parts)?;
            let name = file_name(&playlist.name);
            let name = if parts == 1 { format!("{name}.loadin") } else { format!("{name} {} of {parts}.loadin", i + 1) };
            let file = what.out.join(name);
            std::fs::rename(path, &file)?;
            found.size += std::fs::metadata(&file)?.len();
            found.files.push(file);
        }
        Ok(found)
    }

    /// Looks up how big each song's file is, and which of them have to go.
    async fn measure(&mut self, playlist: &mut Playlist, sources: Vec<Source>, sent: &HashSet<i64>) -> Result<Vec<Wanted>> {
        let mut wanted: Vec<Wanted> = vec![];
        let mut seen = HashSet::new();
        for (i, (entry, source)) in playlist.entries.iter_mut().zip(sources).enumerate() {
            self.go_on()?;
            let Some(file) = source.file else { continue };
            let Some(stamp) = self.with(async |phone| phone.stamp(&file).await).await? else {
                note("a song's file is missing");
                entry.sync_id = 0;
                continue;
            };
            entry.song.file_size = stamp.size as i64;
            if !sent.contains(&entry.sync_id) && seen.insert(entry.sync_id) {
                wanted.push(Wanted { entry: i, file, cover: source.cover, size: stamp.size });
            }
        }
        Ok(wanted)
    }

    /// Takes a song off the phone and packs it. `false` if it's no use on another phone.
    async fn take(&mut self, song: &Wanted, entry: &mut library::Entry, packer: &mut Packer, progress: impl Fn(u64) + Send + Sync) -> Result<bool> {
        let audio = self.places.work.join("song");
        let there = self
            .with(async |phone| {
                let mut so_far = 0;
                phone
                    .download(&song.file, &audio, &mut |bytes| {
                        so_far += bytes;
                        progress(so_far);
                    })
                    .await
            })
            .await?;
        if !there || std::fs::metadata(&audio)?.len() != song.size {
            return Err(Trouble::other("A song's file changed while it was being copied. Try again."));
        }
        let name = song.file.rsplit('/').next().unwrap_or_default();
        let found = match tags::inspect(&audio, name) {
            Ok(found) => found,
            Err(why) => {
                note(format!("left a song out: {why}"));
                return Ok(false);
            }
        };
        fill_in(&mut entry.song, &found.song, found.convert.is_none());

        let mut cover = None;
        if let Some(path) = &song.cover {
            let file = self.places.work.join("cover");
            if self.with(async |phone| phone.download(path, &file, &mut |_| {}).await).await? {
                cover = tags::cover(&std::fs::read(&file)?);
            }
        }
        if let Some(cover) = cover.or(found.cover) {
            entry.cover = parcel::hex(&Sha1::digest(&cover));
            let name = parcel::cover_name(&entry.cover);
            if !packer.has(&name) {
                let file = self.places.work.join("cover");
                std::fs::write(&file, cover)?;
                packer.put(name, &file)?;
            }
        }
        packer.put(parcel::song_name(entry.sync_id, &entry.song.extension), &audio)?;
        Ok(true)
    }

    /// What a playlist that came here would change. `known` as in [`Job::update`].
    pub async fn compare(mut self, folder: &Path, known: &HashMap<i64, i64>) -> Result<Comparison> {
        self.clear_work()?;
        (self.report)(Step::Connecting);
        let result = self.look(folder, known).await;
        self.clear_work()?;
        result
    }

    async fn look(&mut self, folder: &Path, known: &HashMap<i64, i64>) -> Result<Comparison> {
        let received = Received::load(folder)?;
        let library = self.snapshot("compare").await?;
        let mut found = library::compare(&library.file, &received.playlist, known)?;
        // The ones that came along are as good as there.
        let here: HashSet<i64> = received.items(folder).iter().map(|item| item.sync_id).collect();
        found.differs |= found.files.iter().any(|id| here.contains(id));
        found.files.retain(|id| !here.contains(id));
        found.left_out.retain(|place| !here.contains(&received.playlist.entries[*place].sync_id));
        Ok(found)
    }

    /// Puts a playlist that came here into the library, with the songs that came along. `known` are
    /// songs Music itself added for it: Apple Music's number, and the song's in the library.
    pub async fn update(mut self, folder: &Path, known: &HashMap<i64, i64>, restart: bool) -> Result<Outcome> {
        self.clear_work()?;
        let result = self.put_in(folder, known).await;
        self.clear_work()?;
        let mut outcome = result?;
        if outcome.changed {
            self.finish(restart, &mut outcome).await;
        }
        Ok(outcome)
    }

    async fn put_in(&mut self, folder: &Path, known: &HashMap<i64, i64>) -> Result<Outcome> {
        let received = Received::load(folder)?;
        let mut items = received.items(folder);
        number_covers(&mut items)?;
        let mut outcome = self.load(Load { items: &items, playlist: Some((&received.playlist, known)) }).await?;
        if !outcome.changed {
            // Nothing was different, but there may still be songs that aren't here.
            let library = self.snapshot("compare").await?;
            outcome.left_out = library::compare(&library.file, &received.playlist, known)?.left_out;
        }
        // Before the restart, which can come any moment.
        received.settle(folder, outcome.left_out.clone())?;
        Ok(outcome)
    }
}

/// Songs with the same picture share it, so it's copied once.
pub fn number_covers(items: &mut [crate::add::Item]) -> Result<()> {
    let mut known: HashMap<Vec<u8>, usize> = HashMap::new();
    for item in items {
        item.song.cover = match &item.cover {
            Some(file) => {
                let next = known.len();
                Some(*known.entry(Sha1::digest(std::fs::read(file)?).to_vec()).or_insert(next))
            }
            None => None,
        };
        item.song.file_size = std::fs::metadata(&item.audio)?.len() as i64;
    }
    Ok(())
}

/// How the sound is encoded, where the library doesn't say.
fn fill_in(song: &mut Song, found: &Song, is_playable: bool) {
    if is_playable && (song.audio_format == 0 || song.duration_ms == 0 || song.samples == 0) {
        song.duration_ms = found.duration_ms;
        song.samples = found.samples;
        song.sample_rate = found.sample_rate;
        song.bit_rate = found.bit_rate;
        song.audio_format = found.audio_format;
        song.kind_id = found.kind_id;
    }
}

/// How many files it takes, filling one after the other.
fn parts(sizes: &[u64], limit: u64) -> usize {
    let (mut parts, mut size) = (1, 0);
    for next in sizes {
        if size > 0 && size + next > limit {
            parts += 1;
            size = 0;
        }
        size += next;
    }
    parts
}

fn state(playlist: &Playlist) -> String {
    let mut hash = Sha1::new();
    hash.update(&playlist.name);
    for entry in &playlist.entries {
        hash.update(entry.sync_id.to_le_bytes());
        hash.update(entry.store_id.to_le_bytes());
    }
    parcel::hex(&hash.finalize())
}

/// The playlist's name, as far as it can be a file's.
fn file_name(name: &str) -> String {
    let name: String = name.chars().map(|c| if c.is_alphanumeric() || "-_".contains(c) { c } else { ' ' }).collect();
    let name = name.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(60).collect::<String>();
    if name.is_empty() { "Playlist".into() } else { name }
}
