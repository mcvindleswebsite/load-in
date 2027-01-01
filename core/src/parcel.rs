//! The file that takes a playlist to another phone: what's in it and in which order, and the songs
//! that phone doesn't have yet, each byte for byte as it is here.
//!
//! ```text
//! LoadIn1\n  song  cover  song  …  list (JSON)  length of the list (8 bytes)  LoadIn1\n
//! ```
//!
//! On the other side it's unpacked into a folder of its own, where several can come together: an
//! update in parts, or one that came before the last one was put in.

use std::collections::HashSet;
use std::fs::File;
use std::io::{BufWriter, Read as _, Seek as _, SeekFrom, Write as _};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use sha1::{Digest as _, Sha1};

use crate::add::Item;
use crate::library::Playlist;
use crate::trouble::{Result, Trouble, note};

const MARK: &[u8; 8] = b"LoadIn1\n";
/// Far more than any playlist needs.
const LONGEST_LIST: u64 = 200_000_000;
const LIST: &str = "playlist.json";

/// What a file brings.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Contents {
    pub playlist: Playlist,
    /// When it was put together, in milliseconds since 1970. The latest counts.
    pub made: u64,
    /// Which part this is, from 1, and of how many.
    pub part: usize,
    pub parts: usize,
    pub files: Vec<Packed>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Packed {
    /// `songs/123.mp3` or `covers/0a1b….jpg`
    pub name: String,
    at: u64,
    pub size: u64,
    sha1: String,
}

pub fn song_name(sync_id: i64, extension: &str) -> String {
    format!("songs/{sync_id}.{extension}")
}

pub fn cover_name(sha1: &str) -> String {
    format!("covers/{sha1}.jpg")
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// Copies what's left of `from`, up to `size`, and tells its SHA-1.
fn copy(from: &mut impl std::io::Read, to: &mut impl std::io::Write, size: u64) -> std::io::Result<(u64, String)> {
    let (mut hash, mut data, mut done) = (Sha1::new(), vec![0; 256 * 1024], 0);
    while done < size {
        let want = data.len().min((size - done) as usize);
        let n = from.read(&mut data[..want])?;
        if n == 0 {
            break;
        }
        hash.update(&data[..n]);
        to.write_all(&data[..n])?;
        done += n as u64;
    }
    Ok((done, hex(&hash.finalize())))
}

// ---- packing

pub struct Packer {
    pub path: PathBuf,
    out: BufWriter<File>,
    at: u64,
    files: Vec<Packed>,
}

impl Packer {
    pub fn create(path: &Path) -> Result<Self> {
        let mut out = BufWriter::new(File::create(path)?);
        out.write_all(MARK)?;
        Ok(Self { path: path.to_path_buf(), out, at: MARK.len() as u64, files: vec![] })
    }

    /// Bytes so far.
    pub fn size(&self) -> u64 {
        self.at
    }

    pub fn has(&self, name: &str) -> bool {
        self.files.iter().any(|file| file.name == name)
    }

    pub fn put(&mut self, name: String, from: &Path) -> Result<()> {
        let (size, sha1) = copy(&mut File::open(from)?, &mut self.out, u64::MAX)?;
        self.files.push(Packed { name, at: self.at, size, sha1 });
        self.at += size;
        Ok(())
    }

    pub fn finish(mut self, playlist: &Playlist, made: u64, part: usize, parts: usize) -> Result<()> {
        let contents = Contents { playlist: playlist.clone(), made, part, parts, files: self.files };
        let list = serde_json::to_vec(&contents).map_err(|e| Trouble::other(format!("The playlist couldn't be written ({e}).")))?;
        self.out.write_all(&list)?;
        self.out.write_all(&(list.len() as u64).to_le_bytes())?;
        self.out.write_all(MARK)?;
        self.out.into_inner().map_err(|e| e.into_error())?.sync_all()?;
        Ok(())
    }
}

// ---- unpacking

fn not_whole() -> Trouble {
    Trouble::other("This update didn't arrive in one piece. Ask for it to be sent again.")
}

/// Reads the list. What's in it comes from outside, so nothing in it is taken on trust: names end up
/// as paths, here and on the phone.
pub fn read(path: &Path) -> Result<Contents> {
    let mut file = File::open(path)?;
    let size = file.metadata()?.len();
    let mut mark = [0; 8];
    if file.read_exact(&mut mark).is_err() || &mark != MARK {
        return Err(Trouble::other(if mark.starts_with(b"LoadIn") {
            "This was sent by a newer Load In. Update this app first."
        } else {
            "This isn't a playlist from Load In."
        }));
    }
    if size < 24 {
        return Err(not_whole());
    }
    let (mut length, mut end) = ([0; 8], [0; 8]);
    file.seek(SeekFrom::End(-16))?;
    file.read_exact(&mut length)?;
    file.read_exact(&mut end)?;
    let length = u64::from_le_bytes(length);
    if &end != MARK || length > LONGEST_LIST || length > size - 24 {
        return Err(not_whole());
    }
    let start = size - 16 - length;
    file.seek(SeekFrom::Start(start))?;
    let mut list = vec![0; length as usize];
    file.read_exact(&mut list)?;
    let contents: Contents = serde_json::from_slice(&list).map_err(|_| not_whole())?;

    let is_sound = contents.files.iter().all(|file| is_sound_name(&file.name) && file.at.checked_add(file.size).is_some_and(|end| end <= start))
        && contents.playlist.id > 0
        && !contents.playlist.name.trim().is_empty()
        && contents.playlist.entries.iter().all(|entry| {
            (entry.sync_id == 0 || is_sound_extension(&entry.song.extension))
                && (entry.cover.is_empty() || is_sound_name(&cover_name(&entry.cover)))
        });
    if is_sound { Ok(contents) } else { Err(not_whole()) }
}

fn is_sound_extension(extension: &str) -> bool {
    (1..=5).contains(&extension.len()) && extension.bytes().all(|b| b.is_ascii_alphanumeric())
}

fn is_sound_name(name: &str) -> bool {
    let of = |folder, letter: fn(u8) -> bool| {
        name.strip_prefix(folder).and_then(|name| name.split_once('.')).is_some_and(|(stem, extension)| {
            (1..=40).contains(&stem.len()) && stem.bytes().all(letter) && is_sound_extension(extension)
        })
    };
    of("songs/", |b| b.is_ascii_digit()) || of("covers/", |b| b.is_ascii_hexdigit())
}

/// A playlist that came here, and how far along it is.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Received {
    pub playlist: Playlist,
    pub made: u64,
    pub parts: usize,
    /// Whether it's in Music.
    pub done: bool,
    /// Places in the playlist whose songs had to be left out then.
    pub left_out: Vec<usize>,
}

impl Received {
    pub fn load(folder: &Path) -> Result<Self> {
        let list = std::fs::read(folder.join(LIST))?;
        serde_json::from_slice(&list).map_err(|_| not_whole())
    }

    fn save(&self, folder: &Path) -> Result<()> {
        let list = serde_json::to_vec(self).map_err(|e| Trouble::other(format!("The playlist couldn't be written ({e}).")))?;
        let part = folder.join("playlist.part");
        std::fs::write(&part, list)?;
        std::fs::rename(part, folder.join(LIST))?;
        Ok(())
    }

    /// The songs that came as files, once each.
    pub fn items(&self, folder: &Path) -> Vec<Item> {
        let mut seen = HashSet::new();
        self.playlist
            .entries
            .iter()
            .filter(|entry| entry.sync_id != 0 && seen.insert(entry.sync_id))
            .filter_map(|entry| {
                let audio = folder.join(song_name(entry.sync_id, &entry.song.extension));
                let cover = folder.join(cover_name(&entry.cover));
                audio.is_file().then(|| Item {
                    sync_id: entry.sync_id,
                    song: entry.song.clone(),
                    audio,
                    cover: (!entry.cover.is_empty() && cover.is_file()).then_some(cover),
                })
            })
            .collect()
    }

    /// Once it's in Music, the files here have done their job.
    pub fn settle(mut self, folder: &Path, left_out: Vec<usize>) -> Result<()> {
        self.done = true;
        self.left_out = left_out;
        self.save(folder)?;
        for files in ["songs", "covers"] {
            _ = std::fs::remove_dir_all(folder.join(files));
        }
        Ok(())
    }
}

/// Takes in a file from another phone, and returns the folder its playlist has under `root`.
pub fn receive(path: &Path, root: &Path) -> Result<PathBuf> {
    let contents = read(path)?;
    let folder = root.join(contents.playlist.id.to_string());
    for files in ["songs", "covers"] {
        std::fs::create_dir_all(folder.join(files))?;
    }
    let mut file = File::open(path)?;
    for packed in &contents.files {
        let to = folder.join(&packed.name);
        let part = folder.join("unpacking.part");
        file.seek(SeekFrom::Start(packed.at))?;
        let mut out = File::create(&part)?;
        let (size, sha1) = copy(&mut file, &mut out, packed.size)?;
        if size != packed.size || sha1 != packed.sha1 {
            _ = std::fs::remove_file(part);
            return Err(not_whole());
        }
        std::fs::rename(part, to)?;
    }
    note(format!("received part {} of {}: {} songs, {} files", contents.part, contents.parts, contents.playlist.entries.len(), contents.files.len()));

    let fresh = Received { playlist: contents.playlist, made: contents.made, parts: contents.parts, done: false, left_out: vec![] };
    match Received::load(&folder) {
        // Another part of one that was put in before it was complete, or an older one that comes
        // late and has what was missing.
        Ok(there) if there.made >= fresh.made && !there.left_out.is_empty() => Received { done: false, left_out: vec![], ..there }.save(&folder)?,
        // The same one again, after it's been put in.
        Ok(there) if there.made >= fresh.made && there.done => {
            there.settle(&folder, vec![])?;
        }
        Ok(there) if there.made > fresh.made => {}
        _ => fresh.save(&folder)?,
    }
    Ok(folder)
}
